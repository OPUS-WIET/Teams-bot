#!/usr/bin/env python3
"""Click simulation tool using pynput."""

import argparse
import json
import sys
import time

try:
    from pynput import mouse
except ImportError:
    print("ERROR: pynput not installed. Run: pip install pynput", file=sys.stderr)
    sys.exit(1)


controller = mouse.Controller()


def click(x, y, button="left", double=False):
    """Perform a click at the specified coordinates."""
    # Move to position
    controller.position = (x, y)
    time.sleep(0.1)  # Stabilization delay
    
    # Determine button
    btn = mouse.Button.left if button == "left" else mouse.Button.right
    
    if double:
        controller.click(mouse.Button.left, 2)
    else:
        controller.click(btn, 1)
    
    return {"status": "ok", "action": f"click_{button}", "x": x, "y": y, "timestamp": time.time()}


def scroll(x, y, direction="down", amount=3):
    """Scroll at the specified position."""
    controller.position = (x, y)
    time.sleep(0.1)
    
    dx = 0
    dy = -amount * 100 if direction == "down" else amount * 100
    
    for _ in range(amount):
        controller.scroll(dx, dy)
        time.sleep(0.05)
    
    return {"status": "ok", "action": f"scroll_{direction}", "x": x, "y": y, "amount": amount}


def move(x, y):
    """Move cursor to position without clicking."""
    controller.position = (x, y)
    return {"status": "ok", "action": "move", "x": x, "y": y}


def main():
    parser = argparse.ArgumentParser(description="Simulate mouse clicks and scrolls")
    parser.add_argument("--x", type=int, required=True, help="X coordinate")
    parser.add_argument("--y", type=int, required=True, help="Y coordinate")
    parser.add_argument("--button", choices=["left", "right"], default="left", help="Mouse button")
    parser.add_argument("--double", action="store_true", help="Double-click")
    parser.add_argument("--scroll", choices=["up", "down"], help="Scroll direction")
    parser.add_argument("--amount", type=int, default=3, help="Scroll amount")
    parser.add_argument("--move-only", action="store_true", help="Only move cursor, no click")
    
    args = parser.parse_args()
    
    try:
        if args.move_only:
            result = move(args.x, args.y)
        elif args.scroll:
            result = scroll(args.x, args.y, args.scroll, args.amount)
        else:
            result = click(args.x, args.y, args.button, args.double)
        
        print(json.dumps(result))
        sys.exit(0)
    except Exception as e:
        error_result = {"status": "error", "error": str(e)}
        print(json.dumps(error_result), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()