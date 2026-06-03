---
name: keyboard-input
description: Types text into the active input field by simulating keystrokes.
  Supports plain text, special keys (Enter, Tab, Escape), keyboard shortcuts
  (Ctrl+Shift+M), and clipboard-based paste for long content.
---

# Keyboard Input

## Type text

    python tools/type_text.py --text "Hello, I have a question"

Types character by character with 50ms interval.

## Fast paste via clipboard

    python tools/type_text.py --text "long text..." --method clipboard

Copies to clipboard and sends Ctrl+V. Faster but may have issues with
special characters in some input fields.

## Send a special key

    python tools/type_text.py --key enter
    python tools/type_text.py --key escape
    python tools/type_text.py --key backspace --repeat 5

Supported keys: enter, tab, escape, backspace, delete, space,
arrow_up, arrow_down, arrow_left, arrow_right, home, end,
page_up, page_down, f1–f12

## Send a keyboard shortcut

    python tools/type_text.py --shortcut "ctrl+a"
    python tools/type_text.py --shortcut "ctrl+shift+m"

Teams shortcuts:
- Ctrl+Shift+M  mute/unmute microphone
- Ctrl+Shift+O  toggle camera
- Ctrl+Shift+H  hang up
- Ctrl+E        open search

## Clear field before typing

    python tools/type_text.py --text "new text" --clear-first

Sends Ctrl+A then Delete before typing.

## Notes

- Always click the target input field first (/skill:clicker), then type
- Use --clear-first for search boxes to remove previous query
- After pressing Enter, wait 1–3 seconds and take a new screenshot

## Audit Log

    python tools/audit_logger.py --tool keyboard-input --params '{"text": "Hello", "method": "keypress"}'
