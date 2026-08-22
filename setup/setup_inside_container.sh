#!/bin/bash
#
# setup/setup_inside_container.sh
#
# Re-run any time you want to (re)create the in-container netns and
# verify the veth pair + tshark + chromium are healthy. Useful from
# the host as: `docker compose exec agent /app/setup/setup_inside_container.sh status`.
#
# Commands:
#   status      Print namespace / interface / chromium / tshark state
#   teardown    Remove the netns and stop chromium + tshark
#   recreate    Teardown + create (full reset)
#   ping        Send one ICMP echo from inside the netns to 1.1.1.1

set -euo pipefail

# --- Constants ---
readonly NETNS="${TEAMS_NETNS:-teams-ns}"
readonly IFACE_INSIDE="${TEAMS_IFACE_INSIDE:-veth0-teams}"
readonly IFACE_OUTSIDE="${TEAMS_IFACE_OUTSIDE:-veth0-host}"
readonly CDP_PORT="${CDP_PORT:-9222}"
readonly VNC_DISPLAY="${VNC_DISPLAY:-:99}"
readonly VNC_PORT="${VNC_PORT:-5900}"
readonly TEAMS_CAPTURES_DIR="${TEAMS_CAPTURES_DIR:-/captures}"
readonly USE_X_DISPLAY="${USE_X_DISPLAY:-1}"

# --- Globals ---
cmd="${1:-status}"

#######################################
# Print network namespace status.
#######################################
print_netns_status() {
    echo "=== Network namespace: ${NETNS} ==="
    echo "  (we run in the container's main netns; no separate teams-ns)"
    if ip netns list | grep -qx "${NETNS}"; then
        echo "  exists: yes"
        ip netns exec "${NETNS}" ip addr show "${IFACE_INSIDE}" 2>/dev/null \
            || echo "  ${IFACE_INSIDE}: missing"
    else
        echo "  exists: no"
    fi
}

#######################################
# Print host-side veth status.
#######################################
print_veth_status() {
    echo
    echo "=== Host-side veth: ${IFACE_OUTSIDE} ==="
    if ! ip -br addr show "${IFACE_OUTSIDE}" 2>/dev/null; then
        echo "  ${IFACE_OUTSIDE} missing — tshark falls back to loopback"
    fi
}

#######################################
# Print Chromium CDP status.
#######################################
print_chromium_status() {
    echo
    echo "=== Chromium (CDP) ==="
    local host
    for host in 127.0.0.1 0.0.0.0; do
        if curl -s --max-time 2 "http://${host}:${CDP_PORT}/json/version" \
            | grep -q Browser; then
            curl -s "http://${host}:${CDP_PORT}/json/version"
            echo
            break
        fi
    done
    if ! pgrep -af chromium >/dev/null 2>&1; then
        echo "  chromium not running"
    fi
}

#######################################
# Print tshark status.
#######################################
print_tshark_status() {
    echo
    echo "=== tshark ==="
    pgrep -af tshark || echo "  no tshark process"
}

#######################################
# Print display server status.
#######################################
print_display_status() {
    echo
    echo "=== Display server (Phase 1 of vnc-physical-operations.md) ==="
    echo "USE_X_DISPLAY=${USE_X_DISPLAY}  VNC_DISPLAY=${VNC_DISPLAY}  VNC_PORT=${VNC_PORT}"
    pgrep -af Xvfb   || echo "  Xvfb not running"
    pgrep -af x11vnc || echo "  x11vnc not running"
    if [[ -n "${VNC_DISPLAY}" ]] && [[ -x /usr/bin/xdpyinfo ]]; then
        DISPLAY="${VNC_DISPLAY}" xdpyinfo 2>/dev/null | head -2 || true
    fi
}

#######################################
# Print captures directory status.
#######################################
print_captures_status() {
    echo
    echo "=== Captures dir ==="
    ls -lh "${TEAMS_CAPTURES_DIR}" 2>/dev/null | head -20 || echo "  empty"
}

#######################################
# Show all status information.
#######################################
status() {
    print_netns_status
    print_veth_status
    print_chromium_status
    print_tshark_status
    print_display_status
    print_captures_status
}

#######################################
# Teardown the environment.
#######################################
teardown() {
    echo "Stopping chromium and tshark..."
    pkill -f tshark 2>/dev/null || true
    pkill -f chrome 2>/dev/null || true
    pkill -f chromium 2>/dev/null || true
    sleep 1
    if ip netns list | grep -qx "${NETNS}"; then
        echo "Removing netns ${NETNS}"
        ip netns del "${NETNS}" 2>/dev/null || true
    fi
    echo "Done. Restart the container to recreate the environment."
}

#######################################
# Recreate the environment (teardown + signal supervisor).
#######################################
recreate() {
    teardown
    # The container's PID 1 is the supervisor; killing it forces a restart
    # by the orchestrator. We don't kill it from here — we just exit so
    # the supervisor notices and tears itself down.
    kill -TERM 1 2>/dev/null || true
}

#######################################
# Ping from inside the network namespace.
#######################################
ping_inside() {
    if ! ip netns list | grep -qx "${NETNS}"; then
        echo "netns ${NETNS} does not exist" >&2
        return 1
    fi
    ip netns exec "${NETNS}" ping -c 3 1.1.1.1
}

#######################################
# Print usage information.
#######################################
usage() {
    echo "Usage: $0 {status|teardown|recreate|ping}" >&2
}

#######################################
# Main entry point.
#######################################
main() {
    case "${cmd}" in
        status)    status ;;
        teardown)  teardown ;;
        recreate)  recreate ;;
        ping)      ping_inside ;;
        *)
            usage
            return 1
            ;;
    esac
}

main