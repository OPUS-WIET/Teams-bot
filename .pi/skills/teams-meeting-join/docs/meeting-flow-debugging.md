# Meeting Flow Debugging Guide

## Full Debugging Table

| Symptom | Root Cause | Fix |
|---|---|---|
| `tool browser --check` returns error | Container not running or CDP down | `docker compose ps` — verify the teams-agent container is up |
| Browser redirects to login page | Cookies cleared or profile wiped | User must re-authenticate manually or via `tool login` |
| `tool stream --prepare` says "no audio senders found" | Already in a call when running prepare | Leave the call first, rejoin with correct sequence |
| `--prepare --no-reload` doesn't install script | The prejoin page timed out and redirected | Navigate back to meeting URL (Step 3) |
| Join button not found after 10s | Prejoin page still loading or redirected | `sleep 5`, re-scan. Check if page redirected to main Teams |
| Click on Join does nothing | Page is in a transition state | `sleep 3`, re-scan, click again |
| Call connects but no participants | Meeting not started yet, or wrong link | Verify meeting URL; check if organizer started the meeting |
| `no audio senders found` after clicking Join | Init script not installed before RTCPeerConnection created | **No recovery except leaving and rejoining** — must use `--prepare --no-reload` before clicking Join |
| `senders_replaced: 0` on --speak | Same as above | Leave and rejoin with correct sequence |
| Transcripts showing only "the" | Listener not capturing remote audio | Verify `parec` + `listener.py` are running inside container |
| Same transcript file every poll | No new utterance; still listening | Continue polling; party may be silent |
| TTS echo loop (replying to own voice) | LAST_FILE not updated after speaking | Update LAST_FILE to newest transcript after every `tool stream --speak` |
| Response not heard by other party | Audio not injected into correct peer connection | Verify `senders_replaced: 1` in stream output |
| Meeting description empty in DOM | Details panel not open or wrong tab | Click the meeting entry, ensure "Details" tab is selected |
| Meeting link not found in DOM | "Copy invite" button not clicked | Click Copy invite and read the link from the clipboard or button href |
| `page.evaluate()` returns stale content | Teams renders content asynchronously | Wait 3s after opening details, then re-run |
| Call ended unexpectedly mid-conversation | Remote party hung up | Stop the loop; check `#call-duration-custom` is gone |

## The --prepare --no-reload Decision Tree

```
Are you on the meeting prejoin page?
├── NO → Navigate to meeting URL (Step 3)
│         └── Then: Are prejoin buttons visible?
│               ├── NO → Wait 5s, re-scan
│               └── YES → Proceed
└── YES → Run: tool stream --prepare --no-reload
              └── Init script installed
                  └── IMMEDIATELY click Join now
                      └── Did call connect?
                          ├── YES → Step 5: Conversational Loop
                          └── NO → Verify Join was clicked; check prejoin still visible
```

## RTCPeerConnection Timeline (Why Timing Matters)

```
PREJOIN PAGE LOADED
       │
       │  (you run --prepare --no-reload)
       ▼
INIT SCRIPT INSTALLED on prejoin page
       │
       │  (you click "Join now")
       ▼
TEAMS CALLS new RTCPeerConnection()
       │
       │  ← The init script intercepts this call
       │
       ▼
Real RTCPeerConnection CREATED
Wrapper stores reference in window.__teamsPeerConnections
       │
       ▼
MICROPHONE TRACK ADDED TO CONNECTION
       │
       │  Now: tool stream --speak will work
       │
       ▼
CALL UI RENDERS (In a call status, Leave button, etc.)
```

If the init script is installed AFTER step 3, `__teamsPeerConnections`
is empty — the script missed the moment the connections were created.

## Verifying the Init Script at Each Stage

```python
import sys; sys.path.insert(0, 'tools')
from _cdp import connect

with connect() as (pw, browser, ctx, page):
    r = page.evaluate('''() => {
        return {
            url: window.location.href,
            speakFn: typeof window.__teamsSpeak,
            peersObj: typeof window.__teamsPeerConnections,
            peerLen: window.__teamsPeerConnections
                ? Object.keys(window.__teamsPeerConnections).length
                : -1,
            audioInjector: typeof window.__teamsAudioInjectorInstalled,
        };
    }''')
    print(json.dumps(r, indent=2))
```

| Stage | Expected `speakFn` | Expected `peerLen` |
|---|---|---|
| Main Teams page | `'function'` or `'undefined'` | -1 or 0 |
| Prejoin page (before prepare) | `'undefined'` | -1 |
| Prejoin page (after prepare --no-reload) | `'function'` | 0 |
| In the call (after clicking Join) | `'function'` | ≥ 1 |
| In the call (working audio) | `'function'` | ≥ 1 with senders |

## Why `tool browser --list-pages` Matters

The CDP Playwright connection attaches to ONE page at a time.
If the page you're connected to isn't the meeting page, commands like
`tool map --scan` show the wrong UI.

Always verify:
```bash
tool browser --list-pages
```
Expected: one page with title containing "Meeting join" or "Class meeting 1".

If the title is the main Teams page instead, the CDP connection switched
away from the meeting page. Navigate back:
```bash
tool browser --url "https://teams.live.com/meet/<ID>"
```

## The One Absolute Rule

**`--prepare --no-reload` must be the last tool call before clicking
Join on the prejoin page.**

If ANY tool call happens between `--prepare --no-reload` and clicking
Join — including `tool capture`, `tool map --scan`, or even `tool browser --check` — the page state may have changed and the init script may not be on the same page as the click target. Keep it simple: prepare → click → wait → verify.
