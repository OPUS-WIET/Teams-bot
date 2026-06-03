---
name: av-virtual-devices
description: Sets up and manages the virtual camera (/dev/video10 via
  v4l2loopback) and a virtual microphone (PulseAudio or PipeWire pipe-source).
  Stream any video/audio file or TTS into a Teams call. Run setup once per boot.
  Works on any Linux distribution.
---

# AV Virtual Devices

## Check device status

    bash setup/check_av_devices.sh

Prints whether virtual camera and microphone are active.

## One-time setup (run once after each system boot)

    bash setup/setup_virtual_devices.sh

The script auto-detects the audio subsystem (PulseAudio vs PipeWire) and uses
the correct commands. Creates:
- /dev/video10             – virtual camera (exclusive_caps=1 required for WebRTC)
- teams_virtual_mic        – virtual microphone source

## Audio system detection

The setup script determines which audio stack is running:

    pactl info | grep "Server Name"

- If output contains "PulseAudio" → uses module-pipe-source via pactl
- If output contains "PipeWire"   → uses PipeWire null-sink + virtual source via pactl
  (PipeWire ships a PulseAudio-compatible pactl interface on all major distros)

Both paths expose an identical interface to the agent tools – no branching needed
in Python tools.

## Stream video to virtual camera

From a video file:

    python tools/stream.py --video input.mp4 --device /dev/video10

From a static image (looped):

    python tools/stream.py --image background.png --device /dev/video10 --loop

Stop streaming:

    python tools/stream.py --stop --device /dev/video10

## Inject audio into virtual microphone

From an audio file:

    python tools/stream.py --audio message.wav --mic teams_virtual_mic

From TTS (text-to-speech):

    python tools/stream.py --tts "Good morning, I have a question" --mic teams_virtual_mic

Requires edge-tts in the Python environment.

## Select devices in Teams

Navigate to Teams Settings → Devices and select:
- Camera:     TeamsVirtualCam (v4l2loopback)
- Microphone: teams_virtual_mic

This selection can be automated through the agent loop.

## Distribution notes

- Debian/Ubuntu: apt install v4l2loopback-dkms pulseaudio-utils
- Fedora/RHEL:   dnf install v4l2loopback pulseaudio-utils
- Arch Linux:    pacman -S v4l2loopback-dkms pulseaudio-utils (or pipewire-pulse)
- openSUSE:      zypper install v4l2loopback-kmp pulseaudio-utils

On all distributions, ffmpeg and sox must also be available.

## Audit Log

    python tools/audit_logger.py --tool av-virtual-devices --params '{"action": "start_video", "source": "input.mp4"}'
