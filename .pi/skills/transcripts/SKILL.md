---
name: transcripts
description: "Read text files dropped by an external transcription process and respond via --speak. The standard 'observe what the other party said, decide, speak' loop applied to transcribed conversation. Load this skill when the user asks to engage with an active Teams call conversationally, watch for transcriptions, listen to the other party, or similar."
---

# Transcripts → Response

## The directory

```
data/transcripts/
```

Bind-mounted at `/data/transcripts/` inside the container. An
external process (e.g., a Whisper-based transcriber) drops plain
text files here. Each filename is:

```
transcript-YYYYMMDD-HHMMSS.txt
```

The YYYYMMDD-HHMMSS prefix is lexicographically sortable, so
"latest" = "highest sort order". File content is the transcribed
text of what the remote party just said, plain UTF-8.

Examples:

```
data/transcripts/transcript-20260605-143000.txt    ← older
data/transcripts/transcript-20260605-143105.txt    ← newer
data/transcripts/transcript-20260605-143210.txt    ← latest
```

## The tool

```bash
tool transcribe --get-latest        # one-shot: return latest file content
tool transcribe --list              # diagnostic: all files
tool transcribe --follow --interval 2   # poll every 2s; print when latest changes
```

`--get-latest` is the LLM-loop step. It returns:

```json
{
  "status": "ok",
  "file": "transcript-20260605-143105.txt",
  "timestamp": "20260605-143105",
  "text": "Hello, can you hear me? I have a question about the deployment.",
  "size_bytes": 87,
  "modified_iso": "2026-06-05T14:31:05Z"
}
```

If the directory is empty, `"file": null` and `"text": null` with a
helpful message.

## The loop (the "autonomous" part)

The user has set up a process (outside this project) that:
1. Captures the remote party's audio from the active Teams call
2. Transcribes it (e.g., with `faster-whisper`)
3. Writes the result to `data/transcripts/transcript-YYYYMMDD-HHMMSS.txt`

When the user asks me to engage with the conversation
("watch transcripts", "engage with the call", "respond to what
they say"), I do this loop:

```
OBSERVE:  tool transcribe --get-latest
REASON:   Is the file different from the last one I responded to?
          If same → do nothing (silence).
          If new → read the text, understand it, decide if a response is needed.
ACT:      If a response is needed: tool stream --speak "<response>"
          If no response is needed (the speaker was just chit-chatting,
          or the message doesn't address me): stay silent.
REMEMBER: Note the filename I just acted on (in the chat message I send
          back to the user) so I don't re-respond to the same file
          if I'm re-prompted.
```

The "every 2s" is a **polling frequency** — it refers to how often
Pi (or whoever is driving me) should re-prompt me with this loop.
I don't have an internal clock; I only act when the user (or a Pi
loop) prompts me. The user has chosen "Version A" which means Pi
will inject a periodic prompt to re-run this loop.

## Critical rules

1. **Never re-respond to the same file.** If the latest file is the
   one I already responded to in a previous turn, do nothing. This
   prevents infinite loops where I'd just keep saying the same thing.

2. **Speak in the same language as the transcript.** If the text is
   in Polish, my response should be in Polish. If in English, English.

3. **Keep responses concise** (1–3 sentences). TTS injection is fast
   but not instantaneous; long monologues feel unnatural in a call.

4. **Match the speaker's tone.** If they're casual, be casual. If
   they ask a question, answer it. If they make a statement, you can
   acknowledge briefly or stay silent.

5. **Don't speak if the transcript is empty or nonsense.** The
   transcriber might output garbage on silence or noise. If the text
   is empty, whitespace only, or obviously malformed (e.g., single
   character, repeated characters), stay silent.

6. **Use the contact's name** if you know who they are. The user's
   contacts are in `config/contacts.yaml`. The remote party in the
   active call is in the chat panel — `tool map --scan` can find
   their name.

7. **If the transcript contains a question, answer it.** If it
   contains a request, fulfill it (within the limits of what you
   can do via tools). If it's a greeting, greet back.

## Failure modes

| Symptom | Likely cause | Action |
|---|---|---|
| `tool transcribe --get-latest` returns `file: null` | Directory empty; transcription not running | Inform the user; the transcription pipeline is out of scope for this skill |
| Same file returned every time | The transcription process stopped, or is producing files with the same name | Check that the transcription script is running and writing new files |
| Garbage text returned | Transcriber misheard (noise, crosstalk) | Stay silent or say "Sorry, could you repeat that?" |
| Multiple files appearing in quick succession | Speaker said multiple things in a row | Process them in order; if they're all part of one utterance, treat them as a single response |
| File appears with no text | Empty file dropped | Stay silent |

## What I do NOT do

- ❌ I do not run the transcription process itself.
- ❌ I do not capture the audio from the call.
- ❌ I do not delete or modify transcription files.
- ❌ I do not maintain conversation history beyond what I see in the
  latest file. Older files stay in the directory for debugging.

## How the transcription is expected to be wired up

The user runs something like:

```bash
# Pseudocode — actual implementation is the user's choice
while true; do
    # 1. Capture remote audio from the page (somehow)
    audio = capture_remote_audio()
    # 2. Transcribe
    text = whisper_transcribe(audio)
    # 3. Write to the directory
    ts = date +%Y%m%d-%H%M%S
    echo "$text" > data/transcripts/transcript-$ts.txt
    # 4. Wait a bit
    sleep 1
done
```

How to get `capture_remote_audio()` to work is the user's problem.
Common approaches (any of these are fine):

1. **Inject a JS hook into the Teams page** that taps into the
   WebRTC receivers and streams audio to the host (we already have
   the JS infrastructure for this — see the
   `av-virtual-devices` skill).
2. **Use `parec` to capture from a PulseAudio source** (only works
   if Chromium's audio output is actually routed through PulseAudio,
   which it isn't in headless mode — so this doesn't work for us).
3. **Use a virtual audio loopback** at the OS level (requires
   `snd-aloop` kernel module; we don't have it).
4. **Use the host's actual audio input** (would require the host
   to be playing the remote audio through speakers, which is the
   "I have a real machine and Teams is open in a real browser"
   scenario — not our case).

For our container, **option 1 (JS hook) is the only viable one**.
The user can extend the existing `AUDIO_INJECTOR_INIT_SCRIPT` in
`tools/stream.py` to also expose a `__teamsStreamRemote(wsUrl)`
function that sends remote audio over WebSocket to a local Whisper
process.
