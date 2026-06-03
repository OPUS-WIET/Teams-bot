#!/usr/bin/env python3
"""Scroll utility for the Teams interface."""

import argparse
import json
import sys
import time

try:
    from pynput import mouse
except ImportError:
    print("ERROR: pynput not installed. Run: pip install pynput", file=sys.stderr)
    sys.exit(1)


def scroll_at_position(x, y, direction="down", amount=3, step_size=100):
    """Scroll at a specific position."""
    controller = mouse.Controller()
    controller.position = (x, y)
    time.sleep(0.1)
    
    dy = -step_size if direction == "down" else step_size
    
    for _ in range(amount):
        controller.scroll(0, dy)
        time.sleep(0.05)
    
    return {
        "status": "ok",
        "action": f"scroll_{direction}",
        "x": x,
        "y": y,
        "amount": amount,
        "total_distance": amount * step_size
    }


def scroll_window(direction="down", amount=5):
    """Scroll the active window."""
    controller = mouse.Controller()
    
    dy = -300 if direction == "down" else 300
    
    for _ in range(amount):
        controller.scroll(0, dy)
        time.sleep(0.1)
    
    return {"status": "ok", "action": f"scroll_{direction}", "amount": amount}


def main():
    parser = argparse.ArgumentParser(description="Scroll the Teams interface")
    parser.add_argument("--x", type=int, help="X coordinate to scroll at")
    parser.add_argument("--y", type=int, help="Y coordinate to scroll at")
    parser.add_argument("--direction", choices=["up", "down"], default="down", help="Scroll direction")
    parser.add_argument("--amount", type=int, default=3, help="Number of scroll steps")
    parser.add_argument("--step-size", type=int, default=100, help="Size of each scroll step")
    
    args = parser.parse_args()
    
    try:
        if args.x is not None and args.y is not None:
            result = scroll_at_position(args.x, args.y, args.direction, args.amount, args.step_size)
        else:
            result = scroll_window(args.direction, args.amount)
        
        print(json.dumps(result))
        sys.exit(0)
    except Exception as e:
        print(json.dumps({"status": "error", "error": str(e)}), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()