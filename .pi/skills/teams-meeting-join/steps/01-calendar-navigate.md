# Step 1: Navigate to Calendar

## Goal

Locate the target meeting in the Calendar and open its details panel.

## Prerequisites

- Browser is logged in to Teams
- Meeting is scheduled and visible in Calendar (today or a visible date range)

## Procedure

### 1. Check current page state

```bash
source env.bash
tool browser --check
tool map --scan
```

If already on Calendar, skip to Step 1.2.

### 1.2. Click Calendar in the left nav rail

```bash
# Use the selector from map --scan
tool click --locator '#ef56c0de-36fc-4ef8-b417-3d82ba9d073c'
# Or by coordinates if selector is null:
# tool click --x 34 --y 246
sleep 3
tool capture -o captures/calendar_view.png
```

The Calendar icon is at position (34, 246) — center of the left nav rail
where the Calendar button lives (y ≈ 224–268, x = 0–68).

### 1.3. Find the target meeting

Scan the calendar grid for the meeting entry. Meetings show as calendar
event blocks with a Teams camera icon. Look for the title:

```bash
tool map --scan 2>&1 | grep -E '"label"' | grep -i "meeting"
```

Typical meeting element:
```json
{
  "label": "Class meeting 1, Tuesday, August 11, 2026 5:30 AM to 6:30 AM, organized by User2 Surname, Press Shift+F10 for more optio",
  "role": "group",
  "tag": "div",
  "x": 475,
  "y": 318,
  "center": [645, 358]
}
```

If the meeting is not in the current view (wrong date):
- Click "Today" button to jump to today
- Or navigate the week/month view with the arrow buttons

### 1.4. Open the meeting details panel

Click the meeting entry (the group div or the "Expand meeting details" button):

```bash
# Click the meeting entry center
tool click --x <center_x> --y <center_y>

# Or click "Expand meeting details" if visible
tool map --find "Expand meeting details" --first
tool click --x <coords>
```

Wait for the details panel to slide in or update:

```bash
sleep 3
tool capture -o captures/meeting_details.png
```

## Expected Output

- Meeting details panel is open
- Visible: title, time, organizer, description (if available), meeting link
- "Join" button visible if meeting is live

## Common Issues

| Symptom | Fix |
|---|---|
| Calendar not in left nav | Browser may be at a different app; check URL |
| Meeting not in current date | Navigate to the correct date |
| Meeting entry not clickable | Try double-click, or use "Expand" button |
| Details panel not opening | Click the meeting row again, wait 3s |

## Next Step

Proceed to [Step 2: Extract Meeting Info via CDP](./02-extract-meeting-info.md)
