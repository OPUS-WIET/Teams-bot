# Tutorial 2 — hold a conversation in a call

Goal: place a call (like Tutorial 1) and then have an actual
back-and-forth: speak, listen, read what was said, think of a real
reply, speak it, repeat.

Time: 5-10 minutes.

This is the part of the system that took the most debugging to get
right. The interesting bits are the gotchas — read the whole
document, don't skim.

## Prerequisites

- Tutorial 1 worked. You're at the chat view, logged in, contact
  is in the allowlist.
- `parec` is installed in the container (it is — the
  `pulseaudio-utils` package installs it).
- A Vosk model is downloaded. If not, run `tool listener --setup`
  (one-time, ~128 MB download).

## Step 1 — start the system-capture

This is the working audio-capture path. It runs **inside the
container**, reading the `virtual_mic.monitor` source, piping to
VAD + Vosk, and writing transcript files to `/data/transcripts/`
(which is bind-mounted to `./data/transcripts/` on the host).

```bash
# Make sure no old capture is running
docker exec teams-agent bash -c "
  pkill -f 'listener.py --capture-system' 2>/dev/null
  pkill -f parec 2>/dev/null
  sleep 1
"

# Start fresh
docker exec -d teams-agent bash -c '
  cd /app
  nohup python3 tools/listener.py --capture-system \
    --sink-monitor virtual_mic.monitor \
    --vosk-model /data/vosk-models/vosk-model-en-us-0.22-lgraph \
    --vad-mode 2 \
    > /logs/system_capture_container.log 2>&1 &
'
sleep 3
```

Verify it's running:

```bash
docker exec teams-agent bash -c "ps aux | grep -E 'parec|listener.py' | grep -v grep"
# expect: 1 listener process + 1 parec process
```

## Step 2 — verify the capture is actually getting audio

```bash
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
```

When the call is connected and the remote party is speaking, you
should see `peak > 100` and `rms > 1`. When the call is silent
(no one speaking, no audio in the call), you'll see `peak ~ 0`.

If `peak` stays at 0 even though you can see audio rendering in
the call, something is wrong — see `troubleshooting.md` and check
that the sink-inputs are still routed to `virtual_mic`:

```bash
docker exec teams-agent pactl list sink-inputs short
# expect: lines starting with "18  1  ..." (sink 1 = virtual_mic)
```

## Step 3 — open the contact, start the call

```bash
cd /path/to/Teams-bot
source env.bash

# validate
tool contacts --validate "User2 Surname" --action call

# open chat
tool click --x 248 --y 314
sleep 2

# start audio call
tool click --locator '[data-tid="chat-call-audio-button"]'
sleep 6
```

Wait until the call is actually connected (the duration timer
shows something other than `--:--` and the page has a Leave
button):

```bash
python3 -c "
import sys; sys.path.insert(0, 'tools')
from _cdp import connect
with connect() as (pw, browser, ctx, page):
    d = page.evaluate('() => document.getElementById(\"call-duration-custom\")?.textContent')
    pcs = page.evaluate('() => window.__teamsPeerConnections?.length || 0')
    print(f'duration={d} pcs={pcs}')
"
# expect: duration=00:0X pcs=1
```

If `pcs` is 0, the call UI is up but the WebRTC peer connection
isn't established yet. Wait a few more seconds.

## Step 4 — speak your opening line

```bash
tool stream --speak "Hello, can you hear me?"
```

The remote party should hear this. Wait ~5 seconds for any TTS
echo to be flushed by Vosk as a transcript (which you'll ignore),
then check the latest transcript:

```bash
tool transcribe --get-latest
# expect: a file with the TTS echo (text starting with "the ...")
```

**Now: this is the gotcha.** Vosk will transcribe your TTS too,
because the TTS audio is played through the same monitor source
you're capturing from. After you speak, the next file Vosk writes
is **your own TTS** (or a fragment of it), not the remote party's
reply. You need to skip past it.

Note the filename in the response. That's your "current position"
in the transcripts stream.

## Step 5 — the listen → think → respond loop

This is the actual work. The pattern:

```bash
LAST_FILE=$(tool transcribe --get-latest | jq -r .file)
echo "tracking from: $LAST_FILE"

for i in $(seq 1 90); do
  sleep 2
  CUR=$(tool transcribe --get-latest)
  F=$(echo "$CUR" | jq -r .file)
  T=$(echo "$CUR" | jq -r .text)
  if [ "$F" != "$LAST_FILE" ] && [ -n "$T" ]; then
    # STOP the loop, READ the transcript, REASON, then ACT
    echo ">>> USER SAID: $T"
    break
  fi
done
```

When the loop breaks with a `>>> USER SAID: ...` line, you're
in the **respond** phase. The reason/act happens in your own
context, not in a script. Three things matter:

1. **Read the actual text.** "the hello how are you the" is
   "hello how are you" with Vosk artifacts. Strip the leading
   "the" and any trailing "the" — Vosk does that a lot.

2. **Decide a real reply.** Don't reply with a generic
   acknowledgment. The user asked "how are you?" — answer
   "I'm fine, thanks. How are you?" If they asked a question,
   answer it. If they made a statement, acknowledge briefly and
   optionally ask a follow-up.

3. **Speak the reply.**

```bash
tool stream --speak "I'm fine, thanks. How are you?"
```

Then update `LAST_FILE` to skip past the TTS echo, and go back
to listening:

```bash
sleep 8
LAST_FILE=$(tool transcribe --get-latest | jq -r .file)
echo "tracking from: $LAST_FILE"

# now repeat the for-loop
```

The full cycle:

```
listen 2-30 s   →   read transcript   →   think   →   speak   →   skip TTS echo
   ↑                                                                      │
   └──────────────────────────────────────────────────────────────────────┘
```

## Step 6 — handle the garbage transcripts

Vosk will sometimes write very short fragments that aren't real
speech:

- `"the"` (single word, no other context)
- `"the whoo whoo"` (VAD noise detection)
- `"a a a"` (repetitive noise)
- `""` (empty file)

If you reply to these, you'll sound like you're having a
conversation with a broken radio. The rule: **only reply when the
text is a coherent utterance** (a sentence or phrase, not a single
filler word).

If you get a fragment, just advance `LAST_FILE` and keep listening:

```bash
# in the listen loop:
if [ "$F" != "$LAST_FILE" ] && [ -n "$T" ]; then
  # filter out garbage
  if [ ${#T} -lt 8 ] || echo "$T" | grep -qE "^(the|a|an)\s*(the|a|an|\s)*$"; then
    LAST_FILE="$F"  # skip past it
    continue
  fi
  echo ">>> USER SAID: $T"
  break
fi
```

This is informal — the LLM agent should use its own judgment.

## Step 7 — a worked example

| Time | Event | What you do |
|---|---|---|
| 00:00 | Started call, said "Hello, can you hear me?" | `tool stream --speak` |
| 00:05 | TTS echo transcript: "the hello can you hear me the" | `LAST_FILE = that file` |
| 00:08 | You ask "are you doing here" in real voice | (just sit and wait) |
| 00:15 | New transcript: "the are you doing here" | Read it. Reply: "I'm here, listening to you. What would you like to talk about?" |
| 00:18 | `tool stream --speak` plays the reply | (wait) |
| 00:26 | TTS echo transcript: "the i'm here listening to you..." | `LAST_FILE = that file` |
| 00:35 | New transcript: "the can you say about yourself" | Reply: "I'm an AI agent that drives a Teams browser in Docker. I listen with Vosk and reply with TTS." |
| 00:48 | New transcript: "the who are you" | (this is similar to the previous one — both are asking identity; consolidate the answer) |

Notice how consecutive transcripts can be the **same question
rephrased**. As an LLM, you don't need to answer the same question
twice in a row — you can carry the same thread forward.

## Step 8 — hang up and tear down

```bash
tool click --locator '#hangup-button'

# Stop the system-capture
docker exec teams-agent bash -c "
  pkill -f 'listener.py --capture-system' 2>/dev/null
  pkill -f parec 2>/dev/null
"
sleep 1
docker exec teams-agent ps aux | grep -E 'parec|listener' | grep -v grep
# expect: empty
```

## Step 9 — audit

```bash
tool audit --event task_end --detail "Tutorial 2: held a conversation with User2, N turns" --iterations 30
```

## What you should have learned

- The system-capture is `parec` on `virtual_mic.monitor` inside
  the container, NOT the WebSocket path (which is blocked by CSP).
- After every TTS, Vosk writes a transcript of your own speech
  (the echo). You have to skip past it.
- Vosk often prefixes or appends the word "the" to its
  transcripts. Strip it.
- Single-word or noise fragments are common. Don't reply to them.
- The loop is: listen, read, think, speak, skip-echo, repeat.
- Teardown matters: stop `parec` when you're done or it keeps
  running and writing files.

## Where to go next

- **Troubleshooting** — [`../troubleshooting.md`](../troubleshooting.md)
  if anything in this loop went wrong.
- **Audio pipeline details** — [`../audio-pipeline.md`](../audio-pipeline.md)
  if you want to understand the VAD and Vosk parameters.
- **Dev notes** — [`../dev-notes.md`](../dev-notes.md) for the
  history of how this pipeline was arrived at.
