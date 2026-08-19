#!/usr/bin/env bash
# entrypoint.sh — bootstraps the in-container environment.
#
# This runs as root inside the container. We do NOT create a separate
# network namespace (Docker's default seccomp blocks `unshare` even with
# NET_ADMIN). Instead we:
#   1. Bring up the main interface (already done by Docker).
#   2. Create a veth pair purely as a capture point: the host-side
#      `veth0-host` is what tshark listens on, and the other end is a
#      dummy we keep up so the kernel has somewhere to point the routes.
#      Chromium runs in the container's MAIN network namespace; we
#      use cgroup + iptables to mark its packets and tshark display
#      filters (or a per-pid tee) to capture only Teams-relevant ones.
#   3. Launch Chromium with CDP on 0.0.0.0:9222 so the host can
#      connect via the published port.
#   4. Launch tshark on veth0-host.
#   5. Run a tiny supervisor that keeps both alive, restarts Chromium
#      on crash, and forwards SIGTERM/SIGINT.

set -euo pipefail

PROFILE_DIR="${TEAMS_DATA_DIR:-/data}/chromium-profile"
LOG_DIR="${TEAMS_LOGS_DIR:-/logs}"
CAPTURE_DIR="${TEAMS_CAPTURES_DIR:-/captures}"

# XDG_RUNTIME_DIR: PulseAudio expects a writable runtime directory for
# its socket and state files. Docker-compose sets this to /run/user/0
# via the container's user setup, but K8s pods default to /tmp (or have
# it unset entirely). Falling back to /tmp keeps pulseaudio functional
# in both environments.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}"
mkdir -p "$XDG_RUNTIME_DIR/pulse" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Per-pair credentials (Phase P6).
#
# When the chart deploys with creds.perPair[] populated, every pod gets
# a projected volume at /etc/pair-secrets/ with subdirectories named
# after each pair (e.g. /etc/pair-secrets/teams-agent-0/, ...). This pod's
# directory is at $PAIR_SECRETS_DIR (= /etc/pair-secrets/$HOSTNAME).
# The three files inside (TEAMS_EMAIL, TEAMS_PASSWORD, OPENAI_API_KEY)
# override anything the envFrom pulled from the shared Secret, so this
# pod ends up logging in with this pair's specific credentials.
#
# If the directory doesn't exist (single-account mode), we do nothing
# and the envFrom-provided credentials remain in effect.
# ---------------------------------------------------------------------------
if [ -n "${HOSTNAME:-}" ] && [ -d "/etc/pair-secrets/$HOSTNAME" ]; then
    PAIR_SECRETS_DIR="/etc/pair-secrets/$HOSTNAME"
    if [ -f "$PAIR_SECRETS_DIR/TEAMS_EMAIL" ]; then
        export TEAMS_EMAIL="$(cat "$PAIR_SECRETS_DIR/TEAMS_EMAIL")"
        echo "[entrypoint] loaded per-pair TEAMS_EMAIL from $PAIR_SECRETS_DIR"
    fi
    if [ -f "$PAIR_SECRETS_DIR/TEAMS_PASSWORD" ]; then
        export TEAMS_PASSWORD="$(cat "$PAIR_SECRETS_DIR/TEAMS_PASSWORD")"
        echo "[entrypoint] loaded per-pair TEAMS_PASSWORD from $PAIR_SECRETS_DIR"
    fi
    if [ -f "$PAIR_SECRETS_DIR/OPENAI_API_KEY" ]; then
        export OPENAI_API_KEY="$(cat "$PAIR_SECRETS_DIR/OPENAI_API_KEY")"
        echo "[entrypoint] loaded per-pair OPENAI_API_KEY from $PAIR_SECRETS_DIR"
    fi
fi

# Listener (capture-system mode) configuration. The listener uses
# PulseAudio's `parec` on virtual_mic.monitor, pipes PCM through
# webrtcvad+Vosk, and writes transcripts to /data/transcripts/.
# Set LISTENER_AUTOSTART=0 to skip launching it at container start.
LISTENER_AUTOSTART="${LISTENER_AUTOSTART:-1}"
LISTENER_VOSK_MODEL="${LISTENER_VOSK_MODEL:-vosk-model-en-us-0.22-lgraph}"
LISTENER_VAD_MODE="${LISTENER_VAD_MODE:-2}"
LISTENER_SINK_MONITOR="${LISTENER_SINK_MONITOR:-virtual_mic.monitor}"
LISTENER_LOG_FILE="${LISTENER_LOG_FILE:-$LOG_DIR/system_capture_container.log}"

# Two CDP ports:
# - CDP_PORT is what the host publishes (and what tools on the host
#   connect to). The forwarder listens on this one.
# - CDP_INTERNAL_PORT is what Chromium itself binds. We use a different
#   port so the forwarder can bind 0.0.0.0:CDP_PORT without colliding
#   with Chromium's 127.0.0.1:CDP_INTERNAL_PORT.
CDP_PORT="${CDP_PORT:-9222}"
CDP_INTERNAL_PORT="${CDP_INTERNAL_PORT:-9223}"

# VNC / X display (Phase 1). When USE_X_DISPLAY=1 the supervisor starts
# Xvfb and x11vnc so a human can connect to the in-container browser
# with a real mouse and keyboard. In Phase 1 Chromium stays --headless,
# so the display is empty — Phase 2 wires Chromium to the X display.
USE_X_DISPLAY="${USE_X_DISPLAY:-1}"
USE_FAKE_MEDIA="${USE_FAKE_MEDIA:-1}"
VNC_DISPLAY="${VNC_DISPLAY:-:99}"
VNC_PORT="${VNC_PORT:-5900}"
VNC_WEB_PORT="${VNC_WEB_PORT:-6080}"
VNC_GEOMETRY="${VNC_GEOMETRY:-1920x1080x24}"
VNC_PASSWORD="${VNC_PASSWORD:-}"

# noVNC web viewer (Phase 3). When NOVNC_AUTOSTART=1 the supervisor
# starts the noVNC bridge (tools/novnc_server.py) on $VNC_WEB_PORT,
# serving the noVNC HTML files from /usr/share/novnc and bridging
# WebSocket traffic to the local x11vnc on $VNC_PORT. Set
# NOVNC_AUTOSTART=0 to disable the web viewer (native VNC clients at
# vnc://localhost:5900 still work).
NOVNC_AUTOSTART="${NOVNC_AUTOSTART:-1}"
NOVNC_WEB_DIR="${NOVNC_WEB_DIR:-/usr/share/novnc}"

# Capture interface (kept for tshark). We create a dummy veth pair so
# that teams-related packets can be captured without depending on the
# container's main interface name (eth0 vs enp0s…).
IFACE_OUTSIDE="${TEAMS_IFACE:-veth0-host}"
IFACE_INSIDE="${TEAMS_IFACE_INSIDE:-veth0-teams}"

mkdir -p "$LOG_DIR" "$CAPTURE_DIR" "$PROFILE_DIR" \
         "$LOG_DIR/chromium" "$LOG_DIR/tshark" "$PROFILE_DIR"

# tshark drops privileges to the `_tshark` user (or `tshark` group) when
# it writes pcap files. The volume dirs are owned by the Dockerfile's
# `teams` user, so the drop would be denied. Open them up for write.
chmod 777 "$LOG_DIR" "$CAPTURE_DIR" "$PROFILE_DIR" 2>/dev/null || true

log() { echo "[entrypoint] $(date -Iseconds) $*" | tee -a "$LOG_DIR/entrypoint.log"; }

# ---------------------------------------------------------------------------
# 1. Locate the Chromium binary.
#    Priority: $CHROMIUM_BIN env, then /usr/bin/chromium, then the
#    Playwright-bundled binary if the image is the Playwright base.
# ---------------------------------------------------------------------------
CHROMIUM_BIN="${CHROMIUM_BIN:-}"
if [ -z "$CHROMIUM_BIN" ] || [ ! -x "$CHROMIUM_BIN" ]; then
    for cand in /usr/bin/chromium /usr/bin/chromium-browser \
                /usr/bin/google-chrome \
                /ms-playwright/chromium-*/chrome-linux/chrome \
                /ms-playwright/chromium-*/chrome-linux64/chrome; do
        if [ -x "$cand" ]; then
            CHROMIUM_BIN="$cand"
            break
        fi
    done
fi
if [ -z "$CHROMIUM_BIN" ]; then
    log "ERROR: no chromium binary found in /usr/bin or /ms-playwright"
    exit 1
fi
log "using chromium at $CHROMIUM_BIN"

# ---------------------------------------------------------------------------
# 2. (Veth-pair capture point removed.)
#
#    Originally this section created a veth pair (veth0-teams <-> veth0-host)
#    and captured on the host side, with Chromium confined to a netns on
#    the teams side. That worked when `unshare -n` succeeded.
#
#    In K8s + Docker the default seccomp profile blocks
#    `unshare(CLONE_NEWNET)`, so the netns step silently fails — Chromium
#    ends up in the main netns using eth0, while tshark on veth0-host
#    captures nothing. We now capture on the actual default-route
#    interface in start_tshark() below. See AGENTS.md for the design
#    rationale and the docker-compose path that still uses a veth pair.
#
#    $IFACE_INSIDE / $IFACE_OUTSIDE are kept as variables for backwards
#    compatibility with the log messages in start_tshark(), but no veth
#    pair is created.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# 3. Set up PulseAudio virtual microphone.
#    The configuration files in /etc/pulse/daemon.conf.d/ and
#    /etc/pulse/default.pa.d/ are baked into the image by Dockerfile
#    (see docker/pulse/). They define:
#      - daemon.conf.d/teams.conf          — run-as-root, no idle exit, no shm
#      - default.pa.d/teams-virtual-mic.pa — null-sink `virtual_mic`,
#                                            set as default source/sink
#    Chromium sees the monitor source of `virtual_mic` as a real
#    microphone. Audio is injected via `paplay` (see tools/stream.py
#    --speak / --inject-audio).
# ---------------------------------------------------------------------------
PULSE_PID=""

# Assert that the baked-in PulseAudio config is actually present.
# Fail fast at startup if the image was built incorrectly, rather
# than letting pulseaudio refuse to start with a cryptic error.
if [ ! -f /etc/pulse/daemon.conf.d/teams.conf ] \
   || [ ! -f /etc/pulse/default.pa.d/teams-virtual-mic.pa ]; then
    log "FATAL: /etc/pulse/{daemon.conf.d/teams.conf,default.pa.d/teams-virtual-mic.pa} not present."
    log "       The image must be rebuilt with the docker/pulse/ files COPYed in."
    exit 1
fi

start_pulseaudio() {
    log "starting pulseaudio (dummy mode, no /dev/snd)"
    pulseaudio --daemonize --system=false --exit-idle-time=-1 --disable-shm \
        > "$LOG_DIR/pulseaudio.stdout.log" 2> "$LOG_DIR/pulseaudio.stderr.log"
    # pulseaudio --daemonize returns the PID via the parent process; capture it
    # from the pidfile it writes when -D / --daemonize is used.
    sleep 0.2
    PULSE_PID=$(pgrep -f 'pulseaudio --daemonize' | head -1 || true)
    if [ -z "$PULSE_PID" ]; then
        PULSE_PID=$(pgrep -x pulseaudio | head -1 || true)
    fi
    log "pulseaudio pid ${PULSE_PID:-unknown}"

    # Wait for the daemon to be ready (max 10s).
    for i in $(seq 1 20); do
        if pactl info >/dev/null 2>&1; then
            log "pulseaudio ready after ${i} attempts"
            break
        fi
        sleep 0.5
    done

    if ! pactl info >/dev/null 2>&1; then
        log "ERROR: pulseaudio failed to start within 10s"
        cat "$LOG_DIR/pulseaudio.stderr.log" 2>/dev/null || true
        exit 1
    fi

    if ! pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -qx virtual_mic; then
        log "ERROR: virtual_mic sink not found"
        pactl list short sinks 2>/dev/null || true
        exit 1
    fi
    log "virtual_mic sink ready; default-source=$(pactl get-default-source 2>/dev/null || echo 'unknown')"
}

start_pulseaudio

# ---------------------------------------------------------------------------
# 3a. Generate the default silent file that the fake audio device plays.
#     We use a long file (60s of silence) so the loop is inaudible; TTS
#     is injected via Web Audio API track replacement (see
#     tools/stream.py --speak / --inject-audio), not by swapping this file.
# ---------------------------------------------------------------------------
FAKE_AUDIO="${TEAMS_DATA_DIR:-/data}/fake-audio.wav"
if [ ! -s "$FAKE_AUDIO" ]; then
    log "generating default fake-audio.wav (60s silence)"
    python3 - <<'PY' "$FAKE_AUDIO"
import sys, wave
path = sys.argv[1]
with wave.open(path, "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(b"\x00\x00" * 16000 * 60)
PY
fi

# ---------------------------------------------------------------------------
# 4. Chromium launch command. Runs in the main network namespace.
#    CDP is bound to 0.0.0.0 so the host can reach it via the
#    published port.
#
#    The flags are split into a base set (always-on) plus two
#    toggles: USE_X_DISPLAY (Phase 2) swaps --headless=new for
#    --ozone-platform=x11 so the browser renders into Xvfb, and
#    USE_FAKE_MEDIA (Phase 4) drops the --use-fake-device* flags so
#    Chromium sees the real PulseAudio source. Both default to the
#    original behaviour so this is a no-op if the env vars are unset.
# ---------------------------------------------------------------------------
CHROMIUM_CMD=(
    "$CHROMIUM_BIN"
    --no-sandbox
    --disable-dev-shm-usage
    --hide-scrollbars
    --window-size="${BROWSER_VIEWPORT_WIDTH:-1920},${BROWSER_VIEWPORT_HEIGHT:-1080}"
    # Chromium binds to 127.0.0.1 by default and the
    # --remote-debugging-address flag is ignored in 131+. We use an
    # internal port different from the published one, and let the
    # forwarder proxy 0.0.0.0:CDP_PORT -> 127.0.0.1:CDP_INTERNAL_PORT.
    --remote-debugging-port="$CDP_INTERNAL_PORT"
    # Modern Chromium enforces an Origin check on the HTTP CDP API
    # unless we explicitly allow it. Without this, GET /json/version
    # gets "Connection reset by peer".
    --remote-allow-origins=*
    --user-data-dir="$PROFILE_DIR"
    --autoplay-policy=no-user-gesture-required
    about:blank
)

# Display-mode toggle (Phase 2 of docs/vnc-physical-operations.md).
# With USE_X_DISPLAY=1 we drop --headless=new and --disable-gpu and
# add --ozone-platform=x11. The browser then renders into $DISPLAY
# (set by start_xvfb) and the VNC client shows the actual page.
# With USE_X_DISPLAY=0 we keep the original headless behaviour.
if [ "$USE_X_DISPLAY" = "1" ]; then
    CHROMIUM_CMD+=(--ozone-platform=x11)
    log "Chromium mode: X11 display (DISPLAY=${DISPLAY:-:99})"
else
    CHROMIUM_CMD+=(--headless=new --disable-gpu)
    log "Chromium mode: headless"
fi

# Auto-accept getUserMedia permission dialogs. Always on so Teams
# does not stall waiting for a click.
CHROMIUM_CMD+=(--use-fake-ui-for-media-stream)

# Fake-media toggle (Phase 4 readiness). USE_FAKE_MEDIA=1 keeps the
# synthetic audio device (default since the original implementation);
# USE_FAKE_MEDIA=0 lets Chromium see the real PulseAudio source
# (virtual_mic.monitor). Headless Chromium cannot enumerate real
# PulseAudio sources, so USE_FAKE_MEDIA=0 only makes sense together
# with USE_X_DISPLAY=1.
if [ "$USE_FAKE_MEDIA" = "1" ]; then
    CHROMIUM_CMD+=(
        --use-fake-device-for-media-stream
        --use-file-for-fake-audio-capture="$FAKE_AUDIO"
    )
    log "audio mode: fake device (Chromium reads $FAKE_AUDIO)"
else
    log "audio mode: real PulseAudio source (virtual_mic.monitor)"
fi

# ---------------------------------------------------------------------------
# 5. Supervisor.
# ---------------------------------------------------------------------------
CHROMIUM_PID=""
TSHARK_PID=""
LISTENER_PID=""
XVFB_PID=""
X11VNC_PID=""
NOVNC_PID=""

cleanup() {
    log "shutting down"
    [ -n "$CHROMIUM_PID" ]   && kill "$CHROMIUM_PID"   2>/dev/null || true
    [ -n "$FORWARDER_PID" ]  && kill "$FORWARDER_PID"  2>/dev/null || true
    [ -n "$TSHARK_PID" ]     && kill "$TSHARK_PID"     2>/dev/null || true
    # Kill the listener's whole process group (listener + its parec child)
    # by sending SIGTERM to its pgid.
    [ -n "$LISTENER_PID" ]   && kill -- -"$LISTENER_PID" 2>/dev/null || true
    [ -n "$PULSE_PID" ]      && kill "$PULSE_PID"      2>/dev/null || true
    [ -n "$X11VNC_PID" ]     && kill "$X11VNC_PID"     2>/dev/null || true
    [ -n "$XVFB_PID" ]       && kill "$XVFB_PID"       2>/dev/null || true
    [ -n "$NOVNC_PID" ]      && kill "$NOVNC_PID"      2>/dev/null || true
    # Belt-and-braces: if we lost PULSE_PID for any reason, kill any
    # remaining pulseaudio processes we started.
    pkill -f 'pulseaudio --daemonize' 2>/dev/null || true
    pkill -f 'tools/listener.py'      2>/dev/null || true
    pkill -x xvfb    2>/dev/null || true
    pkill -x x11vnc  2>/dev/null || true
    pkill -f 'tools/novnc_server.py' 2>/dev/null || true
    exit 0
}
trap cleanup SIGTERM SIGINT

start_chromium() {
    log "starting chromium (cdp 127.0.0.1:${CDP_INTERNAL_PORT})"
    "${CHROMIUM_CMD[@]}" \
        > "$LOG_DIR/chromium/stdout.log" 2> "$LOG_DIR/chromium/stderr.log" &
    CHROMIUM_PID=$!
    log "chromium pid $CHROMIUM_PID"
}

# Chromium 131+ in the Playwright image binds the CDP server to
# 127.0.0.1 only, ignoring --remote-debugging-address. We start a tiny
# TCP forwarder on 0.0.0.0:CDP_PORT that proxies to 127.0.0.1:CDP_INTERNAL_PORT
# so the published port actually reaches the browser.
FORWARDER_PID=""
start_forwarder() {
    log "starting CDP forwarder on 0.0.0.0:${CDP_PORT} -> 127.0.0.1:${CDP_INTERNAL_PORT}"
    CDP_PORT="$CDP_PORT" CDP_INTERNAL_PORT="$CDP_INTERNAL_PORT" \
        python3 /app/tools/_cdp_forwarder.py \
        > "$LOG_DIR/forwarder.log" 2>&1 &
    FORWARDER_PID=$!
    log "forwarder pid $FORWARDER_PID"
}

start_tshark() {
    log "starting tshark on default-route interface"
    # Clean up any stale .pid files from previous runs. The old tshark
    # processes are gone but the supervisor used to leave their pid
    # files behind.
    rm -f "$CAPTURE_DIR"/*.pid 2>/dev/null || true

    SESSION="teams_$(date +%Y%m%d_%H%M%S)"
    PCAP="$CAPTURE_DIR/${SESSION}.pcap"
    # Always capture on the default-route interface. In K8s + Docker the
    # netns plan doesn't work (seccomp blocks `unshare -n`), so the veth
    # pair is unused and Chromium's real Teams traffic flows through the
    # default-route interface (eth0). The previous fallback that picked
    # `veth0-host` only fired when the veth pair was *missing*, but on
    # K8s the pair was created successfully and just sat empty, so the
    # fallback never kicked in. See AGENTS.md for details.
    CAP_IFACE=$(ip route | awk '/default/ {print $5; exit}')
    if [ -z "$CAP_IFACE" ] || ! ip link show "$CAP_IFACE" >/dev/null 2>&1; then
        CAP_IFACE="any"
    fi
    # Pre-create the pcap as 0666 so the host user (the bind mount
    # point is owned by the project owner) can read it. tshark opens
    # the file with O_CREAT|O_TRUNC and would otherwise produce 0600
    # owned by tshark's dropped-priv user.
    : > "$PCAP"
    chmod 666 "$PCAP"
    tshark -i "$CAP_IFACE" \
           -f "${TEAMS_CAPTURE_FILTER:-not arp and not icmp}" \
           -w "$PCAP" -F pcap \
        > "$LOG_DIR/tshark/stdout.log" 2> "$LOG_DIR/tshark/stderr.log" &
    TSHARK_PID=$!
    echo "$TSHARK_PID" > "$CAPTURE_DIR/${SESSION}.pid"
    echo "$PCAP"     > "$LOG_DIR/last_pcap"
    log "tshark pid $TSHARK_PID on $CAP_IFACE -> $PCAP"
}

# ---------------------------------------------------------------------------
# 5a. Listener (capture-system mode).
#
# This is the *working* path for transcribing remote-party audio in a
# Teams call. The WebSocket path (tool listener --start, used by the
# page-side JS hook __teamsStreamRemote) is blocked by Teams' CSP — see
# `.pi/skills/transcripts/SKILL.md`. capture-system spawns `parec` on
# PulseAudio's virtual_mic.monitor source, pipes 16 kHz mono Int16 PCM
# through webrtcvad (VAD) and Vosk (ASR), and writes each finalized
# segment to /data/transcripts/transcript-*.txt — bind-mounted to the
# host. The host can then read the latest transcript via
# `tool transcribe --get-latest`.
#
# We launch the listener in its own session (setsid) so its parec child
# is in a separate process group; the cleanup trap then kills the whole
# group with `kill -- -$LISTENER_PID`.
#
# The model is auto-downloaded by tools/listener.py itself on first run
# (--capture-system checks find_vosk_model and downloads if missing), so
# no separate --setup step is needed here.
# ---------------------------------------------------------------------------
start_listener() {
    if [ "$LISTENER_AUTOSTART" != "1" ]; then
        log "listener autostart disabled (LISTENER_AUTOSTART=$LISTENER_AUTOSTART)"
        LISTENER_PID=""
        return 0
    fi

    log "starting listener (capture-system on $LISTENER_SINK_MONITOR, vosk=$LISTENER_VOSK_MODEL, vad-mode=$LISTENER_VAD_MODE)"
    : > "$LISTENER_LOG_FILE"
    chmod 666 "$LISTENER_LOG_FILE" 2>/dev/null || true

    setsid python3 /app/tools/listener.py \
            --capture-system \
            --sink-monitor "$LISTENER_SINK_MONITOR" \
            --vosk-model "$LISTENER_VOSK_MODEL" \
            --vad-mode "$LISTENER_VAD_MODE" \
            >> "$LISTENER_LOG_FILE" 2>&1 &
    LISTENER_PID=$!
    log "listener pid $LISTENER_PID (log: $LISTENER_LOG_FILE)"

    # Give it a few seconds to detect PulseAudio / sink-monitor / model
    # issues. If it dies within this window, leave LISTENER_PID empty so
    # the supervisor doesn't try to restart it in a tight loop.
    sleep 3
    if ! kill -0 "$LISTENER_PID" 2>/dev/null; then
        log "WARNING: listener exited within 3s of startup; check $LISTENER_LOG_FILE"
        LISTENER_PID=""
    fi
}

# ---------------------------------------------------------------------------
# 5b. Xvfb + x11vnc (Phase 1 of docs/vnc-physical-operations.md).
#
# These start a virtual display and a VNC server so a human can connect
# to the in-container browser with a real mouse and keyboard. In
# Phase 1 Chromium is still --headless=new, so the display is empty;
# Phase 2 wires Chromium to USE_X_DISPLAY so the browser renders here.
# The x11vnc `-bg` flag daemonizes it; we use pgrep to find the actual
# background PID since the parent returns immediately.
# ---------------------------------------------------------------------------
start_xvfb() {
    if [ "$USE_X_DISPLAY" != "1" ]; then
        log "USE_X_DISPLAY=$USE_X_DISPLAY; skipping Xvfb"
        XVFB_PID=""
        return 0
    fi
    log "starting Xvfb on ${VNC_DISPLAY} (geometry ${VNC_GEOMETRY})"
    # -ac disables host access control (we restrict via VNC_PASSWORD
    # and an open port only on the agent container's loopback interface).
    # -nolisten tcp prevents Xvfb from binding its own TCP listener; we
    # expose the display only via x11vnc.
    Xvfb "${VNC_DISPLAY}" -screen 0 "${VNC_GEOMETRY}" -ac -nolisten tcp \
        > "$LOG_DIR/xvfb.log" 2>&1 &
    XVFB_PID=$!
    sleep 1
    if ! kill -0 "$XVFB_PID" 2>/dev/null; then
        log "ERROR: Xvfb died within 1s; check $LOG_DIR/xvfb.log"
        XVFB_PID=""
        return 1
    fi
    export DISPLAY="${VNC_DISPLAY}"
    log "Xvfb pid $XVFB_PID listening on ${VNC_DISPLAY}"
}

start_x11vnc() {
    if [ "$USE_X_DISPLAY" != "1" ]; then
        log "USE_X_DISPLAY=$USE_X_DISPLAY; skipping x11vnc"
        X11VNC_PID=""
        return 0
    fi
    local passwd_args=()
    if [ -n "$VNC_PASSWORD" ]; then
        mkdir -p /root/.vnc
        # x11vnc -storepasswd writes the password file; x11vnc later
        # reads it via -rfbauth. We do this at startup so the password
        # is set before the VNC port opens.
        x11vnc -storepasswd "$VNC_PASSWORD" /root/.vnc/passwd 2>>"$LOG_DIR/x11vnc.log" \
            || log "WARNING: x11vnc -storepasswd failed; VNC will be open"
        passwd_args=(-rfbauth /root/.vnc/passwd)
    else
        log "VNC_PASSWORD is empty; running x11vnc without authentication"
    fi
    log "starting x11vnc on :${VNC_PORT} -> ${VNC_DISPLAY}"
    # -bg: daemonize. x11vnc returns immediately and the actual server
    #      is the child process, which we discover via pgrep below.
    # -forever: keep listening after the first client disconnects.
    # -shared: allow multiple clients simultaneously.
    # -threads: assume the Xlib / X server is thread-safe; spawn a
    #           thread per client. Without this, x11vnc runs
    #           single-threaded and the libvncserver event loop
    #           starves on a busy X server (Xvfb + Chromium), so
    #           clients connect (Recv-Q accumulates) but never get
    #           RFB responses. This was the underlying cause of the
    #           "noVNC keeps loading" symptom.
    # -noxdamage: avoid X DAMAGE polling. On Xvfb, X DAMAGE hints make
    #             x11vnc spin at 70-80% CPU and starve the libvncserver
    #             event loop. The slower poll-based fallback is fine
    #             for our 1920x1080 framebuffer.
    # -nowf: disable wireframing (cosmetic optimization; reduces CPU).
    # -o: write the x11vnc log to a file we can read from the host.
    #
    # NOTE: We deliberately do NOT pass -httpdir here. x11vnc's
    # built-in HTTP server (libvncserver's https-none.c) has
    # multi-client hangs in the version shipping in Ubuntu 22.04
    # (Recv-Q accumulates but no response is ever written). The
    # noVNC web UI is served by tools/novnc_server.py on
    # $VNC_WEB_PORT (6080) instead, which proxies WebSocket traffic
    # to x11vnc on $VNC_PORT (5900).
    x11vnc -display "${VNC_DISPLAY}" -rfbport "${VNC_PORT}" \
           -forever -shared -threads -noxdamage -nowf -bg \
           -o "$LOG_DIR/x11vnc.log" \
           "${passwd_args[@]}" \
        > /dev/null 2>&1 || true
    # pgrep -x matches the exact name "x11vnc". The parent (-bg) exits
    # quickly; the daemon is the long-running child.
    X11VNC_PID=$(pgrep -x x11vnc | head -1 || true)
    if [ -z "$X11VNC_PID" ]; then
        log "WARNING: x11vnc not detected after start; check $LOG_DIR/x11vnc.log"
        return 1
    fi
    log "x11vnc pid $X11VNC_PID on :${VNC_PORT}"
}

# ---------------------------------------------------------------------------
# 5c. noVNC web viewer (Phase 3 of docs/vnc-physical-operations.md).
#
# Starts a small Python HTTP + WebSocket server (tools/novnc_server.py)
# that serves the noVNC HTML from $NOVNC_WEB_DIR and bridges WebSocket
# traffic to the local x11vnc on $VNC_PORT. The user opens
# http://localhost:6080/vnc.html?autoconnect=1 in a host browser and
# interacts with the running Chromium via mouse and keyboard.
#
# Why a custom Python script instead of `websockify` (the historical
# choice)? websockify 0.10.0 (the version shipped in Ubuntu 22.04 via
# python3-websockify) has a bug in its HTTP-upgrade handling that
# causes x11vnc to log "webSocketsHandshake: unknown connection
# error" and reject every connection; the browser's noVNC JS then
# retries forever (the "keeps connecting, never connects" symptom).
# Our script uses the well-tested `websockets` + `aiohttp` libraries
# (already installed via requirements.txt) and does the WSS<->TCP
# framing itself, which sidesteps the bug.
# ---------------------------------------------------------------------------
start_novnc() {
    if [ "$NOVNC_AUTOSTART" != "1" ]; then
        log "novnc autostart disabled (NOVNC_AUTOSTART=$NOVNC_AUTOSTART)"
        NOVNC_PID=""
        return 0
    fi
    if [ ! -d "$NOVNC_WEB_DIR" ]; then
        log "ERROR: noVNC web dir $NOVNC_WEB_DIR not found; skipping"
        NOVNC_PID=""
        return 1
    fi
    log "starting novnc_server on :${VNC_WEB_PORT} -> 127.0.0.1:${VNC_PORT} (web=$NOVNC_WEB_DIR)"
    # novnc_server.py: <web-dir> <listen-port> <target-host:port>
    # listens on 0.0.0.0:<listen-port>, serves static files from <web-dir>,
    # and proxies WebSocket traffic to <target-host:port>.
    NOVNC_WEB_DIR="$NOVNC_WEB_DIR" \
    VNC_WEB_PORT="$VNC_WEB_PORT" \
    VNC_PORT="$VNC_PORT" \
        python3 /app/tools/novnc_server.py \
        > "$LOG_DIR/novnc.log" 2>&1 &
    NOVNC_PID=$!
    sleep 1
    if ! kill -0 "$NOVNC_PID" 2>/dev/null; then
        log "WARNING: novnc_server died within 1s; check $LOG_DIR/novnc.log"
        NOVNC_PID=""
        return 1
    fi
    log "novnc_server pid $NOVNC_PID on :${VNC_WEB_PORT}"
}

# Start Xvfb + x11vnc BEFORE Chromium so $DISPLAY is set when
# Chromium forks (Phase 2 of docs/vnc-physical-operations.md). When
# USE_X_DISPLAY=0 both functions are no-ops, so the legacy headless
# ordering is unchanged.
start_xvfb
start_x11vnc
start_chromium
# Give chromium a moment to bind CDP before tshark starts.
sleep 2
start_forwarder
sleep 1
start_tshark
start_listener
# noVNC web viewer (custom aiohttp + websockets bridge, see
# start_novnc function comment). Operates independently of
# USE_X_DISPLAY — both can be on or off.
start_novnc

log "supervisor running (chromium=$CHROMIUM_PID forwarder=$FORWARDER_PID tshark=$TSHARK_PID listener=$LISTENER_PID xvfb=$XVFB_PID x11vnc=$X11VNC_PID novnc=$NOVNC_PID)"
while true; do
    if ! kill -0 "$CHROMIUM_PID" 2>/dev/null; then
        log "chromium died; restarting in 2s"
        sleep 2
        start_chromium
    fi
    if ! kill -0 "$TSHARK_PID" 2>/dev/null; then
        log "tshark died; restarting"
        sleep 1
        start_tshark
    fi
    if [ -n "$FORWARDER_PID" ] && ! kill -0 "$FORWARDER_PID" 2>/dev/null; then
        log "forwarder died; restarting"
        sleep 1
        start_forwarder
    fi
    if [ -n "$LISTENER_PID" ] && ! kill -0 "$LISTENER_PID" 2>/dev/null; then
        log "listener died; restarting"
        sleep 2
        start_listener
    fi
    if [ "$USE_X_DISPLAY" = "1" ]; then
        if [ -n "$XVFB_PID" ] && ! kill -0 "$XVFB_PID" 2>/dev/null; then
            log "xvfb died; restarting"
            start_xvfb || true
        fi
        if [ -n "$X11VNC_PID" ] && ! kill -0 "$X11VNC_PID" 2>/dev/null; then
            log "x11vnc died; restarting"
            start_x11vnc || true
        fi
    fi
    if [ -n "$NOVNC_PID" ] && ! kill -0 "$NOVNC_PID" 2>/dev/null; then
        log "novnc_server died; restarting"
        start_novnc || true
    fi
    sleep 5
done
