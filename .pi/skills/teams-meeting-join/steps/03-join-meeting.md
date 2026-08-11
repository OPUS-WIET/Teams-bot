# Step 3: Navigate to Meeting Prejoin Page

## Goal

Navigate to the meeting's prejoin page and verify the prejoin UI is fully
rendered before proceeding to audio preparation.

## Procedure

### 3.1. Navigate to the meeting URL

Use the meeting link from Step 2 (or the direct URL pattern):

```bash
source env.bash
tool browser --url "https://teams.live.com/meet/<MEETING_ID>"
```

Example:
```bash
tool browser --url "https://teams.live.com/meet/9357230157240?p=lYjJ6075KSXiDECOym"
```

Teams will redirect through an intermediate launcher page:
```
https://teams.live.com/dl/launcher/launcher.html?url=%2F_%23%2Fmeet%2F9357230157240...
```

### 3.2. Wait for the prejoin page to render

The prejoin page takes 3–8 seconds to load after navigation. Wait and
then capture:

```bash
sleep 6
tool capture -o captures/prejoin_check.png
```

### 3.3. Verify the prejoin UI is ready

```bash
tool map --scan 2>&1 | grep -E '"label"' | grep -E 'Computer audio|Join now|Cancel'
```

You should see ALL THREE of these:
- `Computer audio` — audio input selector (should be pre-selected)
- `Join now` — the button to enter the meeting
- `Cancel` — to back out

If only some are visible, the page is still loading:
```bash
sleep 5
tool map --scan 2>&1 | grep -E '"label"' | grep -E 'Computer audio|Join now|Cancel'
```

### 3.4. Verify the init script is NOT yet installed

Check that this is a fresh prejoin (no audio injector running yet):

```python
import sys; sys.path.insert(0, 'tools')
from _cdp import connect

with connect() as (pw, browser, ctx, page):
    r = page.evaluate('''() => {
        return {
            hasSpeak: typeof window.__teamsSpeak,
            hasPeers: typeof window.__teamsPeerConnections,
            peerLen: window.__teamsPeerConnections
                ? Object.keys(window.__teamsPeerConnections).length
                : -1,
        };
    }''')
    print(r)
```

Expected result: `hasSpeak: 'undefined'` (init script not yet installed).
If `hasSpeak: 'function'` → the init script is already installed (from a
previous step) — that's fine, but proceed immediately to Step 4.

### 3.5. Get the Join button coordinates

```bash
tool map --scan 2>&1 | python3 -c "
import sys, json
data = json.load(sys.stdin)
for el in data['elements']:
    if el.get('label') == 'Join now':
        print(json.dumps(el))
"
```

Typical Join button:
```json
{
  "label": "Join now",
  "role": "button",
  "tag": "button",
  "x": 1381,
  "y": 756,
  "center": [1429, 772],
  "selector": "#prejoin-join-button"
}
```

Note these coordinates — you will click them AFTER Step 4.

## ⚠️ Do NOT proceed to Step 4 yet

Before doing `--prepare --no-reload`, make sure:
1. The prejoin UI is fully visible (all three buttons present)
2. You have the Join button coordinates ready
3. You have a clear plan: `--prepare --no-reload` → immediately click Join

## Common Issues

| Symptom | Fix |
|---|---|
| Teams redirects to main page | Wait longer; the launcher redirect takes time |
| Only "Cancel" visible | Page still loading; `sleep 5` and re-scan |
| "Join now" not in expected location | Re-scan with `tool map --scan` and find it |
| Already past prejoin (in main Teams) | Navigate to meeting URL again |

## Next Step

Proceed immediately to [Step 4: Audio Prepare](./04-audio-prepare.md) —
this is the most critical step.
