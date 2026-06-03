#!/bin/bash
# Setup script for Teams AI Agent network namespace

set -e

NETNS="${TEAMS_NETNS:-teams-ns}"
IFACE_INSIDE="${TEAMS_IFACE:-veth0-teams}"
IFACE_OUTSIDE="veth0-host"

echo "Setting up network namespace: $NETNS"

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    echo "Please run as root: sudo $0"
    exit 1
fi

# Check if namespace already exists
if ip netns list | grep -q "^$NETNS"; then
    echo "Namespace $NETNS already exists."
    exit 0
fi

# Create network namespace
ip netns add "$NETNS"

# Create veth pair
ip link add "$IFACE_INSIDE" type veth peer name "$IFACE_OUTSIDE"

# Move one end into the namespace
ip link set "$IFACE_INSIDE" netns "$NETNS"

# Configure the outside interface
ip addr add 10.0.1.1/24 dev "$IFACE_OUTSIDE" 2>/dev/null || true
ip link set "$IFACE_OUTSIDE" up

# Configure inside interface
ip netns exec "$NETNS" ip addr add 10.0.1.2/24 dev "$IFACE_INSIDE"
ip netns exec "$NETNS" ip link set "$IFACE_INSIDE" up
ip netns exec "$NETNS" ip link set lo up

# Setup NAT for internet access
iptables -t nat -C POSTROUTING -s 10.0.1.0/24 -o eth0 -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -s 10.0.1.0/24 -o eth0 -j MASQUERADE

# Allow forwarding
iptables -C FORWARD -i "$IFACE_OUTSIDE" -o "$IFACE_OUTSIDE" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i "$IFACE_OUTSIDE" -o "$IFACE_OUTSIDE" -m state --state RELATED,ESTABLISHED -j ACCEPT

iptables -C FORWARD -i "$IFACE_OUTSIDE" -o "$IFACE_OUTSIDE" -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i "$IFACE_OUTSIDE" -o "$IFACE_OUTSIDE" -j ACCEPT

echo "Network namespace $NETNS created successfully."
echo "  Inside IP: 10.0.1.2"
echo "  Outside IP: 10.0.1.1"
echo ""
echo "To launch Teams browser in namespace:"
echo "  ip netns exec $NETNS google-chrome --app=https://teams.microsoft.com"