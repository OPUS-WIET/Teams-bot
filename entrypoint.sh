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
# 2. Bring up a veth pair (just to have a stable interface name for
#    tshark). Both ends live in the container's main netns; this is
#    not isolation, just a named capture point.
# ---------------------------------------------------------------------------
if ! ip link show "$IFACE_OUTSIDE" >/dev/null 2>&1; then
    log "creating veth pair $IFACE_INSIDE <-> $IFACE_OUTSIDE"
    ip link add "$IFACE_INSIDE" type veth peer name "$IFACE_OUTSIDE" 2>>"$LOG_DIR/entrypoint.log" || \
        log "veth create failed (continuing — will capture on main iface)"
    ip link set "$IFACE_INSIDE" up 2>/dev/null || true
    ip link set "$IFACE_OUTSIDE" up 2>/dev/null || true
    ip addr add 10.200.200.1/24 dev "$IFACE_INSIDE" 2>/dev/null || true
    ip addr add 10.200.200.2/24 dev "$IFACE_OUTSIDE" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# 3. Set up PulseAudio virtual microphone.
#    We create a null-sink named "virtual_mic" whose monitor source
#    is what Chromium will see as a real microphone. Audio is injected
#    into the sink via `paplay` (see tools/stream.py --speak / --inject-audio).
# ---------------------------------------------------------------------------
PULSE_PID=""

write_pulse_config() {
    mkdir -p /etc/pulse/daemon.conf.d /etc/pulse/default.pa.d

    # Allow running PulseAudio as root (we are root in this container)
    # and never exit on idle (no clients = idle in PA's view).
    cat > /etc/pulse/daemon.conf.d/teams.conf <<'EOF'
allow-root = yes
exit-idle-time = -1
enable-shm = false
EOF

    # Load the null-sink and set its monitor as the default source.
    # This file is included by the system default.pa at startup.
    cat > /etc/pulse/default.pa.d/teams-virtual-mic.pa <<'EOF'
# Teams virtual microphone
load-module module-null-sink sink_name=virtual_mic sink_properties=device.description="Teams_Virtual_Mic"
set-default-source virtual_mic.monitor
set-default-sink virtual_mic
EOF
}

start_pulseaudio() {
    write_pulse_config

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
# ---------------------------------------------------------------------------
CHROMIUM_CMD=(
    "$CHROMIUM_BIN"
    --headless=new
    --no-sandbox
    --disable-dev-shm-usage
    --disable-gpu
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
    # Auto-accept getUserMedia permission dialogs.
    # We use the FAKE device (synthetic, always present) so that
    # getUserMedia() succeeds in headless mode — headless Chromium
    # does NOT enumerate PulseAudio audio inputs. The fake device
    # plays the file below; we keep a long silent file as the default
    # so the mic is silent until audio is injected via Web Audio API
    # track replacement (see tools/stream.py --speak / --inject-audio).
    --use-fake-ui-for-media-stream
    --use-fake-device-for-media-stream
    --use-file-for-fake-audio-capture="$FAKE_AUDIO"
    --autoplay-policy=no-user-gesture-required
    about:blank
)

# ---------------------------------------------------------------------------
# 5. Supervisor.
# ---------------------------------------------------------------------------
CHROMIUM_PID=""
TSHARK_PID=""
LISTENER_PID=""

cleanup() {
    log "shutting down"
    [ -n "$CHROMIUM_PID" ]   && kill "$CHROMIUM_PID"   2>/dev/null || true
    [ -n "$FORWARDER_PID" ]  && kill "$FORWARDER_PID"  2>/dev/null || true
    [ -n "$TSHARK_PID" ]     && kill "$TSHARK_PID"     2>/dev/null || true
    # Kill the listener's whole process group (listener + its parec child)
    # by sending SIGTERM to its pgid.
    [ -n "$LISTENER_PID" ]   && kill -- -"$LISTENER_PID" 2>/dev/null || true
    [ -n "$PULSE_PID" ]      && kill "$PULSE_PID"      2>/dev/null || true
    # Belt-and-braces: if we lost PULSE_PID for any reason, kill any
    # remaining pulseaudio processes we started.
    pkill -f 'pulseaudio --daemonize' 2>/dev/null || true
    pkill -f 'tools/listener.py'      2>/dev/null || true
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
    log "starting tshark on $IFACE_OUTSIDE"
    # Clean up any stale .pid files from previous runs. The old tshark
    # processes are gone but the supervisor used to leave their pid
    # files behind.
    rm -f "$CAPTURE_DIR"/*.pid 2>/dev/null || true

    SESSION="teams_$(date +%Y%m%d_%H%M%S)"
    PCAP="$CAPTURE_DIR/${SESSION}.pcap"
    # We dropped the netns plan, so Chromium's traffic goes out on the
    # container's default-route interface. If $IFACE_OUTSIDE isn't
    # usable, pick the default route's iface.
    CAP_IFACE="$IFACE_OUTSIDE"
    if ! ip link show "$CAP_IFACE" >/dev/null 2>&1 \
       || [ -z "$(ip -br addr show "$CAP_IFACE" 2>/dev/null | awk '{print $3}')" ]; then
        CAP_IFACE=$(ip route | awk '/default/ {print $5; exit}')
    fi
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

start_chromium
# Give chromium a moment to bind CDP before tshark starts.
sleep 2
start_forwarder
sleep 1
start_tshark
start_listener

log "supervisor running (chromium=$CHROMIUM_PID forwarder=$FORWARDER_PID tshark=$TSHARK_PID listener=$LISTENER_PID)"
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
    sleep 5
done
