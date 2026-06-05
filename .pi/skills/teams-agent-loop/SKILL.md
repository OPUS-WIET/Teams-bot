---
name: teams-agent-loop
description: "Main agent loop for controlling MS Teams web UI. Executes any task (call, message, join meeting) through an iterative perceive-decide-act-observe cycle. Load this skill for all Teams tasks. Uses 1920x1080 viewport."
---

# Teams Agent Loop

## Pre-flight Checks

Before starting the task loop, run in order:

1. Verify network namespace exists:
   ```
   ip netns list | grep teams-ns
   ```

2. Start network capture (on host):
   ```
   sudo ./setup/setup_isolated_namespaces.sh capture
   ```

3. Launch Teams browser:
   ```
   netns tool browser --url https://teams.microsoft.com
   ```

4. Load approved contacts:
   ```
   tool contacts --list
   ```

## Standard Viewport

**1920x1080** - All coordinates are relative to this fixed viewport.
- Browser tool enforces this automatically
- Center of viewport: (960, 540)
- Always verify with `tool capture --viewport`

## Iteration Structure

Each iteration follows four steps. Do not skip any step.

### Step 1 – Perceive (mandatory at start of every iteration)

    tool capture --teams -o /tmp/screen.png
    tool parse -i /tmp/screen.png
    tool map -e '/tmp/elements.json'  # Build coordinate map

Log: `tool audit --event perceive --detail "iteration N"`

### Step 2 – Decide

Analyze the screenshot and element list.
Determine: Where am I? What is visible? What is the next action?

Possible decisions:
- Click a UI element → `tool click --x <cx> --y <cy>`
- Type text → `tool type --text "..."`
- Scroll the view → `tool scroll --x 960 --y 540 --direction down`
- Wait for loading → sleep 2–5s, return to Step 1
- Task complete → stop loop
- Unexpected state → use /skill:error-recovery

### Step 3 – Act

Execute the decided action using coordinates from button-mapper only.
Never guess coordinates.

### Step 4 – Observe

Wait after the action:
- Button click: 1 second
- New view opening: 2 seconds
- Call connecting: 3 seconds
- Page/view loading: 5 seconds

Return to Step 1.

## Termination Conditions

Stop the loop when any of the following is true:
- Goal achieved and confirmed on a fresh screenshot
- 30 iterations reached
- 5 consecutive iterations with no screen change detected
- Unrecoverable error after 3 recovery attempts

## Common Task Patterns

### Send a message
```
tool contacts --validate "Jan Kowalski" --action message
tool capture --teams -o /tmp/screen.png
tool parse -i /tmp/screen.png
tool map -e '/tmp/elements.json' --find "new message"
tool click --x <cx> --y <cy>
tool type --text "Hello!"
tool type --key enter
```

### Make a voice call
```
tool contacts --validate "Jan Kowalski" --action call
tool capture --teams -o /tmp/screen.png
tool parse -i /tmp/screen.png
tool map -e '/tmp/elements.json' --find "call"
tool click --x <cx> --y <cy>
```

### Join a meeting
```
tool capture --teams -o /tmp/screen.png
tool parse -i /tmp/screen.png
tool map -e '/tmp/elements.json' --find "calendar"
tool click --x <cx> --y <cy>
# Find meeting and click Join
tool map -e '/tmp/elements.json' --find "join"
tool click --x <cx> --y <cy>
```

### Mute/unmute microphone
```
tool type --shortcut "ctrl+shift+m"
```

## Workflow Diagram

```
┌─────────────────┐
│ 1. Capture      │ tool capture --teams
└────────┬────────┘
         ▼
┌─────────────────┐
│ 2. Parse UI     │ tool parse -i /tmp/screen.png
└────────┬────────┘
         ▼
┌─────────────────┐
│ 3. Map buttons  │ tool map -e '/tmp/elements.json'
└────────┬────────┘
         ▼
┌─────────────────┐
│ 4. Decide       │ Analyze → Plan next action
└────────┬────────┘
         ▼
┌─────────────────┐
│ 5. Act          │ tool click / tool type
└────────┬────────┘
         ▼
┌─────────────────┐
│ 6. Observe      │ Wait, then return to 1
└─────────────────┘
```

## Audit Log

    tool audit --event task_start --detail "Send message to Jan Kowalski"
    # ... iteration loop ...
    tool audit --event task_end --detail "completed" --iterations 7
