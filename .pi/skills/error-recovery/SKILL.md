---
name: error-recovery
description: "Handles unexpected screen states, Teams errors, stuck UI, popups, and lack of progress in the agent loop. Load when no progress after 3 iterations or when an unexpected screen state is detected."
---

# Error Recovery

## Step 1 – Always re-perceive first

Take a fresh screenshot and parse UI elements before deciding how to recover.
Do not rely on cached element maps when in error recovery mode.

    tool capture --teams -o /tmp/screen.png
    tool parse -i /tmp/screen.png

## Common Scenarios

### Error popup or modal dialog

Find and click the close/dismiss button:

    tool map -e '/tmp/elements.json' --find "close"
    # Click the found coordinates

Search for: `close`, `ok`, `dismiss`, `cancel`, `got it`

### Teams window is covered or minimized

Raise the window using wmctrl or xdotool:

    wmctrl -a "Microsoft Teams"
    # or
    xdotool search --name "Teams" windowactivate

Wait 1 second, then re-capture:

    tool capture --teams -o /tmp/screen.png

### Typed text did not appear in input field

The field lost focus. Click the field again, then re-type:

    tool click --x <field_x> --y <field_y>
    tool type --text "desired text"

### Call connection stalled (spinning indicator visible)

Wait 10 seconds. If still spinning, hang up:

    tool type --shortcut "ctrl+shift+h"

Then retry the call.

### No screen change for 5 consecutive iterations

Report the blocked state:

    BLOCKED: No UI progress after 5 iterations.
    Current screen: [describe what is visible]
    Last 5 actions: [list actions]
    Recommendation: [suggest next step for the operator]

### Teams crashed or blank window

Check if the browser process is alive:

    ip netns exec teams-ns pgrep -af "teams"

If dead: restart browser in namespace:

    netns tool browser --url https://teams.microsoft.com

## Limits

- Maximum 3 recovery attempts for the same error condition
- After 3 failed recoveries: stop the loop and report to operator
- Never restart Teams automatically without operator confirmation
- Never navigate away from Teams to another site

## Coordinate System

All coordinates are relative to 1920x1080 viewport:
- x: 0-1920
- y: 0-1080

## Audit Log

    tool audit --tool error-recovery --params '{"scenario": "popup", "action": "clicked_dismiss"}' --status ok
