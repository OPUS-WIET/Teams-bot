---
name: screen-capture
description: Captures the current screen state or a specific window/region.
  Returns a PNG file path or base64-encoded image. Must be run before every
  UI analysis step. Works on any Linux distribution with X11 or Xwayland.
---

# Screen Capture

## Basic Usage

Full screen capture (saves to /tmp/teams_screen.png):

    python tools/capture.py

With base64 output to stdout (for passing to vision models):

    python tools/capture.py --base64

Capture a region (left, top, width, height in pixels):

    python tools/capture.py --region x,y,width,height

Capture only the Teams browser window:

    python tools/capture.py --window chrome

or:

    python tools/capture.py --window msedge

## Prerequisites

The DISPLAY variable must be set:

    echo $DISPLAY        # expected: :0
    export DISPLAY=:0    # set if empty

Because Chrome runs inside network namespace teams-ns, its X11 window is
still accessible on :0 (X11 sockets are Unix domain sockets, unaffected
by the network namespace).

## Display server compatibility

- X11 (Xorg): fully supported via mss, works on all distros
- Wayland with Xwayland: launch Chrome with --ozone-platform=x11 and set
  DISPLAY=:0 to use the Xwayland compatibility layer
- Pure Wayland (no Xwayland): not supported; install xwayland package or
  switch session to X11

To check which display server is running:

    echo $XDG_SESSION_TYPE    # outputs "x11" or "wayland"

If wayland, force X11 mode for the browser:

    export GDK_BACKEND=x11
    export DISPLAY=:0

## Output Format

- File path: absolute path printed to stdout (e.g. /tmp/teams_screen.png)
- Base64: raw base64 string (PNG), no data URI prefix
- On error: message on stderr, non-zero exit code

## Audit Log

    python tools/audit_logger.py --tool screen-capture --params '{"output": "/tmp/teams_screen.png"}'
