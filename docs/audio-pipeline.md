# Audio pipeline

This is the part of the system that took a debugging session to get
right. Both directions — agent speaks to the remote party, and the
remote party is heard by the agent — are working as of the current
build.

## TL;DR

| Direction | Path | Working? |
|---|---|---|
| **Out** (agent → remote) | `tool stream --speak` → Web Audio API → `sender.replaceTrack` | ✅ |
| **In** (remote → agent) | `parec --device=virtual_mic.monitor` → Vosk → `data/transcripts/` | ✅ |
| ~~Page-side WebSocket capture~~ | `__teamsStreamRemote(ws://...)` | ❌ **Blocked by Teams' CSP** |

The third row is the dead-end we tried first. It's left in the
codebase but should not be used. The working path is row 2.

## Why we can't use a "real" mic

Headless Chromium does not enumerate PulseAudio audio inputs. If
you call `getUserMedia({ audio: true })` without the fake-device
flag, the browser raises `NotFoundError` and there's no way to
satisfy it. The container has no `/dev/snd` and no ALSA hardware
that Chromium would see.

We work around this with `--use-fake-device-for-media-stream` and
`--use-file-for-fake-audio-capture=/data/fake-audio.wav`. The
fake-device flag tells Chromium to invent a synthetic mic whose
audio is read from `fake-audio.wav`. We ship a 60-second silent
file as the default, so the mic produces silence until the JS
controller injects TTS.

## Direction 1 — Agent → remote (TTS)

```
operator                       tool stream --speak "Hello"
  │                                       │
  │                                       ▼
  │                              edge-tts → MP3
  │                                       │
  │                                       ▼
  │                              ffmpeg → 16 kHz mono WAV
  │                                       │
  │                                       ▼
  │                              WAV → base64
  │                                       │
  │                                       ▼
  │                              page.evaluate('window.__teamsSpeak(b64)')
  ▼                                       │
                                          ▼
┌─────────────────────────────────────────────────────────────┐
│  In the page (the AUDIO_INJECTOR_INIT_SCRIPT controller)   │
│                                                             │
│  1. AudioContext.decodeAudioData(b64) → AudioBuffer         │
│  2. For every audio sender on every captured RTCPeerConnection:│
│       await sender.replaceTrack(ttsTrack)                   │
│  3. source.start(0)                                         │
│  4. await source.onended                                    │
│  5. sender.replaceTrack(originalTrack)  // restore silence  │
└─────────────────────────────────────────────────────────────┘
                                          │
                                          ▼
                              remote party hears the TTS
```

The controller is installed via Playwright's `ctx.add_init_script`
the first time `tool stream --speak` is called. It runs on every
page load. It is idempotent (`__teamsAudioInjectorInstalled` flag),
so re-installation is a no-op.

**If you reload the page** (e.g. via `tool browser --url`), the
init script re-fires (it's on the context, not the page) and
`__teamsSpeak` is back. If the init script wasn't installed for
the current page, `__teamsSpeak` will be `undefined` and
`tool stream --speak` returns `js_error: ... is not a function`.

**To recover**: run any `tool stream` command (even one that errors
out) — it calls `add_init_script` on the context. Or run this from
the host:

```bash
python3 -c "
import sys; sys.path.insert(0, 'tools')
from _cdp import connect
from stream import AUDIO_INJECTOR_INIT_SCRIPT
with connect() as (pw, browser, ctx, page):
    ctx.add_init_script(AUDIO_INJECTOR_INIT_SCRIPT)
    page.evaluate(AUDIO_INJECTOR_INIT_SCRIPT)
    print('installed')
"
```

## Direction 2 — Remote → agent (transcription)

The capture happens entirely outside the browser. Chromium's audio
service renders the decoded remote-party audio to the
`virtual_mic` PulseAudio sink, and we read that sink's monitor
source with `parec`.

```
remote party's mic
  │
  ▼ WebRTC SRTP
Chromium audio receiver track
  │
  ▼ Chromium audio service
PulseAudio sink: virtual_mic       (sink 1; the only sink in the container)
  │
  ▼ monitor source
parec --device=virtual_mic.monitor --rate=16000 --channels=1 --format=s16le
  │
  ▼ 16 kHz mono Int16 LE
listener.py --capture-system:
    webrtcvad (mode 2) — split into speech segments on silence
    Vosk (vosk-model-en-us-0.22-lgraph) — transcribe each segment
  │
  ▼
data/transcripts/transcript-YYYYMMDD-HHMMSS.txt
  │ bind mount (./data on host)
  ▼
operator runs: tool transcribe --get-latest
```

### Why `virtual_mic.monitor` and not the host's audio device

- The host has no `virtual_mic` (it's a container-internal PulseAudio
  sink).
- Running `parec` on the host and pointing it at the container's
  sink monitor doesn't work — the host and the container are
  separate network namespaces AND separate PulseAudio instances.
- The system-capture process **must run inside the container**.

### Why this works (and `MediaStream` tap on the receiver doesn't)

We tried `new Audio(srcObject=receiverStream); audio.play()` to
"render" the receiver audio to the PulseAudio sink, then
`parec` would capture it. In headless mode this didn't work:
the audio element either refused to autoplay (despite
`--autoplay-policy=no-user-gesture-required`) or produced no
output level at the sink.

The reason it works *anyway* in this setup: Chromium's audio
service in headless mode internally routes the WebRTC stream's
decoded audio through the PulseAudio pipe when an audio
sink-input is created for the page. The page may not be playing
anything, but the audio *service* is, because it's the default
sink (`set-default-sink virtual_mic` in the entrypoint). So the
sink-inputs we see in `pactl list sink-inputs short` are the
audio service's own playback, which carries the remote party.

### The container's sink state at rest

```
$ docker exec teams-agent pactl list sinks short
1  virtual_mic  module-null-sink.c  s16le 2ch 44100Hz  RUNNING

$ docker exec teams-agent pactl list sink-inputs short
18  1  33  protocol-native.c  float32le 2ch 44100Hz
19  1  34  protocol-native.c  float32le 2ch 44100Hz
20  1  35  protocol-native.c  float32le 2ch 44100Hz
21  1  36  protocol-native.c  float32le 2ch 44100Hz
```

Four sink-inputs from Chromium, all routed to sink 1 (`virtual_mic`).
When the call is active and the remote party is speaking, those
sink-inputs carry the decoded audio. `parec` on the monitor
captures it.

### The exact system-capture command

```bash
docker exec -d teams-agent bash -c '
  cd /app
  nohup python3 tools/listener.py --capture-system \
    --sink-monitor virtual_mic.monitor \
    --vosk-model /data/vosk-models/vosk-model-en-us-0.22-lgraph \
    --vad-mode 2 \
    > /logs/system_capture_container.log 2>&1 &
'
```

Flags:

- `--capture-system` — foreground command that spawns `parec` and
  pipes its PCM to the existing `Transcriber` (VAD + Vosk).
  Foreground, not daemonized — that's why we wrap in `nohup` and
  `&` and `docker exec -d`.
- `--sink-monitor virtual_mic.monitor` — the monitor source of the
  `virtual_mic` sink. Don't use `virtual_speaker.monitor` — that
  sink doesn't exist in this image.
- `--vosk-model` — path to a downloaded Vosk model. Default is
  `vosk-model-en-us-0.22-lgraph` (English, large graph, ~128 MB).
  Download once with `tool listener --setup`.
- `--vad-mode 2` — webrtcvad aggressiveness, 0–3. 2 is the default
  and works well for English speech. Lower (0, 1) if you're
  missing quiet speech; higher (3) if you're getting noise as
  speech.

### Verifying the pipeline end-to-end

After starting system-capture, verify it's actually getting audio
(2 seconds of capture from the host's `parec`, then RMS check):

```bash
docker exec teams-agent bash -c '
  timeout 2 parec --device=virtual_mic.monitor --rate=16000 \
      --channels=1 --format=s16le 2>/dev/null > /tmp/check.raw
  python3 -c "
import struct
with open(\"/tmp/check.raw\",\"rb\") as f: data=f.read()
n=len(data)//2; s=struct.unpack(\"<\"+\"h\"*n,data)
print(f\"samples={n} peak={max(abs(x) for x in s)} rms={(sum(x*x for x in s)/n)**0.5:.1f}\")
"
'
# expect: samples=32000 peak>100 rms>1 when remote party is speaking
# expect: samples=32000 peak~0 rms~0 when only silence
```

Then speak and watch for transcripts:

```bash
LAST_FILE=$(tool transcribe --get-latest | jq -r .file)
# wait for Vosk to flush its first segment
for i in 1 2 3 4 5; do
  sleep 3
  CUR=$(tool transcribe --get-latest)
  if [ "$(echo "$CUR" | jq -r .file)" != "$LAST_FILE" ]; then
    echo "first transcript: $(echo "$CUR" | jq -r .text)"
    break
  fi
done
```

## The timezone gotcha and why `get_latest()` sorts by mtime

The container's listener writes files named
`transcript-YYYYMMDD-HHMMSS.txt` using the **container's** local
time, which is UTC. The host runs in CEST (or any other zone). If
we sort lexicographically by filename, a file from 06:47 UTC
(08:47 CEST) sorts **before** a file from 08:31 CEST even though
the latter is older — because 06:47 < 08:31 as strings.

`tool transcribe --get-latest` therefore sorts by **filesystem
mtime**, not by filename. Always trust mtime. The mtime is set by
the bind mount's filesystem when the file appears on the host,
which is wall-clock-correct.

A side effect: the timestamp in the JSON response is the filename
timestamp (UTC), not the host's perception. If you want the host
time, use `modified_iso` in the response, which is `gmtime(st_mtime)`.

## File ownership on the bind mount

`parec` and `listener.py` run as root inside the container. The
files they write to `/data/transcripts/` are root-owned. The bind
mount is `0777`, so the host user can read them with no trouble.
You don't need to `chown` anything.

```
$ ls -la data/transcripts/
-rw-r--r-- 1 root root 213 Jun  6 08:47 transcript-20260606-064703.txt
-rw-r--r-- 1 root root  28 Jun  6 08:47 transcript-20260606-064723.txt
...
```

## Parameters that matter

If transcripts come out garbled or fragmented, the most likely
knobs are:

| Knob | Where | Default | When to change |
|---|---|---|---|
| `--vad-mode` | `tool listener --capture-system` | 2 | Lower (0, 1) if quiet speech is being cut; higher (3) if noise is being transcribed |
| `--rate` | internal, hardcoded | 16000 | Don't change — Vosk is trained on 16 kHz |
| Vosk model | `--vosk-model` | `vosk-model-en-us-0.22-lgraph` | Swap for a smaller model (`vosk-model-small-en-us-0.15`) if startup time matters; larger for accuracy |
| TTS voice | `tool stream --speak --voice ...` | `en-US-JennyNeural` | For non-English replies, use the matching locale voice (e.g. `pl-PL-ZofiaNeural`) |

## See also

- [`architecture.md`](architecture.md) — where this fits in the larger system
- [`tutorials/02-hold-a-conversation.md`](tutorials/02-hold-a-conversation.md) — the listen-respond loop in practice
- [`troubleshooting.md`](troubleshooting.md) — symptoms and fixes
- [`dev-notes.md`](dev-notes.md) — the dead ends and how we found this path
