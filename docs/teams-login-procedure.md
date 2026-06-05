# Teams Login Procedure - Reproduction Guide

**Date:** 2026-06-04  
**Status:** Verified Working  
**Final URL:** https://teams.live.com/v2/  
**Final Title:** Chat | Microsoft Teams

---

## Overview

This document provides step-by-step instructions to log into Microsoft Teams using browser automation via Docker container. The procedure uses the `tool browser` command which enforces 1920x1080 viewport for consistent coordinates.

---

## Prerequisites

- Docker container `teams-agent` running
- Xvfb virtual display at `DISPLAY=:99`
- Network namespace `teams-ns` created
- Browser tool installed (`tools/browser.py`)
- Project directory mounted at `/app` in container

---

## Quick Start

```bash
# 1. Attach to container
docker exec -it teams-agent bash

# 2. Source environment
source env.bash

# 3. Launch browser in isolated namespace
netns tool browser --url https://teams.live.com/v2/

# 4. Run login automation
python3 /app/tools/login_teams.py
```

---

## Browser Tool

**Command:** `netns tool browser --url <URL>`

This command:
- Launches browser in isolated namespace (`teams-ns`)
- Enforces 1920x1080 viewport (fixed window size)
- Sets correct window position (0, 0)
- Adds sandbox flags for containerized environments

---

## Login Steps

### Step 1: Launch Browser
```bash
netns tool browser --url https://teams.live.com/v2/
```

### Step 2: Accept Cookies (if prompted)
```python
await page.click('button:has-text("Accept")', timeout=2000)
```

### Step 3: Click Sign In
```python
await page.get_by_text("Sign in").first.click()
```

### Step 4: Enter Email
```python
# Email comes from $TEAMS_EMAIL (env var). Never hardcode.
await page.fill('#usernameEntry', os.environ['TEAMS_EMAIL'])
```

### Step 5: Click Next
```python
await page.get_by_text("Next").click()
```

### Step 6: Click "Use your password"
```python
await page.get_by_text("Use your password").click()
```

### Step 7: Enter Password
```python
# Password comes from $TEAMS_PASSWORD (env var). Never hardcode.
await page.fill('input[type="password"]', os.environ['TEAMS_PASSWORD'])
```

### Step 8: Submit
```python
await page.click('button[type="submit"]')
```

### Step 9: Handle "Stay signed in?"
```python
await page.get_by_text("Yes").click()
```

---

## Key Coordinates (1920x1080 viewport)

| Element | X | Y |
|---------|---|---|
| Sign in button | 1824 | 24 |
| Email input | 789 | 491 |
| Next button | 780 | 596 |
| Password input | 789 | 513 |

---

## Element Selectors

| Element | Selector |
|---------|----------|
| Email input | `#usernameEntry` |
| Password input | `input[type="password"]` |
| Sign in button | `button:has-text("Sign in")` |
| Next button | `button:has-text("Next")` |
| Use password link | `get_by_text("Use your password")` |
| Submit button | `button[type="submit"]` |
| Yes button | `get_by_text("Yes")` |

---

## Tools Used

### Capture Tool
```bash
tool capture --teams -o /tmp/screen.png
```

### Click Tool
```bash
tool click --x 780 --y 596
```

### Parse UI Tool
```bash
tool parse -i /tmp/screen.png --mode omniparser
```

---

## Troubleshooting

| Issue | Solution |
|-------|----------|
| "Use your password" not found | Wait 3-5 seconds after Next |
| Password input not appearing | Click text link directly |
| "Sign in" not found | Check URL, page may have redirected |
| Browser not capturing | Ensure DISPLAY=:99 is set |

---

## Project Structure

```
/app/
├── tools/
│   ├── browser.py        # Browser launcher (1920x1080)
│   ├── capture.py        # Screenshot capture
│   ├── click.py          # Mouse click simulation
│   ├── map_buttons.py   # Coordinate mapping
│   ├── login_teams.py    # Login automation
│   └── ...
├── captures/            # Screenshot output
├── logs/               # Log files
└── config/            # Configuration
```

---

**End of Document**
