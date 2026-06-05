#!/usr/bin/env python3
"""Keyboard input via CDP.

Acts on the active page. Plain text is typed character-by-character with a
configurable interval. Special keys use Playwright's key names. Shortcuts
use the same syntax as before: "ctrl+shift+m".
"""

from __future__ import annotations

import argparse

from _cdp import (
    connect,
    err,
    ok,
    page_url,
    print_result,
)

# Mapping from our short names to Playwright's key names.
KEY_ALIASES: dict[str, str] = {
    "enter": "Enter", "return": "Enter",
    "tab": "Tab",
    "escape": "Escape", "esc": "Escape",
    "backspace": "Backspace",
    "delete": "Delete", "del": "Delete",
    "space": " ",
    "up": "ArrowUp", "down": "ArrowDown", "left": "ArrowLeft", "right": "ArrowRight",
    "home": "Home", "end": "End",
    "page_up": "PageUp", "page_down": "PageDown",
    "f1": "F1", "f2": "F2", "f3": "F3", "f4": "F4", "f5": "F5",
    "f6": "F6", "f7": "F7", "f8": "F8", "f9": "F9", "f10": "F10",
    "f11": "F11", "f12": "F12",
}


def _parse_shortcut(spec: str) -> tuple[list[str], str]:
    """Parse 'ctrl+shift+m' into (['Control', 'Shift'], 'm')."""
    parts = [p.strip().lower() for p in spec.split("+") if p.strip()]
    if not parts:
        raise ValueError("empty shortcut")
    mods: list[str] = []
    key = ""
    for p in parts:
        if p in ("ctrl", "control"):
            mods.append("Control")
        elif p == "shift":
            mods.append("Shift")
        elif p in ("alt", "option"):
            mods.append("Alt")
        elif p in ("cmd", "meta", "super"):
            mods.append("Meta")
        else:
            key = KEY_ALIASES.get(p, p)
    if not key:
        raise ValueError("shortcut has no non-modifier key")
    return mods, key


def main() -> None:
    p = argparse.ArgumentParser(description="Keyboard input via CDP")
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("-t", "--text", help="Text to type")
    g.add_argument("--key", help="Special key (enter, tab, escape, arrow_up, ...)")
    g.add_argument("--shortcut", help="Shortcut like 'ctrl+shift+m'")
    g.add_argument("--locator", help="CSS selector / text=...; focus then type")
    p.add_argument("--interval", type=float, default=0.0,
                   help="Seconds between keystrokes (default 0 = instant)")
    p.add_argument("--clear-first", action="store_true",
                   help="Ctrl+A then Delete before typing")
    p.add_argument("--press-enter", action="store_true",
                   help="Press Enter after typing text")
    p.add_argument("--repeat", type=int, default=1,
                   help="Repeat the key N times")
    args = p.parse_args()

    with connect() as (_pw, _browser, _ctx, page):
        try:
            if args.locator:
                loc = page.locator(args.locator)
                if loc.count() == 0:
                    print_result(err(f"locator '{args.locator}' matched 0 elements"))
                loc.first.focus()

            if args.clear_first:
                page.keyboard.press("Control+a")
                page.keyboard.press("Delete")

            if args.text is not None:
                if args.interval > 0:
                    page.keyboard.type(args.text, delay=int(args.interval * 1000))
                else:
                    page.keyboard.insert_text(args.text)
                if args.press_enter:
                    page.keyboard.press("Enter")
                print_result(ok(
                    action="type",
                    text_length=len(args.text),
                    locator=args.locator,
                    url=page_url(page),
                ))
                return

            if args.key:
                key = KEY_ALIASES.get(args.key.lower(), args.key)
                for _ in range(args.repeat):
                    page.keyboard.press(key)
                print_result(ok(
                    action="press_key",
                    key=key,
                    repeat=args.repeat,
                    url=page_url(page),
                ))
                return

            if args.shortcut:
                mods, key = _parse_shortcut(args.shortcut)
                # Playwright supports chords via keyboard.press("Control+Shift+M").
                chord = "+".join(mods + [key])
                page.keyboard.press(chord)
                print_result(ok(
                    action="shortcut",
                    shortcut=chord,
                    url=page_url(page),
                ))
                return

            print_result(err("no action specified"))
        except Exception as e:  # noqa: BLE001
            print_result(err(f"input failed: {e}"))


if __name__ == "__main__":
    main()
