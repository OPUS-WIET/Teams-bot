# Teams Meeting Join — Skill Overview

This skill guides you through joining a Microsoft Teams calendar meeting,
extracting its description, and conducting a spoken conversation via TTS.
It covers the entire lifecycle: Calendar → Details → Prejoin → Audio
Prepare → Join → Speak/Listen Loop → Leave.

## When to Load This Skill

Load this skill when the user asks you to:
- Join a specific Teams meeting from the calendar
- Attend a meeting and have a spoken conversation
- Participate in a meeting described in the calendar
- Discuss meeting topics with other participants

## Preconditions

1. **Browser is running** and reachable at `http://localhost:9222`
   ```bash
   source env.bash && tool browser --check
   ```
2. **User is logged in** to Teams (cookies persist in `data/chromium-profile/`)
3. **Meeting link or meeting title** is known (or visible on Calendar)
4. **Listener is running** inside the container, writing transcripts to
   `/data/transcripts/` (verify: `ls /data/transcripts/`)
5. **`edge-tts`** is installed (required for `tool stream --speak`)

## The 6-Step Flow

```
Step 1 ── Navigate to Calendar
Step 2 ── Open meeting, extract description via CDP
Step 3 ── Navigate to meeting prejoin page
Step 4 ── Audio Prepare: --prepare --no-reload  [THE CRITICAL STEP]
Step 5 ── Click Join now → Listen/Respond loop
Step 6 ── Leave gracefully
```

Each step has its own file in `steps/`. Read them in order.

## ⚠️ The One Rule That Makes Everything Work

**Step 4 must be done with `--no-reload`.**

```bash
tool stream --prepare --no-reload   # installs init script, NO page reload
```

Then immediately click "Join now" — do NOT navigate anywhere between
`--prepare` and clicking Join.

If you use `--prepare` with the default reload flag, the page reloads to
the main Teams URL, destroying the prejoin state. Navigating back to the
meeting after that loses the init script, because the script was
installed on the (now-unloaded) prejoin page.

Why: Teams creates its `RTCPeerConnection` the moment you click "Join
now". If the init script isn't running at that exact moment,
`window.__teamsSpeak` has zero peer connections to replace tracks on.
There is no recovery path — you must rejoin with the correct sequence.

## Key Rules

1. **One tool per turn.** Reason between calls. Do not emit a sequence.
2. **Extract meeting description via CDP** before joining — never guess.
3. **Never navigate after `--prepare --no-reload`.** Click Join immediately.
4. **Track transcript files by mtime**, not filename. Use `tool transcribe --get-latest`.
5. **Skip TTS echo.** After speaking, update `LAST_FILE` to the latest
   transcript before resuming the listen loop. If you don't, you'll
   respond to your own voice.
6. **Keep responses concise** — 1–3 sentences. Match the language of
   the transcript (English → English, Polish → Polish, etc.).
7. **Log everything** to the audit file with `tool audit --event`.

## Error Recovery

| Symptom | Cause | Fix |
|---|---|---|
| `no audio senders found` | Init script installed after RTCPeerConnection created | Rejoin with correct `--prepare --no-reload` sequence |
| Join button not found | Prejoin not fully loaded | `sleep 5`, re-scan |
| Init script missing | Used `--prepare` with default reload | Use `--prepare --no-reload` |
| Same transcript file repeated | Listener buffering; not a new utterance | Continue polling |
| Call ended unexpectedly | Remote party hung up | Stop loop, log event |

## Files in This Skill

| File | Purpose |
|---|---|
| `SKILL.md` | This file — overview, rules, preconditions |
| `steps/01-calendar-navigate.md` | Finding and clicking the meeting in Calendar |
| `steps/02-extract-meeting-info.md` | Reading description via CDP before joining |
| `steps/03-join-meeting.md` | Prejoin page → prepare → click Join |
| `steps/04-audio-prepare.md` | The `--prepare --no-reload` revelation and speak command |
| `steps/05-conversational-loop.md` | Poll transcripts, reason, respond with TTS |
| `steps/06-leave-meeting.md` | Graceful exit |
| `docs/meeting-flow-debugging.md` | Troubleshooting table for all failure modes |

## How `tool stream --speak` Works

```
1. edge-tts synthesizes text → WAV (16 kHz mono PCM)
2. WAV injected via Web Audio API
3. RTCPeerConnection track replacement — original silent track swapped
   with TTS track for duration of speech
4. After speech, original track restored
```

The init script (installed by `--prepare`) overrides `RTCPeerConnection`
and exposes `window.__teamsSpeak(b64Audio)`. Without it,
`window.__teamsSpeak` has zero peer connections and returns
`no audio senders found`.

## Transcript Location

- **Host:** `/app/data/transcripts/` (bind mount of `/data/transcripts/`)
- **Container:** `/data/transcripts/transcript-YYYYMMDD-HHMMSS.txt`
- **Format:** One utterance per file, sorted by filesystem mtime

Always use the most recently modified file as the "latest" — do not rely
on lexicographic filename sort (the container writes UTC timestamps, but
the host may run in a different timezone).
