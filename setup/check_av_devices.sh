#!/bin/bash
# Check status of virtual A/V devices

VIRTUAL_CAM="${VIRTUAL_CAM_DEVICE:-/dev/video10}"
MIC_NAME="${VIRTUAL_MIC_NAME:-teams_virtual_mic}"

echo "=== Virtual A/V Device Status ==="
echo ""

# Check virtual camera
echo "Virtual Camera ($VIRTUAL_CAM):"
if [ -e "$VIRTUAL_CAM" ]; then
    echo "  Status: Available"
    if command -v v4l2-ctl &> /dev/null; then
        v4l2-ctl -d "$VIRTUAL_CAM" --all 2>/dev/null | grep -E "Card type|Driver" | head -2 || true
    fi
    
    # Check if being used
    if pgrep -f "ffmpeg.*$VIRTUAL_CAM" > /dev/null; then
        echo "  Streaming: YES (pid: $(pgrep -f "ffmpeg.*$VIRTUAL_CAM"))"
    else
        echo "  Streaming: NO"
    fi
else
    echo "  Status: Not available"
fi

echo ""

# Check virtual microphone
echo "Virtual Microphone ($MIC_NAME):"
if command -v pactl &> /dev/null; then
    if pactl list sinks 2>/dev/null | grep -q "$MIC_NAME"; then
        echo "  Status: Available"
        
        # Check if audio being streamed
        if pgrep -f "ffmpeg.*$MIC_NAME" > /dev/null || pgrep -f "ffmpeg.*pulse.*$MIC_NAME" > /dev/null; then
            echo "  Streaming: YES"
        else
            echo "  Streaming: NO"
        fi
    else
        echo "  Status: Not configured"
    fi
else
    echo "  Status: pactl not found"
fi

echo ""

# Check network namespace
NETNS="${TEAMS_NETNS:-teams-ns}"
echo "Network Namespace ($NETNS):"
if ip netns list 2>/dev/null | grep -q "^$NETNS"; then
    echo "  Status: Active"
    IFACE="${TEAMS_IFACE:-veth0-teams}"
    echo "  Interface: $IFACE"
else
    echo "  Status: Not active"
fi

echo ""

# Check Teams browser
echo "Teams Browser:"
if pgrep -af "teams.microsoft.com" > /dev/null; then
    echo "  Status: Running"
    echo "  PID: $(pgrep -f "teams.microsoft.com")"
else
    echo "  Status: Not running"
fi

echo ""

# Check tshark capture
echo "Network Capture:"
if [ -f "captures/"*.pid ] 2>/dev/null; then
    for pidfile in captures/*.pid; do
        session=$(basename "$pidfile" .pid)
        pid=$(cat "$pidfile" 2>/dev/null)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            echo "  Session: $session (pid: $pid) - Running"
        else
            echo "  Session: $session - Stopped"
        fi
    done
else
    echo "  No active captures"
fi