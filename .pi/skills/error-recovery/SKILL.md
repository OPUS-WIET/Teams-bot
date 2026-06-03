---
name: error-recovery
description: Handles unexpected screen states, Teams errors, stuck UI, popups,
  and lack of progress in the agent loop. Load when no progress after 3 iterations
  or when an unexpected screen state is detected.
---

# Error Recovery

## Step 1 – Always re-perceive first

Take a fresh screenshot and parse UI elements before deciding how to recover.
Do not rely on cached element maps when in error recovery mode.

## Common Scenarios

### Error popup or modal dialog

Find and click the close/dismiss button. Search button-mapper with:
"close", "ok", "dismiss", "cancel", "got it"

### Teams window is covered or minimized

Raise the window using wmctrl if available:

    wmctrl -a "Microsoft Teams"

If wmctrl is not installed, use xdotool as fallback:

    xdotool search --name "Microsoft Teams" windowactivate

Wait 1 second, then re-capture.

### Typed text did not appear in input field

The field lost focus. Click the field again, then re-type.

### Call connection stalled (spinning indicator visible)

Wait 10 seconds. If still spinning, hang up (Ctrl+Shift+H) and retry.

### No screen change for 5 consecutive iterations

Report the blocked state:

    BLOCKED: No UI progress after 5 iterations.
    Current screen: [describe what is visible]
    Last 5 actions: [list actions]
    Recommendation: [suggest next step for the operator]

### Teams crashed or blank window

Check if the browser process is alive (works on all distros):

    pgrep -af "teams.microsoft.com"

If dead: restart browser in namespace and re-run setup checks.

## Limits

- Maximum 3 recovery attempts for the same error condition
- After 3 failed recoveries: stop the loop and report to operator
- Never restart Teams automatically without operator confirmation
- Never navigate away from Teams to another site

## Audit Log

    python tools/audit_logger.py --tool error-recovery --params '{"scenario": "popup", "action": "clicked_dismiss"}' --status ok
