---
name: teams-agent-loop
description: Main agent loop for controlling MS Teams web UI. Executes any task
  (call, message, join meeting, receive call) through an iterative
  perceive→decide→act→observe cycle. Load this skill for all Teams tasks.
---

# Teams Agent Loop

## Pre-flight Checks

Before starting the task loop, run the following in order:

1. Verify Teams browser is running in the network namespace.
2. Start network capture for this session.
3. Load the approved contacts list.

Use: /skill:network-capture, /skill:contacts

## Iteration Structure

Each iteration follows four steps. Do not skip any step.

### Step 1 – Perceive (mandatory at start of every iteration)

Run in sequence:
- screen-capture tool → get current screenshot
- ui-parser tool → get JSON list of UI elements
- button-mapper tool → get {label: [x,y]} coordinate map

Log this step using: /skill:audit-logger (event: "perceive")

### Step 2 – Decide

Analyze the screenshot visually and the element list.
Determine: Where am I in Teams? What is visible? What is the next action toward the goal?

Possible decisions:
- Click a UI element → use /skill:clicker
- Type text → use /skill:keyboard-input
- Scroll the view → use /skill:clicker (scroll mode)
- Wait for loading → sleep 2–5s, return to Step 1
- Task complete → stop loop
- Unexpected state → use /skill:error-recovery

### Step 3 – Act

Execute the decided action. Log it: /skill:audit-logger (event: "act")
Use coordinates from button-mapper output only. Never guess coordinates.

### Step 4 – Observe

Wait the appropriate delay after the action:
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

**Send a message**: Search → select contact → click message field → type → Enter

**Make a voice call**: Search contact → open profile → click phone/call icon

**Receive incoming call**: Detect green accept button on incoming call banner → click

**Join a meeting**: Open Calendar tab → find meeting → click Join

**Mute/unmute microphone**: Ctrl+Shift+M shortcut (works in active call)
