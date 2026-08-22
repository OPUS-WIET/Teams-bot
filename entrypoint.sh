#!/bin/bash
#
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

# --- Constants ---
readonly PROFILE_DIR="${TEAMS_DATA_DIR:-/data}/chromium-profile"
readonly LOG_DIR="${TEAMS_LOGS_DIR:-/logs}"
readonly CAPTURE_DIR="${TEAMS_CAPTURES_DIR:-/captures}"
readonly XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}"

# Per-pair credentials (Phase P6)
readonly PAIR_SECRETS_BASE="/etc/pair-secrets"

# Listener configuration
readonly LISTENER_AUTOSTART="${LISTENER_AUTOSTART:-1}"
readonly LISTENER_VOSK_MODEL="${LISTENER_VOSK_MODEL:-vosk-model-en-us-0.22-lgraph}"
readonly LISTENER_VAD_MODE="${LISTENER_VAD_MODE:-2}"
readonly LISTENER_SINK_MONITOR="${LISTENER_SINK_MONITOR:-virtual_mic.monitor}"

# CDP ports
readonly CDP_PORT="${CDP_PORT:-9222}"
readonly CDP_INTERNAL_PORT="${CDP_INTERNAL_PORT:-9223}"

# VNC / X display (Phase 1)
readonly USE_X_DISPLAY="${USE_X_DISPLAY:-1}"
readonly USE_FAKE_MEDIA="${USE_FAKE_MEDIA:-1}"
readonly VNC_DISPLAY="${VNC_DISPLAY:-:99}"
readonly VNC_PORT="${VNC_PORT:-5900}"
readonly VNC_WEB_PORT="${VNC_WEB_PORT:-6080}"
readonly VNC_GEOMETRY="${VNC_GEOMETRY:-1920x1080x24}"
readonly VNC_PASSWORD="${VNC_PASSWORD:-}"

# noVNC web viewer (Phase 3)
readonly NOVNC_AUTOSTART="${NOVNC_AUTOSTART:-1}"
readonly NOVNC_WEB_DIR="${NOVNC_WEB_DIR:-/usr/share/novnc}"

# Capture interface (legacy vars kept for log compatibility)
readonly IFACE_OUTSIDE="${TEAMS_IFACE:-veth0-host}"
readonly IFACE_INSIDE="${TEAMS_IFACE_INSIDE:-veth0-teams}"

# v4l2loopback configuration
readonly USE_V4L2_CAMERA="${USE_V4L2_CAMERA:-0}"
readonly V4L2_DEVICE_NR="${V4L2_DEVICE_NR:-10}"
readonly V4L2_CARD_LABEL="${V4L2_CARD_LABEL:-Teams Virtual Cam}"
readonly V4L2_DEVICE="/dev/video${V4L2_DEVICE_NR}"

# --- Globals (PIDs managed by supervisor) ---
CHROMIUM_BIN=""
CHROMIUM_CMD=()
CHROMIUM_PID=""
FORWARDER_PID=""
TSHARK_PID=""
LISTENER_PID=""
PULSE_PID=""
XVFB_PID=""
X11VNC_PID=""
NOVNC_PID=""
V4L2_FEED_PID=""
FAKE_AUDIO=""
FAKE_VIDEO=""
LISTENER_LOG_FILE=""

#######################################
# Log message with timestamp.
# Arguments:
#   Message strings
# Outputs:
#   Timestamped message to stdout and log file
#######################################
log() {
    echo "[entrypoint] $(date -Iseconds) $*" | tee -a "${LOG_DIR}/entrypoint.log"
}

#######################################
# Create required directories and set permissions.
#######################################
setup_directories() {
    mkdir -p "${LOG_DIR}" "${CAPTURE_DIR}" "${PROFILE_DIR}" \
             "${LOG_DIR}/chromium" "${LOG_DIR}/tshark" "${PROFILE_DIR}"
    mkdir -p "${XDG_RUNTIME_DIR}/pulse" 2>/dev/null || true

    # tshark drops privileges; ensure dirs are writable
    chmod 777 "${LOG_DIR}" "${CAPTURE_DIR}" "${PROFILE_DIR}" 2>/dev/null || true
}

#######################################
# Load per-pair credentials from projected volume.
#######################################
load_pair_credentials() {
    if [[ -z "${HOSTNAME:-}" ]] || [[ ! -d "${PAIR_SECRETS_BASE}/${HOSTNAME}" ]]; then
        return 0
    fi

    local secrets_dir="${PAIR_SECRETS_BASE}/${HOSTNAME}"

    if [[ -f "${secrets_dir}/TEAMS_EMAIL" ]]; then
        export TEAMS_EMAIL="$(cat "${secrets_dir}/TEAMS_EMAIL")"
        log "loaded per-pair TEAMS_EMAIL from ${secrets_dir}"
    fi
    if [[ -f "${secrets_dir}/TEAMS_PASSWORD" ]]; then
        export TEAMS_PASSWORD="$(cat "${secrets_dir}/TEAMS_PASSWORD")"
        log "loaded per-pair TEAMS_PASSWORD from ${secrets_dir}"
    fi
    if [[ -f "${secrets_dir}/OPENAI_API_KEY" ]]; then
        export OPENAI_API_KEY="$(cat "${secrets_dir}/OPENAI_API_KEY")"
        log "loaded per-pair OPENAI_API_KEY from ${secrets_dir}"
    fi
}

#######################################
# Locate the Chromium binary.
# Sets:
#   CHROMIUM_BIN
# Returns:
#   0 on success, exits on failure
#######################################
find_chromium() {
    local candidates=(
        "/usr/bin/chromium"
        "/usr/bin/chromium-browser"
        "/usr/bin/google-chrome"
        "/ms-playwright/chromium-*/chrome-linux/chrome"
        "/ms-playwright/chromium-*/chrome-linux64/chrome"
    )

    if [[ -n "${CHROMIUM_BIN:-}" ]] && [[ -x "${CHROMIUM_BIN}" ]]; then
        return 0
    fi

    local cand
    for cand in "${candidates[@]}"; do
        # shellcheck disable=SC2086
        for expanded in ${cand}; do
            if [[ -x "${expanded}" ]]; then
                CHROMIUM_BIN="${expanded}"
                log "using chromium at ${CHROMIUM_BIN}"
                return 0
            fi
        done
    done

    log "ERROR: no chromium binary found in /usr/bin or /ms-playwright"
    exit 1
}

#######################################
# Generate default fake audio file (60s silence).
#######################################
generate_fake_audio() {
    FAKE_AUDIO="${TEAMS_DATA_DIR:-/data}/fake-audio.wav"
    if [[ ! -s "${FAKE_AUDIO}" ]]; then
        log "generating default fake-audio.wav (60s silence)"
        python3 - <<'PY' "${FAKE_AUDIO}"
import sys, wave
path = sys.argv[1]
with wave.open(path, "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(b"\x00\x00" * 16000 * 60)
PY
    fi
}

#######################################
# Generate default fake video file (30s test pattern).
#######################################
generate_fake_video() {
    FAKE_VIDEO="${TEAMS_DATA_DIR:-/data}/fake-video.y4m"
    if [[ ! -s "${FAKE_VIDEO}" ]]; then
        log "generating default fake-video.y4m (30s test pattern)"
        ffmpeg -f lavfi -i testsrc=duration=30:size=1280x720:rate=30 \
               -pix_fmt yuv420p -f yuv4mpegpipe "${FAKE_VIDEO}" \
               > "${LOG_DIR}/ffmpeg_fake_video.log" 2>&1
        if [[ $? -ne 0 ]]; then
            log "WARNING: ffmpeg failed to generate fake-video.y4m; check ${LOG_DIR}/ffmpeg_fake_video.log"
        else
            log "fake-video.y4m generated at ${FAKE_VIDEO}"
        fi
    fi
}

#######################################
# Verify PulseAudio config files exist.
# Returns:
#   0 if present, exits on failure
#######################################
verify_pulseaudio_config() {
    if [[ ! -f /etc/pulse/daemon.conf.d/teams.conf ]] \
       || [[ ! -f /etc/pulse/default.pa.d/teams-virtual-mic.pa ]]; then
        log "FATAL: /etc/pulse/{daemon.conf.d/teams.conf,default.pa.d/teams-virtual-mic.pa} not present."
        log "       The image must be rebuilt with the docker/pulse/ files COPYed in."
        exit 1
    fi
}

#######################################
# Start PulseAudio daemon.
# Sets:
#   PULSE_PID
#######################################
start_pulseaudio() {
    log "starting pulseaudio (user mode, no /dev/snd)"
    pulseaudio --daemonize --system=false \
        --exit-idle-time=-1 --disable-shm \
        > "${LOG_DIR}/pulseaudio.stdout.log" 2> "${LOG_DIR}/pulseaudio.stderr.log"

    sleep 0.2
    PULSE_PID=$(pgrep -f 'pulseaudio --daemonize' | head -1 || true)
    if [[ -z "${PULSE_PID}" ]]; then
        PULSE_PID=$(pgrep -x pulseaudio | head -1 || true)
    fi
    log "pulseaudio pid ${PULSE_PID:-unknown}"

    # Wait for daemon to be ready (max 10s)
    local i
    for i in $(seq 1 20); do
        if pactl info >/dev/null 2>&1; then
            log "pulseaudio ready after ${i} attempts"
            break
        fi
        sleep 0.5
    done

    if ! pactl info >/dev/null 2>&1; then
        log "ERROR: pulseaudio failed to start within 10s"
        cat "${LOG_DIR}/pulseaudio.stderr.log" 2>/dev/null || true
        exit 1
    fi

    if ! pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -qx virtual_mic; then
        log "ERROR: virtual_mic sink not found"
        pactl list short sinks 2>/dev/null || true
        exit 1
    fi
    log "virtual_mic sink ready; default-source=$(pactl get-default-source 2>/dev/null || echo 'unknown')"
}

#######################################
# Set up v4l2loopback virtual camera.
# Sets:
#   V4L2_FEED_PID
# Returns:
#   0 on success, 1 on failure (falls back to fake video)
#######################################
setup_v4l2loopback() {
    if [[ "${USE_V4L2_CAMERA}" != "1" ]]; then
        log "v4l2loopback disabled (USE_V4L2_CAMERA=${USE_V4L2_CAMERA})"
        return 0
    fi

    log "setting up v4l2loopback virtual camera: ${V4L2_DEVICE} (${V4L2_CARD_LABEL})"

    # Check if module exists for current kernel, build if needed
    if ! modinfo v4l2loopback >/dev/null 2>&1; then
        log "v4l2loopback module not found for kernel $(uname -r), building via dkms..."
        timeout 30 dkms add -m v4l2loopback -v 0.12.7 2>/dev/null || true
        timeout 60 dkms build -m v4l2loopback -v 0.12.7 -k "$(uname -r)" 2>/dev/null || true
        timeout 30 dkms install -m v4l2loopback -v 0.12.7 -k "$(uname -r)" 2>/dev/null || true
        if ! modinfo v4l2loopback >/dev/null 2>&1; then
            log "WARNING: dkms build failed or timed out, falling back to fake video mode"
            USE_V4L2_CAMERA=0
            return 1
        fi
    fi

    # Load kernel module (creates /dev/videoX)
    modprobe v4l2loopback \
        devices=1 \
        video_nr="${V4L2_DEVICE_NR}" \
        card_label="${V4L2_CARD_LABEL}" \
        exclusive_caps=1 \
        > "${LOG_DIR}/v4l2loopback_load.log" 2>&1

    # Wait for device to appear
    local i
    for i in $(seq 1 10); do
        if [[ -c "${V4L2_DEVICE}" ]]; then
            log "v4l2loopback device ready at ${V4L2_DEVICE}"
            break
        fi
        sleep 0.5
    done

    if [[ ! -c "${V4L2_DEVICE}" ]]; then
        log "ERROR: ${V4L2_DEVICE} not created; check ${LOG_DIR}/v4l2loopback_load.log"
        cat "${LOG_DIR}/v4l2loopback_load.log" 2>/dev/null || true
        log "Falling back to fake video mode"
        USE_V4L2_CAMERA=0
        return 1
    fi

    # Set permissions so chromium can access
    chmod 666 "${V4L2_DEVICE}" 2>/dev/null || true

    start_v4l2_feed
}

#######################################
# Start v4l2 feed loop.
# Sets:
#   V4L2_FEED_PID
#######################################
start_v4l2_feed() {
    local video_file="${V4L2_FEED_VIDEO:-${FAKE_VIDEO}}"

    if [[ ! -s "${video_file}" ]]; then
        log "WARNING: feed video ${video_file} not found, generating default"
        ffmpeg -f lavfi -i testsrc=duration=30:size=1280x720:rate=30 \
               -pix_fmt yuv420p -f yuv4mpegpipe "${video_file}" \
               > "${LOG_DIR}/ffmpeg_fake_video.log" 2>&1
    fi

    log "starting v4l2 feed loop: ${video_file} -> ${V4L2_DEVICE}"
    ffmpeg -re -stream_loop -1 -i "${video_file}" \
           -f v4l2 -pix_fmt yuv420p "${V4L2_DEVICE}" \
           > "${LOG_DIR}/v4l2_feed.log" 2>&1 &
    V4L2_FEED_PID=$!
    log "v4l2 feed pid ${V4L2_FEED_PID}"
}

#######################################
# Stop v4l2 feed and unload module.
#######################################
stop_v4l2_feed() {
    [[ -n "${V4L2_FEED_PID}" ]] && kill "${V4L2_FEED_PID}" 2>/dev/null || true
    modprobe -r v4l2loopback 2>/dev/null || true
}

#######################################
# Build Chromium command array.
# Sets:
#   CHROMIUM_CMD
#######################################
build_chromium_cmd() {
    local viewport_width="${BROWSER_VIEWPORT_WIDTH:-1920}"
    local viewport_height="${BROWSER_VIEWPORT_HEIGHT:-1080}"

    CHROMIUM_CMD=(
        "${CHROMIUM_BIN}"
        --no-sandbox
        --disable-dev-shm-usage
        --hide-scrollbars
        --window-size="${viewport_width},${viewport_height}"
        --remote-debugging-port="${CDP_INTERNAL_PORT}"
        --remote-allow-origins=*
        --user-data-dir="${PROFILE_DIR}"
        --autoplay-policy=no-user-gesture-required
        about:blank
    )

    # Display-mode toggle (Phase 2)
    if [[ "${USE_X_DISPLAY}" = "1" ]]; then
        CHROMIUM_CMD+=(--ozone-platform=x11 --enable-unsafe-swiftshader)
        log "Chromium mode: X11 display (DISPLAY=${DISPLAY:-:99})"
    else
        CHROMIUM_CMD+=(--headless=new --disable-gpu --enable-unsafe-swiftshader)
        log "Chromium mode: headless"
    fi

    # Auto-accept getUserMedia permission dialogs
    CHROMIUM_CMD+=(--use-fake-ui-for-media-stream)

    # Media configuration
    if [[ "${USE_V4L2_CAMERA}" = "1" ]]; then
        log "video mode: v4l2loopback device (${V4L2_DEVICE})"
        CHROMIUM_CMD+=(--use-file-for-fake-audio-capture="${FAKE_AUDIO}")
        log "audio mode: fake device (Chromium reads ${FAKE_AUDIO})"
    elif [[ "${USE_FAKE_MEDIA}" = "1" ]]; then
        CHROMIUM_CMD+=(
            --use-fake-device-for-media-stream
            --use-file-for-fake-audio-capture="${FAKE_AUDIO}"
            --use-file-for-fake-video-capture="${FAKE_VIDEO}"
        )
        log "audio mode: fake device (Chromium reads ${FAKE_AUDIO})"
        log "video mode: fake device (Chromium reads ${FAKE_VIDEO})"
    else
        log "audio mode: real PulseAudio source (virtual_mic.monitor)"
        log "video mode: real camera (no fake device)"
    fi
}

#######################################
# Start Chromium browser.
# Sets:
#   CHROMIUM_PID
#######################################
start_chromium() {
    log "starting chromium (cdp 127.0.0.1:${CDP_INTERNAL_PORT})"
    "${CHROMIUM_CMD[@]}" \
        > "${LOG_DIR}/chromium/stdout.log" 2> "${LOG_DIR}/chromium/stderr.log" &
    CHROMIUM_PID=$!
    log "chromium pid ${CHROMIUM_PID}"
}

#######################################
# Start CDP forwarder (0.0.0.0:CDP_PORT -> 127.0.0.1:CDP_INTERNAL_PORT).
# Sets:
#   FORWARDER_PID
#######################################
start_forwarder() {
    log "starting CDP forwarder on 0.0.0.0:${CDP_PORT} -> 127.0.0.1:${CDP_INTERNAL_PORT}"
    CDP_PORT="${CDP_PORT}" CDP_INTERNAL_PORT="${CDP_INTERNAL_PORT}" \
        python3 /app/tools/_cdp_forwarder.py \
        > "${LOG_DIR}/forwarder.log" 2>&1 &
    FORWARDER_PID=$!
    log "forwarder pid ${FORWARDER_PID}"
}

#######################################
# Start tshark packet capture.
# Sets:
#   TSHARK_PID
#######################################
start_tshark() {
    log "starting tshark on default-route interface"

    # Clean up stale .pid files
    rm -f "${CAPTURE_DIR}"/*.pid 2>/dev/null || true

    local session="teams_$(date +%Y%m%d_%H%M%S)"
    local pcap="${CAPTURE_DIR}/${session}.pcap"

    # Always capture on the default-route interface
    local cap_iface
    cap_iface=$(ip route | awk '/default/ {print $5; exit}')
    if [[ -z "${cap_iface}" ]] || ! ip link show "${cap_iface}" >/dev/null 2>&1; then
        cap_iface="any"
    fi

    # Pre-create pcap as 0666 for host readability
    : > "${pcap}"
    chmod 666 "${pcap}"

    tshark -i "${cap_iface}" \
           -f "${TEAMS_CAPTURE_FILTER:-not arp and not icmp}" \
           -w "${pcap}" -F pcap \
        > "${LOG_DIR}/tshark/stdout.log" 2> "${LOG_DIR}/tshark/stderr.log" &
    TSHARK_PID=$!
    echo "${TSHARK_PID}" > "${CAPTURE_DIR}/${session}.pid"
    echo "${pcap}" > "${LOG_DIR}/last_pcap"
    log "tshark pid ${TSHARK_PID} on ${cap_iface} -> ${pcap}"
}

#######################################
# Start listener (capture-system mode).
# Sets:
#   LISTENER_PID
#   LISTENER_LOG_FILE
#######################################
start_listener() {
    if [[ "${LISTENER_AUTOSTART}" != "1" ]]; then
        log "listener autostart disabled (LISTENER_AUTOSTART=${LISTENER_AUTOSTART})"
        LISTENER_PID=""
        return 0
    fi

    LISTENER_LOG_FILE="${LISTENER_LOG_FILE:-${LOG_DIR}/system_capture_container.log}"

    log "starting listener (capture-system on ${LISTENER_SINK_MONITOR}, vosk=${LISTENER_VOSK_MODEL}, vad-mode=${LISTENER_VAD_MODE})"
    : > "${LISTENER_LOG_FILE}"
    chmod 666 "${LISTENER_LOG_FILE}" 2>/dev/null || true

    setsid python3 /app/tools/listener.py \
            --capture-system \
            --sink-monitor "${LISTENER_SINK_MONITOR}" \
            --vosk-model "${LISTENER_VOSK_MODEL}" \
            --vad-mode "${LISTENER_VAD_MODE}" \
            >> "${LISTENER_LOG_FILE}" 2>&1 &
    LISTENER_PID=$!
    log "listener pid ${LISTENER_PID} (log: ${LISTENER_LOG_FILE})"

    # Give it a few seconds to detect issues
    sleep 3
    if ! kill -0 "${LISTENER_PID}" 2>/dev/null; then
        log "WARNING: listener exited within 3s of startup; check ${LISTENER_LOG_FILE}"
        LISTENER_PID=""
    fi
}

#######################################
# Start Xvfb virtual display.
# Sets:
#   XVFB_PID
#   DISPLAY
#######################################
start_xvfb() {
    if [[ "${USE_X_DISPLAY}" != "1" ]]; then
        log "USE_X_DISPLAY=${USE_X_DISPLAY}; skipping Xvfb"
        XVFB_PID=""
        return 0
    fi

    log "starting Xvfb on ${VNC_DISPLAY} (geometry ${VNC_GEOMETRY})"
    Xvfb "${VNC_DISPLAY}" -screen 0 "${VNC_GEOMETRY}" -ac -nolisten tcp \
        > "${LOG_DIR}/xvfb.log" 2>&1 &
    XVFB_PID=$!
    sleep 1

    if ! kill -0 "${XVFB_PID}" 2>/dev/null; then
        log "ERROR: Xvfb died within 1s; check ${LOG_DIR}/xvfb.log"
        XVFB_PID=""
        return 1
    fi

    export DISPLAY="${VNC_DISPLAY}"
    log "Xvfb pid ${XVFB_PID} listening on ${VNC_DISPLAY}"
}

#######################################
# Start x11vnc server.
# Sets:
#   X11VNC_PID
#######################################
start_x11vnc() {
    if [[ "${USE_X_DISPLAY}" != "1" ]]; then
        log "USE_X_DISPLAY=${USE_X_DISPLAY}; skipping x11vnc"
        X11VNC_PID=""
        return 0
    fi

    local passwd_args=()
    if [[ -n "${VNC_PASSWORD}" ]]; then
        mkdir -p /root/.vnc
        x11vnc -storepasswd "${VNC_PASSWORD}" /root/.vnc/passwd \
            2>>"${LOG_DIR}/x11vnc.log" \
            || log "WARNING: x11vnc -storepasswd failed; VNC will be open"
        passwd_args=(-rfbauth /root/.vnc/passwd)
    else
        log "VNC_PASSWORD is empty; running x11vnc without authentication"
    fi

    log "starting x11vnc on :${VNC_PORT} -> ${VNC_DISPLAY}"
    x11vnc -display "${VNC_DISPLAY}" -rfbport "${VNC_PORT}" \
           -forever -shared -threads -noxdamage -nowf -bg \
           -o "${LOG_DIR}/x11vnc.log" \
           "${passwd_args[@]}" \
        > /dev/null 2>&1 || true

    # pgrep -x matches exact name "x11vnc"; parent (-bg) exits quickly
    X11VNC_PID=$(pgrep -x x11vnc | head -1 || true)
    if [[ -z "${X11VNC_PID}" ]]; then
        log "WARNING: x11vnc not detected after start; check ${LOG_DIR}/x11vnc.log"
        return 1
    fi
    log "x11vnc pid ${X11VNC_PID} on :${VNC_PORT}"
}

#######################################
# Start noVNC web viewer.
# Sets:
#   NOVNC_PID
#######################################
start_novnc() {
    if [[ "${NOVNC_AUTOSTART}" != "1" ]]; then
        log "novnc autostart disabled (NOVNC_AUTOSTART=${NOVNC_AUTOSTART})"
        NOVNC_PID=""
        return 0
    fi

    if [[ ! -d "${NOVNC_WEB_DIR}" ]]; then
        log "ERROR: noVNC web dir ${NOVNC_WEB_DIR} not found; skipping"
        NOVNC_PID=""
        return 1
    fi

    log "starting novnc_server on :${VNC_WEB_PORT} -> 127.0.0.1:${VNC_PORT} (web=${NOVNC_WEB_DIR})"
    NOVNC_WEB_DIR="${NOVNC_WEB_DIR}" \
    VNC_WEB_PORT="${VNC_WEB_PORT}" \
    VNC_PORT="${VNC_PORT}" \
        python3 /app/tools/novnc_server.py \
        > "${LOG_DIR}/novnc.log" 2>&1 &
    NOVNC_PID=$!
    sleep 1

    if ! kill -0 "${NOVNC_PID}" 2>/dev/null; then
        log "WARNING: novnc_server died within 1s; check ${LOG_DIR}/novnc.log"
        NOVNC_PID=""
        return 1
    fi
    log "novnc_server pid ${NOVNC_PID} on :${VNC_WEB_PORT}"
}

#######################################
# Cleanup all processes on exit.
#######################################
cleanup() {
    log "shutting down"
    [[ -n "${CHROMIUM_PID}" ]]   && kill "${CHROMIUM_PID}"   2>/dev/null || true
    [[ -n "${FORWARDER_PID}" ]]  && kill "${FORWARDER_PID}"  2>/dev/null || true
    [[ -n "${TSHARK_PID}" ]]     && kill "${TSHARK_PID}"     2>/dev/null || true
    # Kill listener's process group (listener + parec child)
    [[ -n "${LISTENER_PID}" ]]   && kill -- -"${LISTENER_PID}" 2>/dev/null || true
    [[ -n "${PULSE_PID}" ]]      && kill "${PULSE_PID}"      2>/dev/null || true
    [[ -n "${X11VNC_PID}" ]]     && kill "${X11VNC_PID}"     2>/dev/null || true
    [[ -n "${XVFB_PID}" ]]       && kill "${XVFB_PID}"       2>/dev/null || true
    [[ -n "${NOVNC_PID}" ]]      && kill "${NOVNC_PID}"      2>/dev/null || true

    # Belt-and-braces cleanup
    pkill -f 'pulseaudio --daemonize' 2>/dev/null || true
    pkill -f 'tools/listener.py'      2>/dev/null || true
    pkill -x xvfb    2>/dev/null || true
    pkill -x x11vnc  2>/dev/null || true
    pkill -f 'tools/novnc_server.py' 2>/dev/null || true

    stop_v4l2_feed
    exit 0
}

#######################################
# Supervisor loop - restart failed processes.
#######################################
supervisor_loop() {
    log "supervisor running (chromium=${CHROMIUM_PID} forwarder=${FORWARDER_PID} tshark=${TSHARK_PID} listener=${LISTENER_PID} xvfb=${XVFB_PID} x11vnc=${X11VNC_PID} novnc=${NOVNC_PID})"

    while true; do
        if ! kill -0 "${CHROMIUM_PID}" 2>/dev/null; then
            log "chromium died; restarting in 2s"
            sleep 2
            start_chromium
        fi
        if ! kill -0 "${TSHARK_PID}" 2>/dev/null; then
            log "tshark died; restarting"
            sleep 1
            start_tshark
        fi
        if [[ -n "${FORWARDER_PID}" ]] && ! kill -0 "${FORWARDER_PID}" 2>/dev/null; then
            log "forwarder died; restarting"
            sleep 1
            start_forwarder
        fi
        if [[ -n "${LISTENER_PID}" ]] && ! kill -0 "${LISTENER_PID}" 2>/dev/null; then
            log "listener died; restarting"
            sleep 2
            start_listener
        fi
        if [[ "${USE_X_DISPLAY}" = "1" ]]; then
            if [[ -n "${XVFB_PID}" ]] && ! kill -0 "${XVFB_PID}" 2>/dev/null; then
                log "xvfb died; restarting"
                start_xvfb || true
            fi
            if [[ -n "${X11VNC_PID}" ]] && ! kill -0 "${X11VNC_PID}" 2>/dev/null; then
                log "x11vnc died; restarting"
                start_x11vnc || true
            fi
        fi
        if [[ -n "${NOVNC_PID}" ]] && ! kill -0 "${NOVNC_PID}" 2>/dev/null; then
            log "novnc_server died; restarting"
            start_novnc || true
        fi
        sleep 5
    done
}

#######################################
# Main entry point.
#######################################
main() {
    setup_directories
    load_pair_credentials

    LISTENER_LOG_FILE="${LISTENER_LOG_FILE:-${LOG_DIR}/system_capture_container.log}"

    find_chromium
    generate_fake_audio
    generate_fake_video
    verify_pulseaudio_config
    start_pulseaudio
    setup_v4l2loopback
    build_chromium_cmd

    trap cleanup SIGTERM SIGINT

    # Start Xvfb + x11vnc BEFORE Chromium so $DISPLAY is set when
    # Chromium forks (Phase 2 of docs/vnc-physical-operations.md).
    # When USE_X_DISPLAY=0 both functions are no-ops.
    start_xvfb
    start_x11vnc
    start_chromium
    sleep 2
    start_forwarder
    sleep 1
    start_tshark
    start_listener
    start_novnc

    supervisor_loop
}

main