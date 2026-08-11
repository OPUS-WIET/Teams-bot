#!/usr/bin/env bash
# env.bash — Teams-bot environment
# Source this from any shell: `source env.bash`
# Then use: `tool <command> [args...]`

# Project root
export TEAMS_BOT_ROOT="${TEAMS_BOT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

# Network namespace (created by entrypoint inside the container).
# On the host, this is unset / informational.
export TEAMS_NETNS="${TEAMS_NETNS:-teams-ns}"

# Veth interface name (host side) for tshark capture.
export TEAMS_IFACE="${TEAMS_IFACE:-veth0-host}"

# CDP endpoint of the running browser.
# Auto-detected: probes 172.27.0.2:9222 (container), localhost:9222 (host), 10.200.200.2:9222 (legacy)
# Override with: export CDP_URL=http://your-browser-ip:9222
_detect_cdp_url() {
    local endpoints=(
        "http://172.27.0.2:9222"    # teams-browser container (agent container default)
        "http://localhost:9222"    # host machine (docker compose publish)
        "http://10.200.200.2:9222" # legacy container IP
    )
    for url in "${endpoints[@]}"; do
        if curl -s --max-time 2 "$url/json/version" | grep -q "Chrome"; then
            echo "$url"
            return 0
        fi
    done
    return 1
}

# Set CDP_URL: auto-detect if not explicitly provided
if [ -z "${CDP_URL:-}" ]; then
    #CDP_URL="$(_detect_cdp_url)" || CDP_URL="http://172.27.0.2:9222"
    CDP_URL="http://172.27.0.2:9222"
fi
export CDP_URL

# Standard viewport — fixed by the browser launch flags.
export BROWSER_VIEWPORT_WIDTH="${BROWSER_VIEWPORT_WIDTH:-1920}"
export BROWSER_VIEWPORT_HEIGHT="${BROWSER_VIEWPORT_HEIGHT:-1080}"

# Persistent directories (default to project-local; override for Docker).
export TEAMS_CAPTURES_DIR="${TEAMS_CAPTURES_DIR:-$TEAMS_BOT_ROOT/captures}"
export TEAMS_LOGS_DIR="${TEAMS_LOGS_DIR:-$TEAMS_BOT_ROOT/logs}"
export TEAMS_DATA_DIR="${TEAMS_DATA_DIR:-$TEAMS_BOT_ROOT/data}"

mkdir -p "$TEAMS_CAPTURES_DIR" "$TEAMS_LOGS_DIR" "$TEAMS_DATA_DIR" 2>/dev/null || true

# Activate virtualenv (Docker: /opt/venv, Local: ./venv)
if [ -f "/opt/venv/bin/activate" ]; then
    # shellcheck disable=SC1091
    source /opt/venv/bin/activate
elif [ -f "$TEAMS_BOT_ROOT/venv/bin/activate" ]; then
    # shellcheck disable=SC1091
    source "$TEAMS_BOT_ROOT/venv/bin/activate"
fi

# ---- tool dispatcher ---------------------------------------------------------
# Runs tools/<name>.py with the given args.
# Aliases: map=map_buttons, net=network_capture, type=type_text,
#          login=login_teams, audit=audit_logger, logger=audit_logger.
tool() {
    local tools_dir="${TEAMS_BOT_ROOT}/tools"

    if [ $# -eq 0 ]; then
        _tool_help
        return 1
    fi

    local cmd="$1"
    shift

    case "$cmd" in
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
    if [ ! -f "$tool_path" ]; then
        echo "Error: unknown tool '$cmd'. Run 'tool --list'." >&2
        return 1
    fi

    python "$tool_path" "$@"
}

_tool_list() {
    local tools_dir="${TEAMS_BOT_ROOT}/tools"
    find "$tools_dir" -maxdepth 1 -name "*.py" -type f ! -name "__*" ! -name "_*" \
        | xargs -I {} basename {} .py | sort
}

_tool_help() {
    cat << EOF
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

Run 'tool <command> --help' for per-command help.
EOF
}

# Bash completion (best-effort, only if loaded interactively).
if [[ -n "$BASH_VERSION" ]] && [[ ":$SHELLOPTS:" != *":nounset:"* ]]; then
    _tool_complete() {
        local cur prev
        COMPREPLY=()
        cur="${COMP_WORDS[COMP_CWORD]}"
        if [ $COMP_CWORD -eq 1 ]; then
            COMPREPLY=( $(compgen -W "browser capture click type scroll map net contacts login stream transcribe listener audit help" -- "$cur") )
        fi
    }
    complete -F _tool_complete tool 2>/dev/null || true
fi

export -f tool 2>/dev/null || true
