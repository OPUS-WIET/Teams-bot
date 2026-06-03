#!/bin/bash
# Teardown script for Teams AI Agent network namespace

NETNS="${TEAMS_NETNS:-teams-ns}"

echo "Tearing down network namespace: $NETNS"

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    echo "Please run as root: sudo $0"
    exit 1
fi

# Check if namespace exists
if ! ip netns list | grep -q "^$NETNS"; then
    echo "Namespace $NETNS does not exist."
    exit 0
fi

# Kill any processes in the namespace
ip netns pids "$NETNS" | xargs -r kill 2>/dev/null || true

# Remove namespace (this also removes the veth inside)
ip netns del "$NETNS" 2>/dev/null || true

# Clean up any leftover interfaces
ip link del "veth0-host" 2>/dev/null || true

# Remove NAT rules (be careful with this)
# iptables -t nat -D POSTROUTING -s 10.0.1.0/24 -o eth0 -j MASQUERADE 2>/dev/null || true

echo "Network namespace $NETNS removed."