---
name: transcripts
description: "Run a continuous listen-then-respond loop against an active Teams call. Uses the container's PulseAudio `parec` to capture the call audio, Vosk to transcribe, and `tool stream --speak` to reply. Load this skill whenever the user asks to engage with an active Teams call conversationally, watch for transcriptions, listen to the other party, hold a conversation, etc."
---

# Conversational call loop — listen, read, reply

The user wants the agent to talk to someone in a real Teams call. The
agent listens to the call audio, transcribes it locally, and replies
with TTS. The remote party hears the agent's TTS through the normal
WebRTC audio path.

## TL;DR — the working pipeline

```
                    ┌─────────────────────────────────────┐
   remote party ──► │  Chromium (headless)                │
   (their mic)      │    WebRTC ──► audio receiver track  │
                    │             │                       │
                    │             ▼                       │
                    │  Chromium's audio service ──►       │
                    │  PulseAudio virtual_mic sink        │
                    │             │                       │
                    │             ▼ monitor source        │
                    │  parec (16 kHz mono PCM)            │
                    │             │                       │
                    │             ▼                       │
                    │  listener.py _system_capture        │
                    │    webrtcvad → Vosk                  │
                    │             │                       │
                    │             ▼ writes                │
                    │  data/transcripts/transcript-*.txt  │
                    │             ▲                       │
                    │             │ poll (mtime)          │
                    │             │                       │
                    │  Pi (LLM) ──┘                       │
                    │    reads text                       │
                    │    reasons about reply              │
                    │             │                       │
                    │             ▼                       │
                    │  tool stream --speak "reply"        │
                    │    edge-tts → WAV → base64           │
                    │    window.__teamsSpeak(b64)         │
                    │    replaceTrack on WebRTC senders   │
                    └─────────────┬───────────────────────┘
                                  ▼
                            remote party hears reply
```

## ⚠️ Two paths exist; only ONE works

There are two code paths in the project for capturing remote audio:

1. **`__teamsStreamRemote(wsUrl)`** — page-side Web Audio tap on the
   receiver track, sending PCM over a WebSocket to `tool listener --start`.
2. **`tool listener --capture-system --sink-monitor virtual_mic.monitor`**
   — `parec` on the container's PulseAudio sink monitor, piped to Vosk.

**Path 1 is BLOCKED by Teams' Content Security Policy.** The CSP
only allows `ws://localhost:8097` and `wss://*.trouter.skype.com`
in its `connect-src` directive. Any other `ws://` URL is rejected
by the browser with:

> Refused to connect to 'ws://localhost:9224/' because it violates
> the Content Security Policy directive: "connect-src ... ws://localhost:8097
> wss://*.trouter.skype.com ..."

**Path 2 works.** Chromium's audio service renders the decoded remote
audio TO the `virtual_mic` PulseAudio sink (sink 1, the only sink in
the container). `parec` on `virtual_mic.monitor` reads that audio,
Vosk transcribes it, and files appear in `data/transcripts/`.

## How to set it up (one-time per session)

```bash
# 1. From the host: verify the browser is in a call
tool browser --check                         # CDP OK
tool capture -o captures/call_state.png      # visual confirmation
# (read the screenshot to see if a call is active; the call duration
#  is shown as #call-duration-custom in the top-left)

# 2. From the host: kick off system capture INSIDE the container.
#    --sink-monitor virtual_mic.monitor is the key flag.
docker exec -d teams-agent bash -c "
  cd /app
  nohup python3 tools/listener.py --capture-system \
      --sink-monitor virtual_mic.monitor \
      --vosk-model /data/vosk-models/vosk-model-en-us-0.22-lgraph \
      --vad-mode 2 \
    > /logs/system_capture_container.log 2>&1 &
"

# 3. Verify it's running and getting audio
docker exec teams-agent ps aux | grep -E 'parec|listener' | grep -v grep
# expect: 1 listener process + 1 parec process

# 4. Sanity check: capture 2s of audio, check it has non-zero content
docker exec teams-agent bash -c "
  timeout 2 parec --device=virtual_mic.monitor --rate=16000 \
      --channels=1 --format=s16le 2>/dev/null > /tmp/check.raw
  python3 -c '
import struct
with open(\"/tmp/check.raw\",\"rb\") as f: data=f.read()
n=len(data)//2; s=struct.unpack(\"<\"+\"h\"*n,data)
print(f\"samples={n} peak={max(abs(x) for x in s)} rms={(sum(x*x for x in s)/n)**0.5:.1f}\")
'
"
# expect: peak > 100, rms > 1 when remote party is speaking
```

## The listen → respond loop

```bash
LAST_FILE=$(tool transcribe --get-latest 2>/dev/null | grep -oP '"file":\s*"\K[^"]+' | head -1)

# 1. LISTEN
for i in $(seq 1 90); do
  sleep 2
  RESULT=$(tool transcribe --get-latest 2>/dev/null)
  FILE=$(echo "$RESULT" | grep -oP '"file":\s*"\K[^"]+' | head -1)
  TEXT=$(echo "$RESULT" | grep -oP '"text":\s*"\K[^"]+' | head -1)
  if [ -n "$FILE" ] && [ "$FILE" != "$LAST_FILE" ] && [ -n "$TEXT" ]; then
    # 2. STOP the loop and READ the transcript
    echo ">>> USER SAID: $TEXT"
    break
  fi
done

# 3. REASON about the text in your own context (no tool call).
#    Decide on a real, contextual reply. Don't just say "got it".
#    Match language. Keep it 1-3 sentences.

# 4. ACT — speak the reply
tool stream --speak "<your real reply>"

# 5. After the TTS plays (~1-5 seconds), advance LAST_FILE to skip the
#    TTS echo transcript that Vosk will produce, then go back to step 1.
sleep 8
LAST_FILE=$(tool transcribe --get-latest 2>/dev/null | grep -oP '"file":\s*"\K[^"]+' | head -1)
# (back to step 1)
```

## Critical rules

1. **Never re-respond to the same file.** Compare filenames. If the
   latest is unchanged from the one you already replied to, stay silent.
   Otherwise you end up in an infinite "got it" loop.
2. **THINK about the transcript text before responding.** Read it,
   understand what was actually said, then formulate a contextual
   reply. Don't reply with a generic acknowledgment.
3. **Speak in the same language as the transcript.** English → English,
   Polish → Polish.
4. **Keep responses concise** (1–3 sentences). Long monologues feel
   unnatural in a call.
5. **Skip the TTS echo.** After `tool stream --speak`, Vosk will
   transcribe the injected audio too (it plays through the same
   monitor). Update `LAST_FILE` to that new file before resuming
   the listen loop, or you'll respond to your own TTS.
6. **Garbage transcripts are normal.** Vosk often returns "the" or
   short noise fragments on silence. Don't reply to single-word
   fragments unless they form a coherent utterance. If the new file's
   text is just "the", "a", or similar, advance LAST_FILE and keep
   listening.
7. **Watch the call duration.** The remote party can hang up. If
   `#call-duration-custom` disappears or `#hangup-button` is gone,
   the call ended.

## How `tool transcribe --get-latest` works

```bash
tool transcribe --get-latest
# → {
#     "file": "transcript-20260606-065243.txt",
#     "timestamp": "20260606-065243",
#     "text": "the hello how are you the",
#     "size_bytes": 26,
#     "modified_iso": "2026-06-06T06:52:43Z"
#   }
```

The tool sorts by **filesystem mtime** (not by filename) because the
container writes files with UTC timestamps and the host runs in CEST
(or another zone). Lexicographic sort on `YYYYMMDD-HHMMSS` would
give wrong results when the two zones disagree — e.g. a file from
06:47 UTC (08:47 CEST) sorts **before** a file from 08:31 CEST even
though the latter is older. **Always trust `mtime` for ordering.**

The container's listener writes files owned by `root` (because the
listener runs as root inside the container). The bind mount makes
them visible to the host user with `chmod 644`. You can `cat` them
from the host shell.

## Verifying the call is still alive

```bash
# Quick: get call duration
tool map --selector '#call-duration-custom'
# returns {x, y, box} for the timer; text is "MM:SS"

# Programmatic: ask the page
python3 -c "
import sys; sys.path.insert(0, 'tools')
from _cdp import connect
with connect() as (pw, browser, ctx, page):
    print(page.evaluate('() => document.getElementById(\"call-duration-custom\")?.textContent'))
"
```

If the timer is gone, the call ended. Inform the user and stop
the loop.

## What I do NOT do

- ❌ I do not start or kill the browser.
- ❌ I do not start or kill the system-capture process casually —
  only kick it off via `docker exec -d` once per session. If the
  user wants to restart it, they can do so explicitly.
- ❌ I do not delete transcript files (the user may want them for
  debugging; the next `tool transcribe --get-latest` ignores the
  older ones anyway because we track by mtime).
- ❌ I do not edit the Vosk model or its files.
- ❌ I do not rely on the WebSocket capture path (it's blocked by
  CSP). I use the system-capture path exclusively.

## Files / dirs

| Path | Purpose |
|---|---|
| `data/transcripts/` | Vosk output. Host: `./data/transcripts/`. Container: `/data/transcripts/`. |
| `data/vosk-models/` | Vosk model files. Set up once via `tool listener --setup`. |
| `logs/listener.log` | WebSocket listener (rarely used). |
| `logs/system_capture_container.log` | System capture stderr/stdout (container). |
| `captures/*.png` | Screenshots for the visual state of the call. |

## Teardown

```bash
# Stop system capture inside the container
docker exec teams-agent bash -c "pkill -f 'listener.py --capture-system'; pkill -f parec"

# Verify
docker exec teams-agent ps aux | grep -E 'parec|listener' | grep -v grep
# expect: no output
```
