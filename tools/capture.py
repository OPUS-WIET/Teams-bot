#!/usr/bin/env python3
"""Capture the active page as a PNG.

Uses CDP via Playwright (Page.screenshot). No X11, no xdotool, no mss.
The active page is the first page in the first browser context.

Output: a PNG file. The path is printed on stdout. If --base64 is given,
the base64 string of the PNG is printed instead (useful for the Pi agent
to feed the image back into its context).
"""

from __future__ import annotations

import argparse
import base64
import os
import sys
import time
from pathlib import Path

from _cdp import (
    CAPTURES_DIR,
    VIEWPORT_H,
    VIEWPORT_W,
    connect,
    err,
    ok,
    page_url,
    print_result,
)


def _timestamp() -> str:
    return time.strftime("%Y%m%d_%H%M%S")


def _default_path(prefix: str = "capture") -> Path:
    CAPTURES_DIR.mkdir(parents=True, exist_ok=True)
    return CAPTURES_DIR / f"{prefix}_{_timestamp()}.png"


def main() -> None:
    p = argparse.ArgumentParser(description="Capture a screenshot via CDP (1920x1080)")
    p.add_argument("-o", "--output", help="Output PNG path")
    p.add_argument("--base64", action="store_true",
                   help="Print base64-encoded PNG to stdout (for vision models)")
    p.add_argument("--full-page", action="store_true",
                   help="Capture the full scrollable page, not just the viewport")
    p.add_argument("--prefix", default="capture", help="Filename prefix (default: capture)")
    p.add_argument("--clip", help="Clip rectangle x,y,w,h (e.g. 0,0,800,600)")
    p.add_argument("--teams", "-t", action="store_true",
                   help="(alias) capture the active page — same as default")
    p.add_argument("--viewport", action="store_true",
                   help="Print the configured viewport and exit")
    args = p.parse_args()

    if args.viewport:
        print_result(ok(viewport=[VIEWPORT_W, VIEWPORT_H]))
        return

    out_path: Path | None = Path(args.output) if args.output else _default_path(args.prefix)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    kwargs: dict = {"path": str(out_path), "type": "png"}
    if args.full_page:
        kwargs["full_page"] = True
    else:
        kwargs["full_page"] = False
    if args.clip:
        x, y, w, h = (int(v) for v in args.clip.split(","))
        kwargs["clip"] = {"x": x, "y": y, "width": w, "height": h}

    try:
        with connect() as (_pw, _browser, _ctx, page):
            page.screenshot(**kwargs)
            url = page_url(page)
    except Exception as e:  # noqa: BLE001
        print_result(err(f"screenshot failed: {e}"))
        return

    if args.base64:
        sys.stdout.write(base64.b64encode(out_path.read_bytes()).decode())
        sys.stdout.write("\n")
        sys.exit(0)

    print_result(ok(
        action="capture",
        path=str(out_path),
        url=url,
        viewport=[VIEWPORT_W, VIEWPORT_H],
    ))


if __name__ == "__main__":
    main()
