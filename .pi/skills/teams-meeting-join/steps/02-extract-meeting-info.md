# Step 2: Extract Meeting Info via CDP

## Goal

Read the meeting's title, description, organizer, time, and meeting link
before joining. Use CDP (page.evaluate) — do NOT try to read this from a
screenshot or from a map scan.

## Why CDP?

Teams renders meeting descriptions as plain text in the DOM, but they are
not always fully accessible via the map/scan tool (which only reads
interactive elements). The CDP `page.evaluate()` reads the full DOM text,
including static content like descriptions.

## Procedure

### 2.1. Verify the details panel is open

```bash
tool capture -o captures/meeting_panel.png
tool map --scan 2>&1 | grep -E '"label"' | grep -E 'Join|Accepted|Organizer|Copy invite'
```

You should see "Join", "Accepted", the organizer name, and "Copy invite"
or "Copy link".

### 2.2. Extract the full body text

Run this Python script via the CDP layer (or directly with `python3 -c`):

```python
import sys; sys.path.insert(0, 'tools')
from _cdp import connect

with connect() as (pw, browser, ctx, page):
    result = page.evaluate('''() => {
        const body = document.body.innerText;
        // Find meeting title/subject
        const idx = body.indexOf('Class meeting');  // adjust pattern as needed
        if (idx >= 0) {
            return body.substring(Math.max(0, idx - 50), idx + 1000);
        }
        // Fallback: search for common patterns
        const patterns = ['Discuss', 'Meeting', 'Subject'];
        for (const p of Patterns) {
            const i = body.indexOf(p);
            if (i >= 0) return body.substring(Math.max(0, i - 50), i + 1000);
        }
        return 'NOT FOUND: ' + body.substring(0, 500);
    }''')
    print(result)
```

### 2.3. Parse the key fields

Typical extracted content looks like:

```
Class meeting 1
Chat
Details
Join
Close
Accepted
Copy invite
Tracking
August 11, 2026 5:30 AM - 6:30 AM

Discuss this topics in english

User 1: Stoi za monolitem.
User 2: Stoi za podziałem na moduły.
```

Extract these fields:

| Field | How to find |
|---|---|
| **Title** | First line or text before time |
| **Time** | Pattern: `Month DD, YYYY HH:MM AM/PM - HH:MM AM/PM` |
| **Description** | Text after the time, before participant positions |
| **Organizer** | Text after "Organizer" label |
| **Meeting link** | From the `Copy invite` button href, or from `https://teams.live.com/meet/<ID>` |

### 2.4. Get the meeting link (for rejoining if needed)

```python
import sys; sys.path.insert(0, 'tools')
from _cdp import connect

with connect() as (pw, browser, ctx, page):
    result = page.evaluate('''() => {
        // Find the meeting join link
        const links = document.querySelectorAll('a[href*="teams.live.com/meet"]');
        if (links.length > 0) return links[0].href;
        // Fallback: find by text containing meet/
        const allLinks = document.querySelectorAll('a');
        for (const a of allLinks) {
            if (a.href.includes('meet/')) return a.href;
        }
        return null;
    }''')
    print('Meeting link:', result)
```

Store the meeting link — you will need it in Step 3.

### 2.5. Record the topic for conversation

The description contains the debate topic and each participant's stated
position. Note this carefully; it defines the conversation context.

Example:
- **Topic:** "Discuss this topics in english"
- **User 1:** "Stands behind the monolith"
- **User 2:** "Stands behind the division into modules"

## Expected Output

You should have:
- [ ] Meeting title
- [ ] Date and time
- [ ] Full description (topic + positions)
- [ ] Organizer name
- [ ] Meeting link (URL)

## Common Issues

| Symptom | Fix |
|---|---|
| `NOT FOUND` from page.evaluate | Page may not have the details panel open; re-click the meeting |
| Description empty | Try expanding "Details" tab in the meeting panel |
| Link not found | Click "Copy invite" or "Copy link" button and read its tooltip/link |
| Page.evaluate returns stale content | Wait 3s, re-run the extract |

## Next Step

Proceed to [Step 3: Navigate to Meeting Prejoin Page](./03-join-meeting.md)
