#!/usr/bin/env python3
"""Mouse click via CDP.

The active page is the first page in the first browser context. The browser
itself is "focused" because we're in headless mode, so coordinates map
1:1 to page pixels. We honor the fixed 1920x1080 viewport: clicks outside
it are clamped to the viewport edges with a warning.
"""

from __future__ import annotations

import argparse

from _cdp import (
    VIEWPORT_H,
    VIEWPORT_W,
    connect,
    err,
    ok,
    page_url,
    print_result,
)


def main() -> None:
    p = argparse.ArgumentParser(description="Mouse click via CDP")
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--x", type=int, help="X coordinate in page pixels (0..1919)")
    g.add_argument("--locator", help="CSS selector or text=...; click its center")
    p.add_argument("--y", type=int, help="Y coordinate in page pixels (0..1079)")
    p.add_argument("--button", choices=["left", "right", "middle"], default="left")
    p.add_argument("--double", action="store_true", help="Double-click")
    p.add_argument("--modifiers", nargs="*", default=[],
                   choices=["shift", "control", "alt", "meta"],
                   help="Held keys during the click")
    p.add_argument("--hold-ms", type=int, default=0,
                   help="Hold the button down for N ms before release (drag)")
    args = p.parse_args()

    if args.locator:
        # Use a real locator: the agent can pass either CSS or "text=...".
        from playwright.sync_api import sync_playwright  # noqa: F401
        with connect() as (_pw, _browser, _ctx, page):
            loc = page.locator(args.locator)
            try:
                count = loc.count()
            except Exception as e:  # noqa: BLE001
                print_result(err(f"locator query failed: {e}"))
                return
            if count == 0:
                print_result(err(f"locator '{args.locator}' matched 0 elements"))
            box = loc.first.bounding_box()
            if not box:
                print_result(err(f"locator '{args.locator}' has no bounding box"))
            cx, cy = int(box["x"] + box["width"] / 2), int(box["y"] + box["height"] / 2)
            try:
                if args.double:
                    loc.first.dblclick()
                else:
                    click_kwargs = {"button": args.button, "modifiers": args.modifiers}
                    if args.hold_ms:
                        click_kwargs["delay"] = args.hold_ms
                    loc.first.click(**click_kwargs)
            except Exception as e:  # noqa: BLE001
                print_result(err(f"locator click failed: {e}",
                                  locator=args.locator, x=cx, y=cy))
            print_result(ok(
                action="click_locator",
                locator=args.locator,
                x=cx, y=cy,
                button=args.button,
                double=args.double,
                url=page_url(page),
            ))
        return

    # Coordinate-based click.
    if args.y is None:
        print_result(err("--y is required when --x is given"))

    x = max(0, min(args.x, VIEWPORT_W - 1))
    y = max(0, min(args.y, VIEWPORT_H - 1))
    if (x, y) != (args.x, args.y):
        # Clamping happened — surface it.
        clamped = True
    else:
        clamped = False

    with connect() as (_pw, _browser, _ctx, page):
        try:
            page.mouse.move(x, y)
            if args.double:
                page.mouse.dblclick(x, y, button=args.button)
            else:
                if args.hold_ms:
                    # Manual press / hold / release.
                    page.mouse.down(button=args.button)
                    page.wait_for_timeout(args.hold_ms)
                    page.mouse.up(button=args.button)
                else:
                    page.mouse.click(x, y, button=args.button)
        except Exception as e:  # noqa: BLE001
            print_result(err(f"click failed: {e}", x=x, y=y))
        print_result(ok(
            action="click",
            x=x, y=y,
            button=args.button,
            double=args.double,
            modifiers=args.modifiers,
            clamped=clamped,
            url=page_url(page),
        ))


if __name__ == "__main__":
    main()
