#!/usr/bin/env python3
"""Scroll the page via CDP.

`page.mouse.wheel(delta_x, delta_y)` — positive delta_y scrolls down.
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
    p = argparse.ArgumentParser(description="Scroll the active page")
    p.add_argument("--x", type=int, help="X coordinate to scroll at (default: viewport center)")
    p.add_argument("--y", type=int, help="Y coordinate to scroll at (default: viewport center)")
    p.add_argument("--direction", choices=["up", "down", "left", "right"], default="down")
    p.add_argument("--amount", type=int, default=3, help="Number of wheel 'ticks'")
    p.add_argument("--step", type=int, default=100, help="Pixels per tick")
    p.add_argument("--selector", help="Scroll this element into view instead")
    p.add_argument("--into-view", action="store_true",
                   help="Scroll the page until the element is centered")
    args = p.parse_args()

    with connect() as (_pw, _browser, _ctx, page):
        try:
            if args.selector:
                loc = page.locator(args.selector)
                if loc.count() == 0:
                    print_result(err(f"selector '{args.selector}' matched 0 elements"))
                if args.into_view:
                    loc.first.scroll_into_view_if_needed(timeout=5000)
                else:
                    box = loc.first.bounding_box()
                    if not box:
                        print_result(err(f"selector '{args.selector}' has no bounding box"))
                    cx = int(box["x"] + box["width"] / 2)
                    cy = int(box["y"] + box["height"] / 2)
                    page.mouse.move(cx, cy)
                    page.mouse.wheel(0, args.step)
                print_result(ok(
                    action="scroll_into_view",
                    selector=args.selector,
                    url=page_url(page),
                ))
                return

            x = args.x if args.x is not None else VIEWPORT_W // 2
            y = args.y if args.y is not None else VIEWPORT_H // 2
            x = max(0, min(x, VIEWPORT_W - 1))
            y = max(0, min(y, VIEWPORT_H - 1))

            dx, dy = 0, 0
            if args.direction == "down":
                dy = args.step
            elif args.direction == "up":
                dy = -args.step
            elif args.direction == "right":
                dx = args.step
            elif args.direction == "left":
                dx = -args.step

            page.mouse.move(x, y)
            for _ in range(args.amount):
                page.mouse.wheel(dx, dy)
                page.wait_for_timeout(20)
            print_result(ok(
                action="scroll",
                direction=args.direction,
                x=x, y=y,
                amount=args.amount,
                step=args.step,
                total_dx=dx * args.amount,
                total_dy=dy * args.amount,
                url=page_url(page),
            ))
        except Exception as e:  # noqa: BLE001
            print_result(err(f"scroll failed: {e}"))


if __name__ == "__main__":
    main()
