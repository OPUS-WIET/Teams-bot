---
name: keyboard-input
description: "Types text into the active input field by simulating keystrokes. Supports plain text, special keys (Enter, Tab, Escape), keyboard shortcuts (Ctrl+Shift+M), and clipboard-based paste for long content."
---

# Keyboard Input

## Type text

    tool type --text "Hello, I have a question"

Types character by character with 50ms interval.

## Fast paste via clipboard

    tool type --text "long text..." --method clipboard

Copies to clipboard and sends Ctrl+V. Faster but may have issues with
special characters in some input fields.

## Send a special key

    tool type --key enter
    tool type --key escape
    tool type --key backspace --repeat 5

Supported keys: enter, tab, escape, backspace, delete, space,
arrow_up, arrow_down, arrow_left, arrow_right, home, end,
page_up, page_down.

## Send a keyboard shortcut

    tool type --shortcut "ctrl+a"
    tool type --shortcut "ctrl+shift+m"

Teams shortcuts:
- Ctrl+Shift+M  mute/unmute microphone
- Ctrl+Shift+O  toggle camera
- Ctrl+Shift+H  hang up
- Ctrl+E        open search

## Clear field before typing

    tool type --text "new text" --clear-first

Sends Ctrl+A then Delete before typing.

## Notes

- Always click the target input field first (tool click), then type
- Use --clear-first for search boxes to remove previous query
- After pressing Enter, wait 1–3 seconds and take a new screenshot

## Workflow

    tool click --x 500 --y 200     # Click input field
    tool type --text "Hello"       # Type text
    tool type --key enter          # Submit

## Audit Log

    tool audit --tool type --params '{"text": "Hello", "method": "keypress"}'
