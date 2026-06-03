#!/bin/bash
# Teardown script for virtual A/V devices

VIRTUAL_CAM="${VIRTUAL_CAM_DEVICE:-/dev/video10}"

echo "Tearing down virtual A/V devices..."

# Stop any running ffmpeg streams
pkill -f "ffmpeg.*$VIRTUAL_CAM" 2>/dev/null || true
pkill -f "ffmpeg.*v4l2" 2>/dev/null || true

# Unload v4l2loopback module (optional, may fail if in use)
if lsmod | grep -q v4l2loopback; then
    modprobe -r v4l2loopback 2>/dev/null || echo "Note: v4l2loopback still in use"
fi

# Remove PulseAudio/ PipeWire null sink
if command -v pactl &> /dev/null; then
    pactl unload-module module-null-sink 2>/dev/null || true
fi

echo "Virtual A/V devices stopped."