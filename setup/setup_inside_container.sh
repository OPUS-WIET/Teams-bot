#!/usr/bin/env bash
# setup_inside_container.sh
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

NETNS="${TEAMS_NETNS:-teams-ns}"
IFACE_INSIDE="${TEAMS_IFACE_INSIDE:-veth0-teams}"
IFACE_OUTSIDE="${TEAMS_IFACE_OUTSIDE:-veth0-host}"

cmd=${1:-status}

status() {
    echo "=== Network namespace: $NETNS ==="
    echo "  (we run in the container's main netns; no separate teams-ns)"
    if ip netns list | grep -q "^${NETNS}\$"; then
        echo "  exists: yes"
        ip netns exec "$NETNS" ip addr show "$IFACE_INSIDE" 2>/dev/null || echo "  $IFACE_INSIDE: missing"
    else
        echo "  exists: no"
    fi
    echo
    echo "=== Host-side veth: $IFACE_OUTSIDE ==="
    if ip -br addr show "$IFACE_OUTSIDE" 2>/dev/null; then :; else
        # The veth might not exist; show any interface tshark could use.
        echo "  $IFACE_OUTSIDE missing — tshark falls back to loopback"
    fi
    echo
    echo "=== Chromium (CDP) ==="
    # Chromium listens on 0.0.0.0 inside the container, so probe the
    # loopback. Tools on the host reach it via the published port.
    for host in 127.0.0.1 0.0.0.0; do
        if curl -s --max-time 2 "http://${host}:${CDP_PORT:-9222}/json/version" \
            | grep -q Browser; then
            curl -s "http://${host}:${CDP_PORT:-9222}/json/version"
            echo
            break
        fi
    done
    if ! pgrep -af chromium >/dev/null 2>&1; then
        echo "  chromium not running"
    fi
    echo
    echo "=== tshark ==="
    pgrep -af tshark || echo "  no tshark process"
    echo
    echo "=== Display server (Phase 1 of vnc-physical-operations.md) ==="
    echo "USE_X_DISPLAY=${USE_X_DISPLAY:-1}  VNC_DISPLAY=${VNC_DISPLAY:-:99}  VNC_PORT=${VNC_PORT:-5900}"
    pgrep -af Xvfb      || echo "  Xvfb not running"
    pgrep -af x11vnc    || echo "  x11vnc not running"
    if [ -n "${VNC_DISPLAY:-:99}" ] && [ -x /usr/bin/xdpyinfo ]; then
        DISPLAY="${VNC_DISPLAY:-:99}" xdpyinfo 2>/dev/null | head -2 || true
    fi
    echo
    echo "=== Captures dir ==="
    ls -lh "${TEAMS_CAPTURES_DIR:-/captures}" 2>/dev/null | head -20 || echo "  empty"
}

teardown() {
    echo "Stopping chromium and tshark..."
    pkill -f tshark 2>/dev/null || true
    pkill -f chrome 2>/dev/null || true
    pkill -f chromium 2>/dev/null || true
    sleep 1
    if ip netns list | grep -q "^${NETNS}\$"; then
        echo "Removing netns $NETNS"
        ip netns del "$NETNS" 2>/dev/null || true
    fi
    echo "Done. Restart the container to recreate the environment."
}

recreate() {
    teardown
    # The container's PID 1 is the supervisor; killing it forces a restart
    # by the orchestrator. We don't kill it from here — we just exit so
    # the supervisor notices and tears itself down.
    kill -TERM 1 2>/dev/null || true
}

ping_inside() {
    if ! ip netns list | grep -q "^${NETNS}\$"; then
        echo "netns $NETNS does not exist" >&2
        exit 1
    fi
    ip netns exec "$NETNS" ping -c 3 1.1.1.1
}

case "$cmd" in
    status)    status ;;
    teardown)  teardown ;;
    recreate)  recreate ;;
    ping)      ping_inside ;;
    *)
        echo "Usage: $0 {status|teardown|recreate|ping}" >&2
        exit 1
        ;;
esac
