---
name: av-virtual-devices
description: "Speaks text (TTS) or plays a WAV file into the running Teams call via the container's PulseAudio virtual microphone. The browser uses a PulseAudio null-sink as its real microphone source; injecting audio writes to that sink so the other party hears it without restarting Chromium. Load this skill when the user asks to speak in a call, send a voice message, announce something, or play audio into the mic."
---

# AV Virtual Devices (PulseAudio virtual mic)

## Architecture

```
┌──────────────────────────────────────────────────┐
│  Container: pulseaudio daemon (dummy mode)       │
│  ┌────────────────────────────────────────────┐  │
│  │ null-sink "virtual_mic" (default sink)     │  │
│  │   ▲ monitor source "virtual_mic.monitor"   │  │
│  │   │     (default source = browser's mic)   │  │
│  │   └────────────────────────────────────────┘  │
│  └────────────────────────────────────────────┘  │
└─────────────┬────────────────────────────────────┘
              ▼
        Chromium (no --use-fake-device-for-media-stream)
        getUserMedia() picks up virtual_mic.monitor
        WebRTC → remote party
```

The container starts PulseAudio on boot (in `entrypoint.sh`); the
null-sink `virtual_mic` and its monitor are created there. The
browser uses real audio devices, so any audio written to
`virtual_mic` is what the other party hears.

## Verify the setup

    tool stream --silent-call

Returns a JSON dump of `pactl list short sinks` / `sources` and
the default source/sink. Use this if the other party reports
"no audio" — first sanity check.

Expected output:

    {
      "status": "ok",
      "virtual_mic_sink": true,
      "virtual_mic_monitor": true,
      "default_sink": "virtual_mic",
      "default_source": "virtual_mic.monitor",
      ...
    }

## Speak text into the call (TTS, one-shot)

    tool stream --speak "Hi, it's user 1 from here. Container test 123."

Behind the scenes:
1. `edge-tts` synthesises the text to an MP3 (in-memory then written to a temp file)
2. `ffmpeg` converts the MP3 → 16 kHz mono PCM WAV
3. `docker compose exec agent paplay --device=virtual_mic /data/<file>.wav`
   plays the WAV into the null-sink
4. The temp MP3 + WAV are deleted after playback
5. The browser's WebRTC stream picks it up; remote party hears the message once
6. **No Chromium restart, no call drop**

Useful flags:
- `--voice en-US-JennyNeural` (default; other voices: `en-US-GuyNeural`, `en-GB-RyanNeural`, etc.)
- `--keep-file` (debugging: don't delete the temp WAV)

## Play an existing WAV file

    tool stream --inject-audio /path/to/file.wav

The file must be readable inside the container, so it must live
under `TEAMS_DATA_DIR` (default: `./data/`). Absolute paths
outside that directory are NOT visible to the container (only
`/data/` is bind-mounted). The audio plays once into the virtual
mic, then `paplay` exits.

## How "one-shot" works (why it doesn't loop)

`paplay` is a regular PulseAudio client. It opens the WAV,
streams its samples to the sink, and exits when EOF is reached.
After `paplay` exits, no client is writing to the sink, so the
monitor source produces silence. The browser's getUserMedia
sees silence and transmits silence. The remote party hears
nothing until the next `--speak` / `--inject-audio` call.

This is fundamentally different from the previous
`--use-file-for-fake-audio-capture` mechanism, which **cached
the file in memory at startup and looped it forever** (see
`media/audio/simple_sources.cc` in Chromium source — the file is
read into a `base::HeapArray<uint8_t>` and never re-read).

## Multiple TTS in a row (no restart between)

    tool stream --speak "First message"
    sleep 1
    tool stream --speak "Second message"

Each invocation is independent. The first call's `paplay` exits,
silence returns, then the second call's `paplay` plays. No
glitches, no overlap, no Chromium restart.

## What you CANNOT do (limitations of paplay)

- **Stop mid-playback**: `paplay` plays the file to the end. To
  interrupt, you'd need to send SIGTERM to the paplay process
  inside the container (`docker exec agent pkill paplay`).
- **Real-time mixing**: simple layered audio (e.g., background
  music + TTS at the same time) requires using `parec` /
  `pacat` or a Python `pulsectl` script — not implemented here.
- **Voice-only audio from the host microphone**: there's no
  host mic. TTS / file injection is the only audio source.

## How the setup was built (one-time, in `entrypoint.sh`)

    pulseaudio --daemonize --system=false --exit-idle-time=-1 --disable-shm
    # /etc/pulse/daemon.conf.d/teams.conf: allow-root = yes, exit-idle-time = -1
    # /etc/pulse/default.pa.d/teams-virtual-mic.pa:
    #   load-module module-null-sink sink_name=virtual_mic ...
    #   set-default-source virtual_mic.monitor
    #   set-default-sink virtual_mic

Chromium is launched without `--use-fake-device-for-media-stream`
and without `--use-file-for-fake-audio-capture=...`, so it uses
real devices. The monitor of `virtual_mic` is the default source
in PulseAudio, so Chromium picks it up automatically.

## Audit

`tool stream --speak` and `--inject-audio` don't currently write
to `logs/audit.jsonl` themselves (the host-side wrapper just
shells out to `docker compose exec`). For audit purposes, the
TTS text and duration are in the JSON returned on stdout; the
host can pipe that into `tool audit` if needed.
