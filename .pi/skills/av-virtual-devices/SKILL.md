---
name: av-virtual-devices
description: "Speaks text (TTS) or plays a WAV file into the running Teams call via Web Audio API + RTCPeerConnection track replacement. The browser uses a fake audio device (always present, silent by default); a controller overrides RTCPeerConnection to capture all instances and replaces the audio sender's track on demand so the other party hears the injected audio without restarting Chromium. Load this skill when the user asks to speak in a call, send a voice message, announce something, or play audio into the mic."
---

# Audio injection into a Teams call

## TL;DR

⚠️ **ALWAYS run `--prepare` BEFORE starting a call** (see below)

```bash
# Step 1: Prepare audio injector (ONCE, before call)
tool stream --prepare

# Step 2: Start the call via Teams UI
tool click --locator '[data-tid="chat-call-audio-button"]'
sleep 3

# Step 3: Speak text (works during active call)
tool stream --speak "Hi, this is a message."

# Play a WAV file mid-call
tool stream --inject-audio /path/to/file.wav

# Verify the setup (PulseAudio sink exists)
tool stream --silent-call
```

### ⚠️ CRITICAL: The --prepare Workflow

**You MUST run `tool stream --prepare` BEFORE starting a Teams call.**

The `--prepare` flag installs an RTCPeerConnection tracker in the browser. This tracker captures all WebRTC connections Teams creates. Without it, `--speak` will fail with `js_error: no audio senders found`.

**Correct order:**
1. `tool stream --prepare` — installs tracker, reloads page
2. Navigate to Teams and start the call
3. `tool stream --speak "Hello!"` — now works

**Wrong order (will fail):**
1. Start the call
2. `tool stream --prepare` — too late, connections already exist
3. `tool stream --speak` — returns "no audio senders found"

The injection is one-shot: the message plays once, then the mic goes back
to silence. Multiple messages in a row work without any restart.

## Architecture (how it actually works)

The implementation is **Web Audio API + RTCPeerConnection track
replacement**, not a real virtual microphone. The reason: headless
Chromium does not enumerate PulseAudio audio inputs (getUserMedia fails
with `NotFoundError`), so any approach that depends on the browser
seeing a real audio source is dead on arrival.

What we do instead:

```
┌──────────────────────────────────────────────────────────────┐
│  Container: Chromium (headless)                              │
│  ┌──────────────────────────────────────────────────────┐    │
│  │ --use-fake-device-for-media-stream                   │    │
│  │ --use-file-for-fake-audio-capture=/data/fake-audio.wav│   │
│  │   (60 s of silence; cached in memory at startup)    │    │
│  └──────────────────────────────────────────────────────┘    │
│                          │                                   │
│                          ▼                                   │
│  getUserMedia() → "Fake Default Audio Input" track           │
│                          │                                   │
│                          ▼                                   │
│  RTCPeerConnection ──sender──▶ audio track ──▶ WebRTC ──▶   │
│  ▲                                                           │
│  │ tracked by init-script controller (window.__teamsSpeak)  │
│  │ on --speak: replace sender.track with TTS track, play,   │
│  │ restore original (silent) track.                         │
└──────────────────────────────────────────────────────────────┘
```

A small controller is installed on every page load via
`page.add_init_script()`. The controller:

1. Overrides `window.RTCPeerConnection` to capture every instance Teams
   creates.
2. Exposes `window.__teamsSpeak(wavBase64)` which:
   - Finds every audio sender across all captured peer connections
   - Decodes the WAV via `AudioContext.decodeAudioData()`
   - Calls `sender.replaceTrack(ttsTrack)` on each audio sender
   - Plays the buffer once via `AudioBufferSourceNode`
   - On `source.onended`, calls `sender.replaceTrack(originalTrack)`
     to put the silent track back
   - Stops the temporary track and closes the AudioContext

The default silent track is always present, so the mic button stays
in its normal (unmuted) state. The replace is transparent to Teams'
UI; the user just hears TTS where there was silence.

## Commands

### --prepare (REQUIRED before first call)

    tool stream --prepare

Installs the RTCPeerConnection audio-injector script and reloads the page.
Run ONCE after container start or browser restart, BEFORE starting any Teams call.

If the browser restarts (e.g., Chromium crash), re-run `--prepare`.

### Speak text (TTS, one-shot)

    tool stream --speak "Hi, it's user 1. Container test 123."

Flags:
- `--voice en-US-JennyNeural` (default; other voices: `en-US-GuyNeural`, `en-GB-RyanNeural`, etc.)
- `--keep-file` (debugging: don't delete the temp WAV)

Internally:
1. `edge-tts` → MP3
2. `ffmpeg` → 16 kHz mono PCM WAV
3. WAV → base64 → injected into the page
4. `__teamsSpeak(base64)` runs in the page, plays once, restores
5. MP3 and WAV are deleted from the host's data dir

### Play an existing WAV file

    tool stream --inject-audio /home/kacper/Teams-bot/data/my-recording.wav

Same mechanism as `--speak`, just skipping the TTS generation step.
The file must be on the host (the data dir is bind-mounted into the
container at `/data/`, so the page can also fetch from there via
CDP, but for `--inject-audio` we ship the file as a data URL
embedded in the JS call).

### Verify the setup

    tool stream --silent-call

Reports PulseAudio state and confirms the `virtual_mic` null-sink
is set up (kept for testing the PulseAudio plumbing even though
the actual injection path doesn't use it). Returns the default
sink/source plus the sink list.

### LEGACY: paplay into virtual_mic (debugging only)

    tool stream --inject-via-paplay /path/to/file.wav

Plays a WAV into the `virtual_mic` null-sink via `paplay`. This
**does not** inject audio into a Teams call — headless Chromium
does not see PulseAudio sources, so the WebRTC stream never picks
up the paplay audio. Kept around so you can verify that the
PulseAudio plumbing in `entrypoint.sh` is still working (run
`--silent-call` first, then `--inject-via-paplay` and listen to
the host if it has a connected audio device).

## What "one-shot" actually means here

Unlike the previous `--use-file-for-fake-audio-capture` mechanism
(which read the file into a `base::HeapArray<uint8_t>` at startup
and looped it forever — see `media/audio/simple_sources.cc` in
Chromium source), the Web Audio API path has the JS script manage
the track lifetime:

1. JS captures the original (silent) track reference
2. JS replaces it with a TTS-only track
3. JS waits for `source.onended` (~0.5–30 s depending on the message)
4. JS restores the original track
5. The browser's WebRTC stream is back to silence

There is no file caching and no loop. If you don't send another
`--speak`, the mic just produces silence.

## Multiple TTS in a row (no restart between)

    tool stream --speak "First message"
    sleep 1
    tool stream --speak "Second message"

Each call is independent. The first call's TTS plays, the original
silent track is restored, then the second call's TTS plays. No
glitches, no overlap, no Chromium restart, no mic state change.

## What you CANNOT do (limitations)

- **Stop mid-playback**: the JS plays the buffer to the end. There
  is no kill switch. (You could send a JS command that calls
  `source.stop()` on the in-progress `AudioBufferSourceNode`, but
  it's not exposed via the tool.)
- **Real-time mixing** (e.g., background music + TTS at the same
  time): the script only handles a single source at a time.
- **Use the host's real microphone**: the container has no mic
  device, and headless Chromium wouldn't see it anyway. TTS / file
  injection is the only audio source.

## When something doesn't work

| Symptom | Likely cause | Fix |
|---|---|---|
| `tool stream --speak` returns `js_error: no audio senders found` | Init script not installed | Run `tool stream --prepare` BEFORE starting the call. If browser restarted, re-run `--prepare`. |
| `js_error: replaceTrack failed on all senders` | The peer connection rejected the track (rare; usually a Teams reconnection state) | Wait a few seconds and retry; if it persists, hang up and re-call |
| `Duration_s ~ audio_duration_s + ~1s` | Normal; includes Chromium round-trip + AudioContext setup | None needed |
| `getUserMedia` fails (only visible if you call it manually via `tool browser --evaluate`) | Page is `about:blank` or the fake-device flags were removed from `entrypoint.sh` | Navigate to Teams; if flags are missing, rebuild the image |
| `--inject-via-paplay` does nothing in a call | Expected; headless Chromium doesn't see PulseAudio sources | Use `--speak` or `--inject-audio` instead |
| `tool stream --capture-remote` always shows `taps: 0` even mid-call | Teams' CSP blocks `ws://` URLs other than `ws://localhost:8097` and the `wss://*.trouter.skype.com` family; the WebSocket to our listener (port 9224) is rejected | Don't use the WebSocket capture path. Use `parec` on `virtual_mic.monitor` via `tool listener --capture-system` (run inside the container) — see `.pi/skills/transcripts/SKILL.md` |

## How the setup was built (one-time, in `entrypoint.sh` + `tools/stream.py`)

**`entrypoint.sh`** launches Chromium with:

    --use-fake-ui-for-media-stream
    --use-fake-device-for-media-stream
    --use-file-for-fake-audio-capture=/data/fake-audio.wav

The fake-audio-capture file is generated as 60 s of silence at
container start (so the mic produces silence until the JS script
replaces the track).

It also starts PulseAudio in dummy mode and creates a `virtual_mic`
null-sink. This sink has a critical second role beyond testing:
**Chromium's audio service renders the decoded remote-party audio
to `virtual_mic`**, so `parec --device=virtual_mic.monitor` reads
the call audio for transcription. See
`.pi/skills/transcripts/SKILL.md` for the working capture path
(system capture on `virtual_mic.monitor`, not the WebSocket path,
which is blocked by Teams' CSP).

**`tools/stream.py`** has the JS controller as a string constant
(`AUDIO_INJECTOR_INIT_SCRIPT`). On every `--speak` / `--inject-audio`
call, the tool:

1. Connects to the running Chromium via Playwright CDP.
2. Calls `ctx.add_init_script(controller_js)` so the script runs on
   every future page load.
3. Also calls `page.evaluate(controller_js)` on the current page
   (add_init_script only applies to future loads, not the current
   one).
4. Reads the WAV file as base64.
5. Calls `page.evaluate('async (b64) => await window.__teamsSpeak(b64)', b64)`.
6. Waits for the JS to return (the `source.onended` promise).
7. Returns the result as JSON.

The controller is idempotent (`window.__teamsAudioInjectorInstalled`
flag), so re-installation is a no-op.
