---
name: browser-interaction
description: "How to drive the running Microsoft Teams browser via the `tool` CLI and the Chrome DevTools Protocol (CDP). Load this skill FIRST when the user asks you to do anything in a browser. Covers the 4-step perceive/reason/act/observe loop, the 1920x1080 viewport contract, the tool layer, the DOM-first approach, and a complete worked example of logging into Teams."
---

# Browser Interaction Protocol

## 30-second TL;DR

- The browser runs in a Docker container. Tools talk to it over **CDP**.
- You drive it with `tool <cmd> [args]` — never with `python3`, never with `pynput`, never with X11.
- **One tool per turn, then reason.** The next tool call depends on what the previous one revealed.
- You "see" via `tool capture` (PNG of the active page). You "act" via `tool click` / `tool type` / `tool scroll` / `tool map` / `tool browser --url X`.
- Coordinates are **page pixels in a fixed 1920×1080 viewport**, not screen pixels.
- **Prefer DOM selectors over coordinates.** `tool click --locator 'a:has-text("Sign in")'` is more robust than `tool click --x 960 --y 540`.
- When in doubt: capture again, then decide.

---

## 1. Pre-flight: verify the browser is reachable

Before you do anything else, confirm the browser is alive:

```bash
# CDP responds, browser version
tool browser --check

# Should return: {"status":"ok", "browser":"Chrome/131...", ...}
```

If it returns an error, **stop**. Don't try to relaunch the browser — the entrypoint in the container manages that. Tell the user the browser is unreachable and ask them to check `docker compose ps`.

Sanity check what's on the page right now:

```bash
tool browser --check                  # url, title
tool capture -o captures/peek.png     # screenshot
tool map --scan                       # all interactive elements
```

**Note about VNC.** The same Chromium is reachable from a human
mouse and keyboard via VNC / noVNC — the `USE_X_DISPLAY=1` default
(Phase 2 of `docs/vnc-physical-operations.md`) makes the browser
render into Xvfb and exposes:

- `http://localhost:6080/vnc.html?autoconnect=1&resize=scale` (noVNC web viewer)
- `vnc://localhost:5900` (native VNC client)

When a human is connected via VNC **and** you are also issuing
`tool click`/`tool type`, the two input methods can race. Either
coordinate with the user or stick to one channel at a time.

---

## 2. The tool layer (cheat sheet)

All tools live in `./tools/` and are dispatched by `env.bash`. Run from the project root after `source env.bash`.

| Tool | What it does | Output |
|---|---|---|
| `tool browser --url X` | Navigate the active page to X | `{action:"navigate", url, title}` |
| `tool browser --list-pages` | List all open tabs | `{pages: [...]}` |
| `tool browser --check` | Verify CDP + return version | `{cdp_url, browser, ...}` |
| `tool capture` | Screenshot the active page (1920×1080 PNG) | `path` to PNG |
| `tool capture --base64` | Same, but prints base64 to stdout | string |
| `tool click --x X --y Y` | Click at page-pixel coordinates | `{action:"click", x, y}` |
| `tool click --locator SEL` | Click the center of a DOM element | `{action:"click_locator", selector}` |
| `tool type --text "..."` | Type into the focused field | `{action:"type", text_length}` |
| `tool type --key enter` | Press a special key | `{action:"press_key", key}` |
| `tool type --shortcut "ctrl+shift+m"` | Send a chord | `{action:"shortcut", ...}` |
| `tool scroll --direction down --amount 3` | Wheel events | `{action:"scroll", total_dy}` |
| `tool scroll --selector H1` | Scroll element into view | `{action:"scroll_into_view"}` |
| `tool map --scan` | List every interactive element with label + box | `{elements: [...]}` |
| `tool map --find "Sign in" --first` | Fuzzy-find one element by label | `{match: {label, coords}}` |
| `tool map --selector 'input[type="password"]'` | Resolve a CSS selector to a box | `{x, y, box}` |
| `tool net --start --session NAME` | Start a tshark capture in the container | `{pcap_file, pid}` |
| `tool net --status` | List active captures | `{captures:[...]}` |
| `tool net --stop --session NAME` | Stop a capture | `{action:"stop"}` |
| `tool contacts --list` | Show the allowlist | table |
| `tool contacts --validate NAME --action call` | Check if an action is allowed | `{allowed:bool, reason}` |
| `tool audit --event NAME --detail "..."` | Append to the JSONL audit log | (silent) |
| `tool login` | Drive the Teams login flow (uses env creds) | screenshots + JSON |

Every tool prints a JSON object to stdout and exits. **Parse the JSON.** If `status != "ok"`, treat it as an error and decide what to do next.

---

## 3. The 4-step loop (this is the core of the skill)

```
   ┌────────────────────────────────────────────┐
   │  Pi (you, the LLM) is in the middle of a   │
   │  task. You have: the goal, the history,    │
   │  the last screenshot, the audit log.       │
   └─────────────────────┬──────────────────────┘
                         ▼
   ┌────────────────────────────────────────────┐
   │  1. OBSERVE  — get a fresh screenshot     │
   │     tool capture --prefix iter_NN          │
   │     then `read` the PNG to attach to ctx   │
   └─────────────────────┬──────────────────────┘
                         ▼
   ┌────────────────────────────────────────────┐
   │  2. REASON  — in your own context, no     │
   │  tool call. Decide: where am I? what is   │
   │  visible? what's the next single action?  │
   └─────────────────────┬──────────────────────┘
                         ▼
   ┌────────────────────────────────────────────┐
   │  3. ACT  — exactly ONE tool call.         │
   │     Prefer a selector. Coordinates as     │
   │     last resort.                          │
   └─────────────────────┬──────────────────────┘
                         ▼
   ┌────────────────────────────────────────────┐
   │  4. OBSERVE again — capture, compare to   │
   │  the previous one. Did the page change?   │
   │  Is the goal closer? Loop to step 2.      │
   └────────────────────────────────────────────┘
```

**The discipline:** between any two tool calls there is a reasoning step in your own context. You do not emit a sequence of `tool click; tool type; tool click` as a "plan" — you don't yet know what you'll see after the first action.

**The 5-second pause:** after a click or navigation, wait ~1–5 seconds (depending on what you did) before capturing again. The page needs to render. Use `sleep 2` between iterations when in doubt.

---

## 4. Coordinate system & viewport (read this before clicking)

- **Viewport is fixed at 1920×1080.** Every coordinate is in **page pixels** (not screen pixels), measured from the top-left of the page.
- The browser may have scrollbars or chrome (URL bar, tabs), but **those don't count.** Coordinates are in the page's own coordinate space.
- Valid x: 0..1919, valid y: 0..1079. Coordinates outside that range are clamped with a warning in the tool's output.
- **Headless means the page is always "focused"** — no need to click into a window first.
- If you find yourself clicking the same place twice with no effect, **you probably picked the wrong selector**, not the wrong pixel. Recapture and re-scan.

---

## 5. DOM-first, not coordinate-first

For every click, in this order of preference:

1. **CSS selector** — `tool click --locator 'button:has-text("Sign in")'`
2. **Text match** — `tool click --locator 'a:has-text("Learn more")'`
3. **Aria / role** — `tool click --locator '[aria-label="Close"]'`
4. **Then** — `tool map --find "label" --first` to get the box, then click by coordinates
5. **Last resort** — raw x/y from a previous scan

Why: Teams updates its DOM regularly. A coordinate that worked yesterday hits a different button today. Selectors are stable.

When the DOM is overwhelming (long chat thread, calendar grid), use `tool map --find "label" --first` to fuzzy-match a label against the visible interactive elements. The threshold default is 60; lower it to 40 if you need broader matches.

---

## 6. State management

| Persists across your session | Persists across `docker compose restart` | Does not persist |
|---|---|---|
| Browser tabs (URLs you navigated to) | Chromium profile (login cookies!) | In-progress form text |
| JavaScript state in the page | Service workers, IndexedDB | Hover state, focus, scroll position |
| Cookies, localStorage (in profile) | Bookmarks | Modal dialogs (they may not) |

**Big implication:** after a container restart, the user is **still signed in** (cookies are in `data/chromium-profile/`). You don't need to log in again. If `tool browser --check` shows a login page, the cookies got cleared (or the profile directory was wiped).

---

## 7. Common operations — cookbook

### Click a button
```bash
# Best: by selector
tool click --locator 'button:has-text("Join now")'

# OK: by fuzzy label match
tool map --find "Join" --first
# returns: {match: {center: [960, 800]}}
tool click --x 960 --y 800
```

### Fill a text field
```bash
# 1. Click the field (so focus is in it)
tool click --locator '#usernameEntry'
# 2. Type — character by character
tool type --text "user@example.com"
# For long text use --method clipboard (slower but no char drops)
# For special keys: --key enter, --key escape, etc.
```

### Handle a popup
```bash
# Popups usually have a single Accept/Close button.
# Look at the most recent screenshot, identify the button,
# then click by locator or by the coordinates from `tool map --scan`.
tool click --locator 'button:has-text("Accept all")'
```

### Scroll to find an element
```bash
# If the element isn't in the viewport, scroll the page down.
tool scroll --direction down --amount 5
tool capture -o captures/iter_NN.png
# Or scroll a specific element into view:
tool scroll --selector 'h2:has-text("Today")' --into-view
```

### Wait for a long page load
```bash
# After clicking a nav item or submitting a form, just sleep + recapture.
sleep 5
tool capture -o captures/iter_NN.png
```

### Start a network capture (for WebRTC / debugging)
```bash
tool net --start --session my_session
# ... do your work ...
tool net --status                  # confirm it's running
# ... do more work ...
tool net --stop --session my_session
# pcap is at captures/my_session.pcap, world-readable
```

### Open a new tab
```bash
tool browser --new-url https://teams.microsoft.com
# Switch back to the original tab:
tool browser --list-pages
tool browser --url https://example.com   # navigates the FIRST (active) page
```

### Handle "Stay signed in?" / consent dialogs
These are common right after login. The script `tool login` handles them automatically, but if you encounter one outside the login flow, look for buttons labeled "Yes", "Accept", "Allow", or similar — they're usually the only buttons in the modal.

---

## 7b. Speaking in a Teams Call

When asked to speak, send audio, or respond in a Teams call, you MUST prepare the audio injector first — **BEFORE starting the call**.

```bash
# Step 1: Prepare the audio injector (BEFORE the call — this reloads the page!)
tool stream --prepare

# Step 2: Start the call via Teams UI
tool click --locator '[data-tid="chat-call-audio-button"]'
sleep 3

# Step 3: Verify call is active (status shows "In a call")
tool map --scan 2>&1 | grep "In a call"

# Step 4: Speak your message
tool stream --speak "Hello, this is a message for you."
```

**⚠️ Critical: `--prepare` reloads the page, which DISCONNECTS any active call.**

Correct order:
1. `stream --prepare` (while NOT in a call)
2. Start the call
3. `stream --speak`

Wrong order (will break the call):
1. Start the call
2. `stream --prepare` → page reloads → call drops ❌
3. Restart the call
4. `stream --speak`

**If you already ran `--prepare` and lost a call:** restart the call first, then speak.

**If you get `js_error: no audio senders found`:**
- You ran `--prepare` AFTER starting the call. The reload killed the peer connections.
- Re-start the call, then `stream --speak` will work (the tracker from the previous `--prepare` is still installed).

**If the browser restarts:** re-run `--prepare` before the next call.

## 8. Failure modes — what to do

| Symptom | Likely cause | Fix |
|---|---|---|
| `tool browser --check` returns error | Container not running or CDP down | Tell the user; don't relaunch |
| Click does nothing | Page is in a transition | `sleep 2`, capture, re-scan |
| Element not found in scan | Below the fold, or behind a modal | Scroll, or close the modal first |
| Coordinates click the wrong thing | DOM updated, box moved | Re-scan, use a selector |
| `tool map --find` returns nothing | Label is in a different language or hidden | Look at the screenshot directly |
| 5 iterations, no screen change | Stuck on a loading spinner, or no progress | Stop, load `error-recovery` skill, ask user |
| Password field won't accept text | Focus is elsewhere | Click the field first, then type |
| `Could not find password` after login | Microsoft switched to OAuth code flow | Click "Use your password" link first |
| 2FA prompt appears | Account has 2FA enabled | Stop; ask the user to handle it manually |

When you stop due to "no progress for 5 iterations", do not just retry. Diagnose: look at the screenshot, compare to the previous one, look at the URL, look at the audit log, then choose a different strategy (or load the `error-recovery` skill).

---

## 9. The hard rules

These are non-negotiable.

1. **One tool per turn.** Reason between calls. Do not emit a sequence of `tool click; tool type; tool click` and call it a plan.
2. **Always re-capture between actions.** If you don't see a screenshot, you don't know what the page looks like.
3. **Never guess coordinates.** Use a selector, or scan-and-pick. Coordinates from a previous scan may be stale.
4. **Never write a Python script to do the work.** Use `tool <cmd>`. If you need a one-off helper, ask the user.
5. **Never re-launch the browser.** The container's entrypoint owns the browser lifecycle.
6. **If a tool returns `status: "error"`, surface it.** Don't paper over it. Read the `error` field, decide.
7. **If you're about to act on something you haven't seen, stop.** Capture first.
8. **If you need to log in, use `tool login` with env-supplied creds.** Never put credentials in your output or in any file.
9. **Cap iterations at 30.** If you haven't finished by then, stop and report partial progress to the user.
10. **Every tool call should be auditable.** The audit log is `logs/audit.jsonl`. If the user asks "what did you do?", you can read this file.

---

## 10. A complete worked example: log into Teams

The user says: *"Log in to Microsoft Teams."*

You do:

```bash
# 1. Pre-flight
tool browser --check
# → {"status":"ok", ...}

# 2. Navigate to the public landing
tool browser --url https://teams.live.com/v2/
sleep 3

# 3. Capture
tool capture -o captures/login_01.png
# You see: a "Sign in" link in the top right.

# 4. Map the page to find it precisely
tool map --find "Sign in" --first
# → {match: {center: [1890, 24]}}

# 5. Click
tool click --x 1890 --y 24
sleep 3

# 6. Recapture; you see the email pre-filled (form remembered)
tool capture -o captures/login_02.png
# You see: "Get a code to sign in" with two buttons.
# The current MS flow puts the email there with a Send code or
# "Use your password" link. Click "Use your password".

# 7. Find that link
tool map --find "Use your password" --first
# → {match: {center: [960, 585]}}

# 8. Click
tool click --x 960 --y 585
sleep 2

# 9. Now you're on the password page. Click the password field,
#    then type. The password comes from $TEAMS_PASSWORD (env).
#    NEVER hardcode it; NEVER echo it to your output.
tool click --locator 'input[type="password"]'
TEAMS_PASSWORD='...' tool type --text "$TEAMS_PASSWORD"
# Or if you must:
#   tool type --text "•••••••••••••"   # just type the dots, the
#   shell already has the env var.
sleep 1

# 10. Find the "Next" button
tool map --find "Next" --first
# → {match: {center: [960, 536]}}
tool click --x 960 --y 536
sleep 5

# 11. "Stay signed in?" prompt — click Yes
tool capture -o captures/login_05.png
tool map --find "Yes" --first
tool click --x 960 --y 618
sleep 8

# 12. Verify you're in
tool capture -o captures/login_final.png
tool browser --check
# → url: https://teams.live.com/v2/, title: "Chat | Microsoft Teams"
# The avatar in the top-right has the user's initials.

# 13. Audit
tool audit --event task_end --detail "logged in to teams" --iterations 12
```

You reply to the user: *"Logged in. The Teams web app is loaded with the Chat tab active; one pending contact request visible."*

---

## 11. Loading other skills

This skill covers the basics. Load these in addition when relevant:

| When | Load |
|---|---|
| Any Teams task at all | `teams-agent-loop` (the 4-step loop, termination conditions) |
| Taking a screenshot | `screen-capture` (low-level details) |
| Need to click something | `clicker` (click variants: double, right, drag) |
| Type text or send a key | `keyboard-input` (key aliases, shortcuts) |
| Find an element | `button-mapper` (more detail on `--find` thresholds) |
| Need network traffic | `network-capture` (tshark + tshark filters) |
| Configuring fake A/V | `av-virtual-devices` (informational — you usually don't need to act) |
| About to call/message a contact | `contacts` (allowlist semantics) |
| Auditing an action | `audit-logger` (log format) |
| No progress for 3+ iterations | `error-recovery` (recovery strategies) |
| Joining a Teams meeting specifically | `teams-agent-loop` (has the meeting-join pattern) |

The skills are at `.pi/skills/<name>/SKILL.md`. Read them when relevant, not all at once.
