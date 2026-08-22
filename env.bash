#!/bin/bash
#
# env.bash — Teams-bot environment
# Source this from any shell: `source env.bash`
# Then use: `tool <command> [args...]`
#
# NOTE: This file is sourced, not executed. Do NOT add 'set -euo pipefail'
# as it would affect the calling shell's error handling.

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Exported Configuration ---

# Project root
export TEAMS_BOT_ROOT="${TEAMS_BOT_ROOT:-${SCRIPT_DIR}}"

# Network namespace (created by entrypoint inside the container).
# On the host, this is unset / informational.
export TEAMS_NETNS="${TEAMS_NETNS:-teams-ns}"

# Veth interface name (host side) for tshark capture.
export TEAMS_IFACE="${TEAMS_IFACE:-veth0-host}"

# ---------------------------------------------------------------------------
# K8s / docker-compose mode detection.
#
# The tool layer (network_capture.py, etc.) needs to know whether it
# is running inside a pod (where the agent container is reachable
# via localhost and we drive it via `kubectl exec`) or on the host
# (where docker-compose is in use, and we drive it via `docker exec`).
#
# Detection: kubelet injects KUBERNETES_SERVICE_HOST into every pod.
# ---------------------------------------------------------------------------
if [[ -n "${KUBERNETES_SERVICE_HOST:-}" ]]; then
    # Inside a pod
    export TEAMS_DOCKER_MODE="${TEAMS_DOCKER_MODE:-k8s}"
    export TEAMS_K8S_NAMESPACE="${TEAMS_K8S_NAMESPACE:-${POD_NAMESPACE:-teams-agent}}"
    # HOSTNAME inside a pod is the pod name (StatefulSet pods: teams-agent-N).
    export TEAMS_K8S_POD="${TEAMS_K8S_POD:-${HOSTNAME:-teams-agent-0}}"
else
    # On the host (docker-compose or controlling kubectl on host)
    export TEAMS_DOCKER_MODE="${TEAMS_DOCKER_MODE:-compose}"
fi

# CDP endpoint of the running browser.
# Auto-detected based on TEAMS_DOCKER_MODE:
#   * inside a pod  → http://localhost:9222 (intra-pod)
#   * on the host   → probe docker-compose published port, then per-pair
#                      NodePorts (30200..30299), then legacy IPs.
# Override with: export CDP_URL=http://your-browser-ip:9222
#######################################
# Auto-detect the CDP URL based on runtime mode.
# Outputs:
#   CDP URL to stdout
# Returns:
#   0 on success, 1 if no Chrome detected
#######################################
_detect_cdp_url() {
    if [[ "${TEAMS_DOCKER_MODE}" = "k8s" ]]; then
        # Inside a pod, only localhost works (the CDP forwarder
        # binds 0.0.0.0:9222 in the agent container; both containers
        # share the netns).
        if curl -s --max-time 2 "http://localhost:9222/json/version" \
            | grep -q "Chrome"; then
            echo "http://localhost:9222"
            return 0
        fi
        return 1
    fi

    # On the host: try the docker-compose published port first, then
    # per-pair NodePorts (Phase P3), then legacy fixed IPs.
    local endpoints=(
        "http://localhost:9222"       # docker-compose published port
    )
    local n
    for n in $(seq 30200 30299); do
        endpoints+=("http://localhost:${n}")  # per-pair NodePorts
    done
    endpoints+=(
        "http://172.27.0.2:9222"      # legacy docker-compose IP
        "http://10.200.200.2:9222"    # legacy container IP
    )

    local url
    for url in "${endpoints[@]}"; do
        if curl -s --max-time 1 "${url}/json/version" | grep -q "Chrome"; then
            echo "${url}"
            return 0
        fi
    done
    return 1
}

# Set CDP_URL: auto-detect if not explicitly provided
if [[ -z "${CDP_URL:-}" ]]; then
    CDP_URL="$(_detect_cdp_url)" || CDP_URL="http://localhost:9222"
fi
export CDP_URL

# Standard viewport — fixed by the browser launch flags.
export BROWSER_VIEWPORT_WIDTH="${BROWSER_VIEWPORT_WIDTH:-1920}"
export BROWSER_VIEWPORT_HEIGHT="${BROWSER_VIEWPORT_HEIGHT:-1080}"

# VNC / X display (Phase 1 of docs/vnc-physical-operations.md).
# USE_X_DISPLAY=1 starts Xvfb + x11vnc inside the container so a
# human can connect to the running browser. VNC_PASSWORD gates the
# x11vnc listener (empty = open; set it in .env for any non-LAN use).
export USE_X_DISPLAY="${USE_X_DISPLAY:-1}"
export USE_FAKE_MEDIA="${USE_FAKE_MEDIA:-1}"
export VNC_DISPLAY="${VNC_DISPLAY:-:99}"
export VNC_PORT="${VNC_PORT:-5900}"
export VNC_WEB_PORT="${VNC_WEB_PORT:-6080}"
export VNC_GEOMETRY="${VNC_GEOMETRY:-1920x1080x24}"
export VNC_PASSWORD="${VNC_PASSWORD:-}"

#######################################
# Print VNC connection URLs.
# Arguments:
#   Host (default: localhost)
#######################################
print_vnc_url() {
    local host="${1:-localhost}"
    if [[ "${USE_X_DISPLAY}" != "1" ]]; then
        echo "VNC disabled (USE_X_DISPLAY=${USE_X_DISPLAY})"
        return 0
    fi
    echo "VNC web viewer (noVNC):  http://${host}:${VNC_WEB_PORT}/vnc.html?autoconnect=1&resize=scale"
    echo "VNC native URI:          vnc://${host}:${VNC_PORT}"
    if [[ -z "${VNC_PASSWORD}" ]]; then
        echo "                          (VNC_PASSWORD is empty — open access)"
    else
        echo "                          (VNC_PASSWORD is set — authentication required)"
    fi
}

# Persistent directories (default to project-local; override for Docker).
export TEAMS_CAPTURES_DIR="${TEAMS_CAPTURES_DIR:-${TEAMS_BOT_ROOT}/captures}"
export TEAMS_LOGS_DIR="${TEAMS_LOGS_DIR:-${TEAMS_BOT_ROOT}/logs}"
export TEAMS_DATA_DIR="${TEAMS_DATA_DIR:-${TEAMS_BOT_ROOT}/data}"

mkdir -p "${TEAMS_CAPTURES_DIR}" "${TEAMS_LOGS_DIR}" "${TEAMS_DATA_DIR}" 2>/dev/null || true

# Activate virtualenv (Docker: /opt/venv, Local: ./venv)
if [[ -f "/opt/venv/bin/activate" ]]; then
    # shellcheck disable=SC1091
    source /opt/venv/bin/activate
elif [[ -f "${TEAMS_BOT_ROOT}/venv/bin/activate" ]]; then
    # shellcheck disable=SC1091
    source "${TEAMS_BOT_ROOT}/venv/bin/activate"
fi

# ---- tool dispatcher ---------------------------------------------------------
# Runs tools/<name>.py with the given args.
# Aliases: map=map_buttons, net=network_capture, type=type_text,
#          login=login_teams, audit=audit_logger, logger=audit_logger.
#######################################
# List available tools.
# Outputs:
#   Sorted tool names to stdout
#######################################
_tool_list() {
    local tools_dir="${TEAMS_BOT_ROOT}/tools"
    find "${tools_dir}" -maxdepth 1 -name "*.py" -type f \
        ! -name "__*" ! -name "_*" \
        | xargs -I {} basename {} .py | sort
}

#######################################
# Print tool help message.
#######################################
_tool_help() {
    cat <<'EOF'
Teams-bot CLI (browser driven via CDP; standard viewport: 1920x1080)

Usage: tool <command> [options]
       source env.bash

Commands:
  browser              Connect to running Chromium; navigate, list pages, get status
  capture              Take a screenshot of the active page (PNG, 1920x1080)
  click                Dispatch a mouse click at x,y
  type (type_text)     Type text or send a key
  scroll               Scroll the page
  map (map_buttons)    Find UI elements by label/selector via DOM
  net (network_capture)Start/stop tshark capture on the veth
  contacts             Manage approved contacts (allowlist)
  login (login_teams)  Drive the Teams login flow against the running browser
  stream               Generate fake video/audio files for the browser
  video_source         Manage fake video source (Y4M) for Chromium camera
  transcribe           Watch data/transcripts/ for new transcription files
  listener             Capture remote audio, transcribe with Vosk, write to data/transcripts/
  audit (audit_logger) Structured JSONL audit log

Global env:
  CDP_URL                 Browser CDP endpoint (auto-detected; override with CDP_URL=http://IP:9222)
  TEAMS_IFACE             Host-side veth for tshark (default: veth0-host)
  TEAMS_CAPTURES_DIR      Where screenshots land (default: ./captures)
  TEAMS_LOGS_DIR          Audit log dir (default: ./logs)
  TEAMS_DATA_DIR          Persistent browser profile (default: ./data)
  BROWSER_VIEWPORT_WIDTH  1920
  BROWSER_VIEWPORT_HEIGHT 1080
  USE_X_DISPLAY           1 to start Xvfb + x11vnc inside the container (set 0 to disable)
  USE_FAKE_MEDIA          1 to keep --use-fake-device-for-media-stream (default behaviour)
  VNC_DISPLAY             Xvfb display number (default :99)
  VNC_PORT                x11vnc TCP port (default 5900)
  VNC_WEB_PORT            noVNC web port (default 6080, optional sidecar)
  VNC_GEOMETRY            Xvfb screen size (default 1920x1080x24)
  VNC_PASSWORD            x11vnc password (empty = open; set in .env)

Run 'tool <command> --help' for per-command help.
EOF
}

#######################################
# Main tool dispatcher.
# Arguments:
#   Command and arguments
# Returns:
#   Tool exit code
#######################################
tool() {
    local tools_dir="${TEAMS_BOT_ROOT}/tools"

    if [[ $# -eq 0 ]]; then
        _tool_help
        return 1
    fi

    local cmd="$1"
    shift

    case "${cmd}" in
        -h|--help|help)
            _tool_help
            return 0
            ;;
        -l|--list)
            _tool_list
            return 0
            ;;
        map)        cmd="map_buttons" ;;
        net)        cmd="network_capture" ;;
        type)       cmd="type_text" ;;
        login)      cmd="login_teams" ;;
        audit|logger) cmd="audit_logger" ;;
        transcribe) cmd="transcribe" ;;
        listener)   cmd="listener" ;;
    esac

    local tool_path="${tools_dir}/${cmd}.py"
    if [[ ! -f "${tool_path}" ]]; then
        echo "Error: unknown tool '${cmd}'. Run 'tool --list'." >&2
        return 1
    fi

    python "${tool_path}" "$@"
}

# Bash completion (best-effort, only if loaded interactively).
if [[ -n "${BASH_VERSION:-}" ]] && [[ ":${SHELLOPTS:-}:" != *":nounset:"* ]]; then
    _tool_complete() {
        local cur
        COMPREPLY=()
        cur="${COMP_WORDS[COMP_CWORD]}"
        if [[ ${COMP_CWORD} -eq 1 ]]; then
            COMPREPLY=($(compgen -W "browser capture click type scroll map net contacts login stream transcribe listener audit help" -- "${cur}"))
        fi
    }
    complete -F _tool_complete tool 2>/dev/null || true
fi

export -f tool 2>/dev/null || true