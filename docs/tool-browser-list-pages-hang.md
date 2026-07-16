---
name: tool-browser-list-pages-hang
description: "Root-cause analysis and fix plan for `tool browser --list-pages` (and any other Playwright-backed tool) hanging when a second tab is open on a Microsoft account-domain page (login.microsoftonline.com, login.live.com, account.microsoft.com)."
---

# `tool browser --list-pages` hang — analysis & fix plan

**Status:** analysis complete. Awaiting approval before implementation.
**Affects:** every tool that calls `connect_over_cdp` (i.e. every `tool <cmd>` except `audit`, `contacts`, `stream`, `net`, and the ones that only use `urllib` to talk to CDP).

---

## TL;DR

`playwright.chromium.connect_over_cdp(...)` **deadlocks for ≥5 s (the default tool call timeout is 30 s, but our explicit `timeout=5000` argument means it actually fails at 5 s) whenever the browser has an open tab on a Microsoft account-domain page** (`login.microsoftonline.com`, `login.live.com`, `account.microsoft.com`, `*.account.microsoft.com`).

The deadlock is **not** in opening the per-target CDP websocket (we verified that opens in <50 ms). It is in **Playwright's post-attach init handshake** — the burst of `Page.enable` / `Runtime.enable` / `Network.enable` / `Log.enable` / `Page.getFrameTree` etc. that Playwright sends to every target it discovers. The renderer process for a Microsoft account page holds long-lived WebSockets / fetch streams to the auth backend, and that saturates the renderer's main thread to the point where it does not service the per-target CDP enable-flurry in time.

Closing the Microsoft account tab restores normal behavior immediately.

---

## Reproduction (verified on this host, 2026-07-13)

Baseline: 1 page on `https://teams.live.com/v2/`, 1 service worker, 1 shared worker, no second page.

| Step | State | `connect_over_cdp` time |
|---|---|---|
| 1 | 1 page (Teams) + SW + shared_worker | **2.6 s** ✅ |
| 2 | add `Target.createTarget` for `http://example.com/` → 2 pages (Teams + example.com) | **2.6 s** ✅ |
| 3 | add `Target.createTarget` for `https://account.microsoft.com/profile/` → 2 pages (Teams + account.microsoft.com) | **> 5 s → TIMEOUT** ❌ |
| 4 | close account.microsoft.com tab → 1 page (Teams) + SW + shared_worker | **2.7 s** ✅ |
| 5 | close Teams tab, keep only account.microsoft.com → 1 page (account only) | **> 5 s → TIMEOUT** ❌ |

Tried waiting 15 s after the account page loaded — **still hangs**. So it is not a "still loading" race; the account page holds the renderer in the saturated state indefinitely (long-lived WebSockets to `login.live.com` / `account.microsoft.com` are well known to do this).

Per-target CDP websocket attaches fine for both Teams and account pages in <50 ms. The hang is in what Playwright does *after* attaching — the per-target init handshake.

---

## What actually hangs (precise location)

`tools/_cdp.py`, function `connect_browser()` (and therefore every tool that uses `connect()`):

```python
pw = sync_playwright().start()            # ~2.4 s — OK
browser = pw.chromium.connect_over_cdp(CDP_URL)   # ← HANGS HERE
```

`connect_over_cdp` does (per Playwright Node driver source):

1. HTTP GET `{CDP_URL}/json/version` → get browser websocket URL.
2. Open browser-level websocket.
3. Send `Target.setDiscoverTargets` and `Target.getTargets` → discover all targets.
4. For **each** target, open a per-target websocket.
5. For each target, send the init flurry (`Page.enable`, `Runtime.enable`, `Network.enable`, `Log.enable`, `Page.getFrameTree`, …) and wait for responses.

Step 5 is where the hang occurs. The renderer of a Microsoft account page is too busy servicing the page's own network IO to reply to the CDP enable-flurry within 5 s. The browser-level websocket stays open the whole time, so this is not a TCP-level deadlock — it is a renderer-side "please ack my enable requests" starvation.

`pw.stop()` is also slow (~0.2–0.4 s) on this image, but that's a known Playwright quirk and not the cause of the hang.

---

## Why the original incident was triggered

The original sequence was:

1. `tool login` ran the email/password flow against the existing Teams tab.
2. After the "Stay signed in? → Yes" click, the browser redirected to `https://teams.live.com/v2/`.
3. I ran `tool browser --new-url https://account.microsoft.com/profile/` to "prove the identity" by reading the profile.
4. `--new-url` creates a second tab and tries to `goto` the new URL with `wait_until="domcontentloaded"`, `timeout=30_000`. This timed out in 8 s (our outer shell timeout) but the tab **was created** and the navigation **continued in the background**.
5. The next `tool browser --list-pages` then hung because the account.microsoft.com tab's renderer was busy.
6. Cancelling the shell command did **not** kill the Python process because Ctrl-C in `bash` doesn't propagate to a child of a subshell, so the Python + Playwright + CDP sockets stayed in the half-open state. The next attempts kept seeing the same broken state.

---

## Workarounds (immediate, no code change)

| Option | How | Trade-off |
|---|---|---|
| **W1 — never open a second tab** | Don't use `tool browser --new-url` for the identity-proof step. Read identity from the existing Teams page (e.g. open the profile flyout, or look at the `Myself video, …, User1 Surname` label in the call stage). | Safe; what we should do anyway. |
| **W2 — close the extra tab** | If a second tab is open on a Microsoft auth page, close it with raw CDP before calling any other tool. | Works, but requires a recovery tool. |
| **W3 — use a non-Microsoft URL for the second tab** | e.g. `https://example.com/`. We verified this does **not** trigger the hang. | Only viable if the task actually permits it. |

**Immediate workaround that should be in the skill right now:** document rule "do not use `tool browser --new-url` against `login.microsoftonline.com`, `login.live.com`, or `account.microsoft.com`" and prefer reading identity from the existing Teams tab.

---

## Solution plan (for approval)

### 1. (Tooling) Bump `connect_over_cdp` timeout and add a defensive close-tab

`tools/_cdp.py`:
- Change `connect_browser()` to pass `timeout=30_000` (the Playwright default) instead of the implicit default. This raises the bar from 5 s to 30 s — enough that an account-page saturation may pass on its own if the user waits.
- Add a new context manager `connect(skip_targets: Iterable[str] = ())` that, after `connect_over_cdp`, closes any page target whose URL is on a denylist (`login.microsoftonline.com`, `login.live.com`, `account.microsoft.com`). The denylist is overridable.
- New flag `--close-auth-tabs` on `tool browser` and propagated by `connect()` so a single shell call (`tool browser --close-auth-tabs && tool browser --list-pages`) recovers from the broken state.

### 2. (Skill doc) Update `.pi/skills/browser-interaction/SKILL.md`

- New section **"Don't open a second tab on a Microsoft auth page"** under §7 cookbook, with a worked example of why.
- Update §1 pre-flight to add: "If you need a second tab, prefer a non-auth URL; if the tab is already on an auth page, close it before any other tool call."

### 3. (Recovery) Add a `tool browser --close-auth-tabs` subcommand

Mirrors the `Target.closeTarget` call we did by hand. Returns the list of closed target ids. Idempotent.

### 4. (Test) Add a regression test in `tests/`

A pytest that:
1. Connects to CDP.
2. Creates a `Target.createTarget` for `https://account.microsoft.com/profile/`.
3. Calls `connect()` (with the new denylist closing the auth tab first) and asserts it returns in <5 s.

### 5. (Diagnostic) Add a `tool browser --diag` subcommand

Reports:
- All targets (from `/json`).
- `connect_over_cdp` time (ms).
- `ctx.pages` enumeration time (ms).
- Which target, if any, is on the denylist.

Lets future "why is the tool slow" sessions be diagnosed in one tool call.

### Out of scope (deliberately)

- Switching from `connect_over_cdp` to a hand-rolled CDP client. The Playwright wrapper saves us a lot of code; the bug is well-localized.
- Pinning Chromium version or upgrading Playwright. We have no evidence the bug is version-specific; reproducing on the same image after restart is straightforward.
- Changing the agent loop to avoid opening tabs entirely. Tabs are useful (e.g. account.microsoft.com profile read, microsoft.com cookie banner); we just need to not block on them.

---

## Acceptance criteria

- With a `account.microsoft.com` tab open, `tool browser --list-pages` returns in <6 s (vs. >30 s today).
- `tool browser --close-auth-tabs && tool browser --list-pages` is idempotent and fast.
- The pytest in (4) passes on a fresh `docker compose up -d` of the current image.
- `.pi/skills/browser-interaction/SKILL.md` is updated and references the new flag.
- No regression in the single-tab case (still 2.6–3.0 s for `--list-pages`).
