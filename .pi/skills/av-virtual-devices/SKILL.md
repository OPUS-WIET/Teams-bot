---
name: av-virtual-devices
description: "Sets up and manages the virtual camera (/dev/video10 via v4l2loopback) and a virtual microphone (PulseAudio or PipeWire pipe-source). Stream any video/audio file or TTS into a Teams call. Run setup once per boot."
---

# AV Virtual Devices

## Setup (one-time after boot)

Run as root:

    sudo bash setup/setup_virtual_devices.sh

This creates:
- `/dev/video10` - virtual camera (v4l2loopback)
- `teams_virtual_mic` - virtual microphone source

## Check device status

    bash setup/check_av_devices.sh

## Stream video to virtual camera

From a video file:

    tool stream --video input.mp4 --device /dev/video10

From a static image (looped):

    tool stream --image background.png --device /dev/video10 --loop

Stop streaming:

    tool stream --stop --device /dev/video10

## Inject audio into virtual microphone

From an audio file:

    tool stream --audio message.wav --mic teams_virtual_mic

From TTS (text-to-speech):

    tool stream --tts "Good morning, I have a question" --mic teams_virtual_mic

## Setup virtual microphone

    tool stream --setup-mic

Detects audio system (PulseAudio or PipeWire) automatically.

## Select devices in Teams

Navigate to Teams Settings → Devices and select:
- Camera:     (v4l2loopback device)
- Microphone: teams_virtual_mic

## Audio system detection

The tool detects automatically:
- PulseAudio: uses module-null-sink
- PipeWire: uses pw-cli to create null-sink

Both expose identical interface.

## Distribution packages

- Debian/Ubuntu: apt install v4l2loopback-dkms pulseaudio-utils
- Fedora/RHEL:   dnf install v4l2loopback pulseaudio-utils
- Arch Linux:    pacman -S v4l2loopback-dkms pulseaudio-utils
- openSUSE:      zypper install v4l2loopback-kmp pulseaudio-utils

Requires: ffmpeg and sox.

## Audit Log

    tool audit --tool stream --params '{"action": "start_video", "source": "input.mp4"}'
