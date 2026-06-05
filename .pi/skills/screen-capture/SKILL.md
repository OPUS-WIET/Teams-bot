---
name: screen-capture
description: "Captures the current screen state. Captures the Teams browser window at standard 1920x1080 viewport. Returns PNG file path or base64. Must run before every UI analysis step. Works on Linux with X11."
---

# Screen Capture

## Coordinate System

Standard viewport: 1920x1080 (fixed by browser tool)
Capture region: (0, 0) to (1920, 1080)

## Basic Usage

Capture Teams browser window (1920x1080):

    tool capture --teams -o /tmp/teams_screen.png

Full screen capture:

    tool capture -o /tmp/screen.png

With base64 output to stdout (for vision models):

    tool capture --teams --base64

Capture a specific region:

    tool capture --region 0,0,1920,1080 -o /tmp/screen.png

Show current viewport settings:

    tool capture --viewport

## Prerequisites

The DISPLAY variable must be set:

    echo $DISPLAY        # expected: :99 (Xvfb)
    export DISPLAY=:99   # set if empty

Because browser runs inside network namespace teams-ns but X11 sockets are
Unix domain sockets, they are unaffected by the network namespace.

## Display server compatibility

- X11 (Xorg): fully supported via mss, works on all distros
- Wayland with Xwayland: set DISPLAY=:0 and use Xwayland compatibility layer
- Pure Wayland: not supported. Install xwayland or switch to X11 session.

To check display server:

    echo $XDG_SESSION_TYPE    # outputs "x11" or "wayland"

## Output Format

- File path: absolute path printed to stdout (e.g. /tmp/teams_screen.png)
- Base64: raw base64 string (PNG), no data URI prefix
- On error: message on stderr, non-zero exit code

## Notes

- Use --teams flag to capture Teams browser at 1920x1080
- The browser tool enforces 1920x1080 window size automatically
- Always capture fresh screenshot; never reuse stale captures

## Audit Log

    tool audit --tool capture --params '{"output": "/tmp/teams_screen.png", "teams": true}'
