---
name: clicker
description: Simulates left/right mouse button clicks, double-clicks, and
  scroll wheel input at given X11 coordinates. Uses pynput xorg backend.
  Always use coordinates from button-mapper, never guess positions.
---

# Clicker

## Left click

    python tools/click.py --x 142 --y 87

## Right click

    python tools/click.py --x 142 --y 87 --button right

## Double click

    python tools/click.py --x 142 --y 87 --double

## Scroll

    python tools/click.py --x 500 --y 400 --scroll down --amount 3
    python tools/click.py --x 500 --y 400 --scroll up --amount 5

## Output

    { "status": "ok", "action": "click_left", "x": 142, "y": 87, "timestamp": "..." }

## Notes

- Cursor moves to target position before clicking (100ms stabilization delay)
- Verify screen resolution first: xdpyinfo | grep dimensions
- After every click, take a new screenshot before deciding the next action

## Audit Log

After each click:

    python tools/audit_logger.py --tool clicker --params '{"x": 142, "y": 87, "button": "left"}'
