#!/usr/bin/env python3
"""Keyboard input simulation tool."""

import argparse
import json
import sys
import time
import subprocess

try:
    from pynput import keyboard
except ImportError:
    print("ERROR: pynput not installed. Run: pip install pynput", file=sys.stderr)
    sys.exit(1)


controller = keyboard.Controller()

# Key name to pynput.Key mapping
KEY_MAP = {
    "enter": keyboard.Key.enter,
    "tab": keyboard.Key.tab,
    "escape": keyboard.Key.esc,
    "backspace": keyboard.Key.backspace,
    "delete": keyboard.Key.delete,
    "space": keyboard.Key.space,
    "arrow_up": keyboard.Key.up,
    "arrow_down": keyboard.Key.down,
    "arrow_left": keyboard.Key.left,
    "arrow_right": keyboard.Key.right,
    "home": keyboard.Key.home,
    "end": keyboard.Key.end,
    "page_up": keyboard.Key.page_up,
    "page_down": keyboard.Key.page_down,
}


def type_text(text, method="keypress", interval=0.05):
    """Type text character by character or via clipboard."""
    if method == "clipboard":
        # Use xclip/xsel to copy to clipboard, then Ctrl+V
        try:
            subprocess.run(["xclip", "-selection", "clipboard", "-i"],
                         input=text.encode(), check=True)
            with controller.pressed(keyboard.Key.ctrl):
                controller.press("v")
                controller.release("v")
        except Exception:
            # Fallback to keypress
            method = "keypress"
    
    if method == "keypress":
        for char in text:
            if char.isupper():
                with controller.pressed(keyboard.Key.shift):
                    controller.type(char)
            elif char == " ":
                controller.press(keyboard.Key.space)
                controller.release(keyboard.Key.space)
            else:
                controller.type(char)
            time.sleep(interval)
    
    return {"status": "ok", "method": method, "text_length": len(text)}


def send_key(key_name, repeat=1):
    """Send a special key."""
    if key_name not in KEY_MAP:
        return {"status": "error", "error": f"Unknown key: {key_name}"}
    
    key = KEY_MAP[key_name]
    for _ in range(repeat):
        controller.press(key)
        controller.release(key)
        time.sleep(0.05)
    
    return {"status": "ok", "key": key_name, "repeat": repeat}


def send_shortcut(shortcut_str):
    """Send a keyboard shortcut (e.g., 'ctrl+shift+m')."""
    parts = shortcut_str.lower().split("+")
    keys = []
    
    modifiers = {"ctrl": keyboard.Key.ctrl, "shift": keyboard.Key.shift,
                 "alt": keyboard.Key.alt, "cmd": keyboard.Key.cmd}
    
    for part in parts:
        if part in modifiers:
            keys.append(modifiers[part])
        elif part in KEY_MAP:
            keys.append(KEY_MAP[part])
        else:
            keys.append(part)
    
    # Press modifiers
    with controller.pressed(*keys[:-1]):
        controller.press(keys[-1])
        controller.release(keys[-1])
    
    return {"status": "ok", "shortcut": shortcut_str}


def clear_and_type(text, interval=0.05):
    """Clear field then type new text."""
    # Ctrl+A to select all
    with controller.pressed(keyboard.Key.ctrl):
        controller.press("a")
        controller.release("a")
    time.sleep(0.1)
    
    # Delete
    controller.press(keyboard.Key.backspace)
    controller.release(keyboard.Key.backspace)
    time.sleep(0.1)
    
    # Type new text
    type_text(text, method="keypress", interval=interval)
    
    return {"status": "ok", "action": "clear_and_type", "text_length": len(text)}


def main():
    parser = argparse.ArgumentParser(description="Simulate keyboard input")
    parser.add_argument("--text", "-t", help="Text to type")
    parser.add_argument("--method", choices=["keypress", "clipboard"], default="keypress", help="Typing method")
    parser.add_argument("--key", help="Special key to send (enter, tab, escape, etc.)")
    parser.add_argument("--shortcut", help="Keyboard shortcut (e.g., ctrl+shift+m)")
    parser.add_argument("--repeat", type=int, default=1, help="Number of times to repeat key")
    parser.add_argument("--clear-first", action="store_true", help="Clear field before typing")
    parser.add_argument("--interval", type=float, default=0.05, help="Interval between characters (seconds)")
    
    args = parser.parse_args()
    
    try:
        if args.text:
            if args.clear_first:
                result = clear_and_type(args.text, args.interval)
            else:
                result = type_text(args.text, args.method, args.interval)
        elif args.key:
            result = send_key(args.key, args.repeat)
        elif args.shortcut:
            result = send_shortcut(args.shortcut)
        else:
            result = {"status": "error", "error": "No action specified"}
        
        print(json.dumps(result))
        sys.exit(0 if result.get("status") == "ok" else 1)
    except Exception as e:
        error_result = {"status": "error", "error": str(e)}
        print(json.dumps(error_result), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()