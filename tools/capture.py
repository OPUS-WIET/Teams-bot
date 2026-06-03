#!/usr/bin/env python3
"""Screen capture tool for Teams AI Agent."""

import argparse
import sys
import os

try:
    import mss
except ImportError:
    print("ERROR: mss not installed. Run: pip install mss", file=sys.stderr)
    sys.exit(1)


def capture_fullscreen(output_path="/tmp/teams_screen.png", display=":0"):
    """Capture the full screen."""
    os.environ["DISPLAY"] = display
    with mss.mss() as sct:
        monitor = sct.monitors[0]  # Full screen
        sct.shot(output=output_path)
    return output_path


def capture_window(output_path="/tmp/teams_screen.png", window_name=None):
    """Capture a specific window by name."""
    try:
        import subprocess
        result = subprocess.run(
            ["xdotool", "search", "--name", window_name or "Microsoft Teams"],
            capture_output=True, text=True
        )
        if result.stdout.strip():
            wid = result.stdout.strip().split()[0]
            subprocess.run(["xdotool", "windowfocus", wid], check=True)
            with mss.mss() as sct:
                sct.shot(output=output_path)
            return output_path
    except Exception:
        pass
    
    # Fallback to full screen
    return capture_fullscreen(output_path)


def capture_region(output_path="/tmp/teams_screen.png", region=None, display=":0"):
    """Capture a specific region (left, top, width, height)."""
    if region is None:
        return capture_fullscreen(output_path, display)
    
    os.environ["DISPLAY"] = display
    left, top, width, height = region
    
    with mss.mss() as sct:
        monitor = {"left": left, "top": top, "width": width, "height": height}
        sct.shot(mon=monitor, output=output_path)
    
    return output_path


def capture_base64(output_path="/tmp/teams_screen.png", display=":0"):
    """Capture and return base64-encoded image."""
    path = capture_fullscreen(output_path, display)
    with open(path, "rb") as f:
        import base64
        return base64.b64encode(f.read()).decode()


def main():
    parser = argparse.ArgumentParser(description="Capture screenshots of the Teams UI")
    parser.add_argument("--output", "-o", default="/tmp/teams_screen.png", help="Output file path")
    parser.add_argument("--base64", action="store_true", help="Print base64-encoded image to stdout")
    parser.add_argument("--region", help="Region as x,y,width,height (e.g., 0,0,1920,1080)")
    parser.add_argument("--window", help="Window name to capture (e.g., chrome, msedge)")
    parser.add_argument("--display", default=os.environ.get("DISPLAY", ":0"), help="X display (default: :0)")
    
    args = parser.parse_args()
    
    region = None
    if args.region:
        parts = args.region.split(",")
        region = [int(p.strip()) for p in parts]
    
    try:
        if args.window:
            path = capture_window(args.output, args.window)
        elif region:
            path = capture_region(args.output, region, args.display)
        else:
            path = capture_fullscreen(args.output, args.display)
        
        if args.base64:
            print(capture_base64(path, args.display))
        else:
            print(path)
        
        sys.exit(0)
    except Exception as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()