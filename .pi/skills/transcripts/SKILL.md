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

The full pipeline is provided by `tool listener`:

1. **Run once**: `tool listener --setup` (downloads the Vosk model, ~128MB)
2. **Start the listener** (in a separate terminal or backgrounded):
   ```bash
   tool listener --start
   ```
   This starts a WebSocket server on `ws://0.0.0.0:9224` that
   receives 16 kHz mono Int16 PCM from the page, runs VAD
   (webrtcvad), and transcribes speech segments with Vosk into
   `data/transcripts/transcript-<timestamp>.txt`.
3. **Inject the capture JS** in the Teams page:
   ```bash
   tool stream --capture-remote
   ```
   This calls `__teamsStreamRemote(wsUrl)` in the page, which
   taps every audio receiver on every captured `RTCPeerConnection`
   and streams the audio to the listener.
4. **Talk to the other party**. When they speak, VAD detects it,
   Vosk transcribes it, a file appears in `data/transcripts/`.
5. **You (the LLM)** periodically run `tool transcribe --get-latest`
   and respond via `tool stream --speak "..."`.

### Important: the controller must be installed before the call

The page-side controller (`__teamsStreamRemote`) is installed
either via `add_init_script` (for future page loads) or via
`page.evaluate` (for the current page). The override of
`window.RTCPeerConnection` only catches peer connections that are
created AFTER the override is in place. **If the Teams page was
already in a call when the controller was installed, the existing
peer connections are not captured** and the capture will find 0
listeners.

**Fix**: reload the Teams page (this drops the call) so the
controller is installed fresh. Then re-join the call. The new peer
connections will be captured.

In the chat, I should tell the user this if `tool stream --capture-remote`
returns `"listeners": 0` even though they're in a call.

### Other useful commands

```bash
tool listener --status           # is the listener running?
tool listener --stop             # stop it
tool stream --capture-remote-status    # how many taps are active?
tool stream --stop-capture-remote      # close the WebSocket from the page
```
