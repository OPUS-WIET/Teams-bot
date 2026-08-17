# Step 6: Leave the Meeting

## Goal

Exit the meeting gracefully — click the Leave button, verify the call has
ended, and log the session.

## Procedure

### 6.1. Find the Leave button

```bash
tool map --scan 2>&1 | grep -E '"label"' | grep -E 'Leave|Hangup'
```

Typical output:
```json
{
  "label": "Leave",
  "role": "button",
  "tag": "button",
  "x": 1846,
  "y": 94,
  "center": [1870, 118],
  "selector": "#hangup-button"
}
```

### 6.2. Click Leave

```bash
tool click --x 1870 --y 118
# Or by selector:
tool click --locator '#hangup-button'
```

### 6.3. Verify the call ended

```bash
sleep 3
tool map --scan 2>&1 | grep -E '"label"' | grep -E 'In a call|Available|Leave'
```

Expected: `Your profile, status Available` — no more "In a call" status,
no "Leave" button.

If still in the call:
```bash
# Try clicking again
sleep 2
tool click --x 1870 --y 118
sleep 3
tool map --scan 2>&1 | grep -E '"label"' | grep 'In a call'
```

If the Leave button has moved (Teams sometimes re-renders), re-scan:
```bash
tool map --scan 2>&1 | grep '"label"' | grep 'Leave'
```

### 6.4. Log the session

```bash
tool audit --event meeting_end --detail "Joined Class meeting 1, conducted spoken conversation about software architecture (monolith vs modular), exchanged 8 arguments with User2 Surname, left gracefully"
```

### 6.5. Capture final state (optional)

```bash
tool capture -o captures/after_meeting.png
```

## Session Complete

The meeting lifecycle is now complete:
- ✅ Joined via Calendar → meeting details
- ✅ Extracted description via CDP
- ✅ Joined with audio preparation (--prepare --no-reload)
- ✅ Conducted exchange-style spoken conversation
- ✅ Left gracefully
- ✅ Session logged

## Common Issues

| Symptom | Fix |
|---|---|
| Leave button not found | Re-scan; Teams may have re-rendered the toolbar |
| Click does nothing | Try double-click, or wait 3s and try again |
| Call persists after click | Click the Leave button again |
| Left nav shows "In a call" | The call may have moved to a background state; click Leave again |

## After the Meeting

You can now:
- Navigate to another app (Chat, Calendar, etc.)
- Join another meeting (start from Step 1)
- Check the transcripts for a full log of the conversation
