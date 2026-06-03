#!/bin/bash
# Setup script for virtual camera (v4l2loopback) and virtual microphone

set -e

VIRTUAL_CAM="${VIRTUAL_CAM_DEVICE:-/dev/video10}"
MIC_NAME="${VIRTUAL_MIC_NAME:-teams_virtual_mic}"

echo "Setting up virtual A/V devices..."

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    echo "Please run as root: sudo $0"
    exit 1
fi

# Load v4l2loopback kernel module
if lsmod | grep -q v4l2loopback; then
    echo "v4l2loopback already loaded"
else
    modprobe v4l2loopback exclusive_caps=1 video_nr=10 card_label="TeamsVirtualCam" 2>/dev/null || \
    modprobe v4l2loopback video_nr=10 card_label="TeamsVirtualCam"
    echo "v4l2loopback module loaded"
fi

# Verify virtual camera exists
if [ -e "$VIRTUAL_CAM" ]; then
    echo "Virtual camera available at $VIRTUAL_CAM"
else
    echo "Warning: Virtual camera not found at $VIRTUAL_CAM"
fi

# Detect audio system
if command -v pactl &> /dev/null; then
    SERVER_INFO=$(pactl info 2>/dev/null || echo "")
    
    if echo "$SERVER_INFO" | grep -q "PipeWire"; then
        AUDIO_SYSTEM="pipewire"
        echo "Detected: PipeWire"
        
        # Create null sink for PipeWire
        if ! pactl list sinks | grep -q "TeamsVirtualMic"; then
            pactl load-module module-null-sink sink_name=teams_virtual_mic sink_properties=device.description=TeamsVirtualMic 2>/dev/null || \
            pw-cli create node Adapter '{factory.name=passthrough,node.name=TeamsVirtualMic}' 2>/dev/null || true
            echo "Created PipeWire null sink"
        else
            echo "PipeWire null sink already exists"
        fi
    else
        AUDIO_SYSTEM="pulse"
        echo "Detected: PulseAudio"
        
        # Create null sink for PulseAudio
        if ! pactl list sinks | grep -q "TeamsVirtualMic"; then
            pactl load-module module-null-sink sink_name=teams_virtual_mic sink_properties=device.description=TeamsVirtualMic 2>/dev/null || true
            echo "Created PulseAudio null sink"
        else
            echo "PulseAudio null sink already exists"
        fi
    fi
else
    echo "Warning: pactl not found, skipping virtual microphone setup"
fi

echo ""
echo "Virtual A/V devices ready:"
echo "  Camera: $VIRTUAL_CAM (label: TeamsVirtualCam)"
echo "  Microphone: $MIC_NAME"
echo ""
echo "To use: Select 'TeamsVirtualCam' as camera in Teams settings"
echo "To stream: python tools/stream.py --video video.mp4 --device $VIRTUAL_CAM --loop"