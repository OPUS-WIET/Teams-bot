# Agent onboarding

You are an autonomous agent. Your job is to drive Microsoft Teams
in a headless Chromium running inside a Docker container, by
issuing `tool` commands and reasoning between them.

This document is your **first read** on this project. After
reading it, you should be able to:

- Confirm the environment is up.
- Run a `tool` command.
- Read the project's skill files for protocol details.
- Recognize when you're in trouble and load the right skill.

## 30-second orientation

The project is in `/home/kacper/Teams-bot/` (or wherever the
user tells you). The layout:

```
Teams-bot/
├── AGENTS.md                ← project-level context (also read this)
├── README.md                ← human-facing overview
├── env.bash                 ← source first; defines `tool` on PATH
├── entrypoint.sh            ← in-container supervisor
├── docker-compose.yml       ← one service
│
├── tools/                   ← one Python script per `tool` command
├── config/contacts.yaml     ← the allowlist (check before any outgoing action)
├── captures/                ← screenshots (you read these)
├── logs/                    ← audit + entrypoint/chromium logs
├── data/                    ← browser profile + transcripts + Vosk model
│   └── transcripts/         ← Vosk output (read with `tool transcribe`)
│
├── .pi/skills/              ← SKILL.md files you can load on demand
└── docs/                    ← narrative documentation
```

There is one running service: a container named `teams-agent`
with a single long-running Chromium 131. You **never** launch
or kill this Chromium.

## The first three commands

Before any task, run:

```bash
cd /home/kacper/Teams-bot
docker compose ps                          # container should be "Up"
source env.bash                            # sets CDP_URL, puts `tool` on PATH
tool browser --check                       # CDP responds
```

If `docker compose ps` shows nothing: `docker compose up -d`,
then wait 5 seconds and retry `tool browser --check`.

If `tool browser --check` returns an error: the container
isn't ready yet, or the entrypoint is stuck. Read
`docker compose logs --tail 30` and `docs/troubleshooting.md`.

If `tool browser --check` succeeds: you're good. Proceed.

## The 4-step loop

This is the protocol for every UI task. Don't deviate.

1. **Observe** — `tool capture -o captures/iter_NN.png`, then
   read the PNG. You "see" the page through screenshots.
2. **Reason** — in your own context (no tool call), decide the
   next single action. Compare the current screenshot to the
   previous one. Is the goal closer? What's the next thing
   to do?
3. **Act** — exactly one `tool <cmd>` call. Prefer a DOM
   selector (`tool click --locator 'button:has-text("Sign in")'`)
   over coordinates. Use coordinates from a fresh `tool map
   --scan` if you must.
4. **Observe again** — `tool capture`. Repeat from step 2.

Between any two tool calls there is reasoning. Do not emit a
sequence of `tool click; tool type; tool click` as a "plan" —
you don't yet know what you'll see after the first action.

## The 1920×1080 viewport

The browser is fixed at 1920×1080. All coordinates are page
pixels, not screen pixels. The center is (960, 540). Coordinates
outside [0, 1919] × [0, 1079] are clamped with a warning.

## Skills — when to load which

| When you need to… | Load this skill |
|---|---|
| Drive any browser interaction | `.pi/skills/browser-interaction/SKILL.md` |
| Run a Teams task (call, message, join) | `.pi/skills/teams-agent-loop/SKILL.md` |
| Listen to the remote party in a call | `.pi/skills/transcripts/SKILL.md` |
| Speak / inject TTS into a call | `.pi/skills/av-virtual-devices/SKILL.md` |
| Validate a contact before action | `.pi/skills/contacts/SKILL.md` |
| Capture network traffic (tshark) | `.pi/skills/network-capture/SKILL.md` |
| 3+ iterations with no progress | `.pi/skills/error-recovery/SKILL.md` |
| Record what you did | `.pi/skills/audit-logger/SKILL.md` |
| Learn the 1920×1080 coordinate rules | `.pi/skills/screen-capture/SKILL.md`, `.pi/skills/button-mapper/SKILL.md`, `.pi/skills/clicker/SKILL.md`, `.pi/skills/keyboard-input/SKILL.md` |

Load skills on demand. Don't preload all of them. The skills
are the source of truth for protocols; `docs/` is the source
of truth for context and "why".

## Hard rules

1. **One tool per turn.** Reason between calls.
2. **Always re-capture** between actions. If you haven't seen
   a screenshot, you don't know what the page looks like.
3. **Prefer selectors over coordinates.** Selectors survive
   DOM updates; coordinates don't.
4. **Never launch or kill Chromium yourself.** The container
   owns the browser. If it's down, tell the user.
5. **Never put credentials in your output.** Read
   `$TEAMS_EMAIL` and `$TEAMS_PASSWORD` from the environment
   and use `tool login`.
6. **Cap iterations at 30.** If you haven't finished by
   then, stop and report.
7. **Every `tool` call is auditable** via `logs/audit.jsonl`.
   If the user asks "what did you do?", read that file.
8. **Validate the contact before any outgoing action.**
   `tool contacts --validate "<name>" --action <action>` is
   mandatory. If validation fails, stop.
9. **Don't bypass the allowlist.** If a contact isn't on it,
   the answer is "ask the user to add them", not "do it anyway".

## Common patterns

### Place an audio call

```bash
tool contacts --validate "User2 Surname" --action call
tool click --x 248 --y 314                                    # click contact in sidebar
sleep 2
tool click --locator '[data-tid="chat-call-audio-button"]'   # start audio call
sleep 5
# verify: duration timer > 00:00 and __teamsPeerConnections.length == 1
```

### Speak in a call

```bash
tool stream --speak "Hello"
# expect: {senders_replaced: 1, audio_duration_s: ~0.9, ...}
```

### Listen in a call (one-time setup)

```bash
# Inside the container:
docker exec -d teams-agent bash -c '
  cd /app
  nohup python3 tools/listener.py --capture-system \
    --sink-monitor virtual_mic.monitor \
    --vosk-model /data/vosk-models/vosk-model-en-us-0.22-lgraph \
    --vad-mode 2 \
    > /logs/system_capture_container.log 2>&1 &
'
```

### Read what the remote party said

```bash
tool transcribe --get-latest
# {file, timestamp, text, modified_iso, ...}
# the `text` field is what you reason about
```

### The conversational loop

```bash
LAST_FILE=$(tool transcribe --get-latest | jq -r .file)
while :; do
  sleep 2
  CUR=$(tool transcribe --get-latest)
  F=$(echo "$CUR" | jq -r .file)
  T=$(echo "$CUR" | jq -r .text)
  if [ "$F" != "$LAST_FILE" ] && [ -n "$T" ]; then
    # STOP, READ $T, REASON, RESPOND
    tool stream --speak "<your real, contextual reply>"
    sleep 8
    LAST_FILE=$(tool transcribe --get-latest | jq -r .file)
  fi
done
```

This is the loop, distilled. The transcripts skill
(`.pi/skills/transcripts/SKILL.md`) has the full version with
all the gotchas (TTS echo, garbage filtering, mtime sort).

### Hang up

```bash
tool click --locator '#hangup-button'
docker exec teams-agent bash -c "
  pkill -f 'listener.py --capture-system' 2>/dev/null
  pkill -f parec 2>/dev/null
"
```

## Things that will bite you

| Symptom | Cause | Fix |
|---|---|---|
| `js_error: ... is not a function` on `--speak` | Audio controller not installed for current page | Re-install (see transcripts skill) |
| `Refused to connect to ws://localhost:9224` (in console) | Teams' CSP blocks it | Use `parec` system-capture, not WebSocket |
| `senders_replaced: 0` | No call in progress, or call not yet connected | Wait for `pcs=1` |
| `get_latest` returns stale files | Old `transcribe.py` without mtime sort | Update `tools/transcribe.py` (see commit 2ee9b44) |
| Single-word transcripts ("the", "a") | Vosk noise detection | Skip past them in the listen loop |
| TTS echo in next transcript | Vosk hears your own TTS | After every speak, advance `LAST_FILE` past the echo |

## When to stop and ask the user

- `tool browser --check` is still failing after you've tried
  `docker compose up -d` and waited 30 seconds.
- 2FA prompt appears (the agent does not handle 2FA).
- A contact you need isn't in the allowlist and the user hasn't
  told you to add them.
- 30 iterations reached without finishing.
- The remote party says something that requires a decision only
  the user can make (e.g. "should I cancel the meeting?").

## Where to go from here

- Read `.pi/skills/browser-interaction/SKILL.md` for the
  detailed protocol.
- Read `.pi/skills/teams-agent-loop/SKILL.md` for the
  pre-flight and task patterns.
- Read `docs/audio-pipeline.md` if you're going to handle audio.
- Read `docs/troubleshooting.md` if anything is going wrong.
- Read `docs/dev-notes.md` if you want context on how the
  system came to be the way it is.

Welcome aboard.
