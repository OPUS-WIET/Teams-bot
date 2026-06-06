---
name: teams-agent-loop
description: "Main agent loop for controlling the MS Teams web UI. Executes any task (call, message, join meeting, hold a conversation) through an iterative perceive-decide-act-observe cycle. Load this skill for all Teams tasks. Uses 1920x1080 viewport."
---

# Teams Agent Loop

## Pre-flight Checks

Before starting the task loop, run in order:

1. **Verify the container is up and CDP is reachable:**
   ```bash
   docker compose ps                            # container should be "Up"
   source env.bash                              # sets CDP_URL=http://localhost:9222
   tool browser --check                         # returns {"status":"ok",...}
   ```

2. **If the container isn't running, start it** (do not relaunch Chromium yourself):
   ```bash
   docker compose up -d
   # wait ~5 seconds for Chromium to bind CDP, then retry tool browser --check
   ```

3. **If the user is logged in** (cookies are in the bind-mounted `data/chromium-profile/`):
   ```bash
   tool browser --url https://teams.live.com/v2/
   tool capture -o captures/landing.png          # verify the avatar shows the user's initials
   ```
   If you see a Sign In screen, run `tool login` (it uses `$TEAMS_EMAIL` / `$TEAMS_PASSWORD`).

4. **Load the approved contacts** so you can validate outgoing actions:
   ```bash
   tool contacts --list
   ```
   **Always** validate the target contact before initiating a call or message:
   ```bash
   tool contacts --validate "User2 Surname" --action call
   ```
   If validation fails, stop and ask the user.

## Standard Viewport

**1920×1080** — fixed by the browser launch flags. All coordinates
are page pixels, not screen pixels.
- Center of viewport: (960, 540)
- The browser tool enforces this automatically
- If your action seems to hit the wrong place, recapture and re-scan

## Iteration Structure

Each iteration follows four steps. Do not skip any step.

### Step 1 — Perceive (mandatory at start of every iteration)

```bash
tool capture -o captures/iter_NN.png
# read the PNG with the read tool
tool map --scan                       # all interactive elements with boxes
```

If you need to find a specific element, prefer a selector:
```bash
tool map --find "Sign in" --first
```

Log: `tool audit --event perceive --detail "iteration N"`

### Step 2 — Decide

Analyze the screenshot and element list. Determine:
- Where am I? (URL from `tool browser --check`, visible page state)
- What is visible?
- What is the next single action?

Possible decisions:
- Click a UI element → `tool click --x X --y Y` or `tool click --locator SEL`
- Type text → `tool type --text "..."`
- Scroll the view → `tool scroll --direction down --amount 3`
- Wait for loading → `sleep 2–5`, return to Step 1
- Speak in a call → `tool stream --speak "..."` (see av-virtual-devices skill)
- Listen for a reply in a call → poll `tool transcribe --get-latest` (see transcripts skill)
- Task complete → break out of the loop
- Unexpected state → load `error-recovery`

### Step 3 — Act

Execute the decided action. **Exactly one tool call per turn.**
Reason between calls. Never emit a sequence of `tool click; tool type; tool click`
as a "plan" — you don't yet know what you'll see after the first action.

### Step 4 — Observe

Wait after the action and recapture:
- Click on a button: 1 second
- New view opening: 2 seconds
- Call connecting: 3–5 seconds
- Page / view loading: 5+ seconds
- TTS injection: 2–5 seconds (depends on text length)

Return to Step 1.

## Termination Conditions

Stop the loop when any of the following is true:
- Goal achieved and confirmed on a fresh screenshot
- 30 iterations reached
- 5 consecutive iterations with no screen change detected
- Unrecoverable error after 3 recovery attempts
- User explicitly says stop

## Common Task Patterns

### Send a chat message

```bash
tool contacts --validate "User2 Surname" --action message
tool click --x 248 --y 314                              # click User2 in sidebar
tool click --locator '[data-tid="chat-header-msg-input"],div[contenteditable="true"]'
tool type --text "Hello!"
tool type --key enter
```

### Make an audio call

```bash
tool contacts --validate "User2 Surname" --action call
tool click --x 248 --y 314                              # click User2
tool click --locator '[data-tid="chat-call-audio-button"]'
sleep 5                                                  # wait for the call to connect
# verify the call is connected
tool map --selector '#call-duration-custom'             # should resolve to a timer
```

### Make a call and hold a conversation

After the call is connected, you need **two** things in parallel:
1. **TTS out**: `tool stream --speak "..."` (works on demand, no setup needed).
2. **Listen in**: kick off the system-capture once, then poll transcripts.

```bash
# 1. Start the system-capture inside the container (one time per session)
docker exec -d teams-agent bash -c '
  cd /app && nohup python3 tools/listener.py --capture-system \
    --sink-monitor virtual_mic.monitor \
    --vosk-model /data/vosk-models/vosk-model-en-us-0.22-lgraph \
    --vad-mode 2 > /logs/system_capture_container.log 2>&1 &'

# 2. Speak your opening line
tool stream --speak "Hello, can you hear me?"

# 3. Listen → think → respond loop (see .pi/skills/transcripts/SKILL.md for full)
LAST_FILE=$(tool transcribe --get-latest | jq -r .file)
while :; do
  sleep 2
  CUR=$(tool transcribe --get-latest)
  F=$(echo "$CUR" | jq -r .file)
  T=$(echo "$CUR" | jq -r .text)
  if [ "$F" != "$LAST_FILE" ] && [ -n "$T" ]; then
    # read $T, decide a real reply (not "got it")
    tool stream --speak "<your real reply>"
    sleep 8
    LAST_FILE=$(tool transcribe --get-latest | jq -r .file)
  fi
done
```

### Hang up

```bash
tool click --locator '#hangup-button'
docker exec teams-agent pkill -f 'listener.py --capture-system'  # stop capture
```

### Join a meeting (from calendar invite link)

```bash
tool browser --url '<https://teams.live.com/meet/...>'
sleep 3
tool click --locator 'button:has-text("Join now")'
```

### Mute / unmute microphone

```bash
tool type --shortcut "ctrl+shift+m"
```

## Audit Log

```bash
tool audit --event task_start --detail "Send message to User2 Surname"
# ... iteration loop ...
tool audit --event task_end --detail "completed" --iterations 7
```

## Hard rules

These are non-negotiable.

1. **One tool per turn.** Reason between calls.
2. **Always recapture** between actions. If you don't see a screenshot, you don't know what the page looks like.
3. **Prefer DOM selectors over coordinates.** Coordinates go stale; selectors don't.
4. **Never relaunch Chromium** yourself. The container's entrypoint owns the browser lifecycle.
5. **Never put credentials in your output.** Use `$TEAMS_EMAIL` / `$TEAMS_PASSWORD` and `tool login`.
6. **Cap iterations at 30.** If you haven't finished by then, stop and report partial progress.
7. **Every `tool` call should be auditable.** The audit log is `logs/audit.jsonl`. If the user asks "what did you do?", read that file.

## What I do NOT do

- ❌ Start or stop the container casually. The user owns `docker compose up/down`.
- ❌ Touch the bind-mounted `data/chromium-profile/`. That's the user's login state.
- ❌ Edit or delete transcript files (the user may want them for debugging).
- ❌ Run raw Python scripts when a `tool` command would do.
- ❌ Continue working after the user says stop.

## See also

- `.pi/skills/browser-interaction/SKILL.md` — the basic CDP tool layer
- `.pi/skills/transcripts/SKILL.md` — full conversational call loop
- `.pi/skills/av-virtual-devices/SKILL.md` — TTS injection mechanism
- `.pi/skills/contacts/SKILL.md` — the contacts allowlist
- `.pi/skills/error-recovery/SKILL.md` — what to do when stuck
