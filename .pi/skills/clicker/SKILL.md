---
name: clicker
description: "Simulates left/right mouse button clicks, double-clicks, and scroll wheel input at given X11 coordinates. Uses pynput xorg backend. Always use coordinates from button-mapper, never guess positions. Coordinate system: 1920x1080 (standard Teams viewport)."
---

# Clicker

## Coordinate System

All coordinates are relative to the standard 1920x1080 Teams viewport.
Center of viewport: (960, 540)
Top-left corner: (0, 0)
Bottom-right corner: (1920, 1080)

## Left click

    tool click --x 142 --y 87

## Right click

    tool click --x 142 --y 87 --button right

## Double click

    tool click --x 142 --y 87 --double

## Scroll

    tool click --x 500 --y 400 --scroll down --amount 3
    tool click --x 500 --y 400 --scroll up --amount 5

## Move only (no click)

    tool click --x 960 --y 540 --move-only

## Output

    { "status": "ok", "action": "click_left", "x": 142, "y": 87, "timestamp": "..." }

## Notes

- Cursor moves to target position before clicking (100ms stabilization delay)
- Standard viewport is 1920x1080 (set by browser tool)
- After every click, take a new screenshot before deciding the next action

## Audit Log

    tool audit --tool clicker --params '{"x": 142, "y": 87, "button": "left"}'
