#!/usr/bin/env python3
"""Browser control via CDP.

This tool does NOT launch a new browser. It connects to the long-running
Chromium that the entrypoint (Docker) or the user (dev) already started,
and acts on its existing page.

Subcommands:
  --check / no args        Verify CDP is reachable; return browser version.
  --url URL                Navigate the active page to URL.
  --new-url URL            Open URL in a new tab.
  --list-pages             List all open pages/tabs.
  --close-page URL         Close the page whose URL matches (substring).
  --viewport W H           Print / set the configured viewport size.
"""

from __future__ import annotations

import argparse
import sys
import time

from _cdp import (
    CDP_URL,
    VIEWPORT_H,
    VIEWPORT_W,
    connect_browser,
    err,
    ok,
    page_title,
    page_url,
    print_result,
    wait_for_cdp,
)


def main() -> None:
    p = argparse.ArgumentParser(description="Browser control via CDP (1920x1080)")
    p.add_argument("--url", help="Navigate the active page to this URL")
    p.add_argument("--new-url", help="Open a new tab at this URL")
    p.add_argument("--list-pages", action="store_true", help="List all open pages")
    p.add_argument("--close-page", metavar="SUBSTR",
                   help="Close the page whose URL contains this substring")
    p.add_argument("--check", action="store_true", help="Just verify CDP is reachable")
    p.add_argument("--reload", action="store_true", help="Reload the active page")
    p.add_argument("--wait-until", default="domcontentloaded",
                   choices=["load", "domcontentloaded", "networkidle", "commit"],
                   help="Navigation wait condition (default: domcontentloaded)")
    p.add_argument("--timeout", type=float, default=30.0, help="Timeout in seconds")
    p.add_argument("--viewport", nargs=2, type=int, metavar=("W", "H"),
                   help="Print the configured viewport (no I/O)")
    args = p.parse_args()

    if args.viewport:
        print_result(ok(viewport=[args.viewport[0], args.viewport[1]]))
        return

    if args.check or len(sys.argv) == 1:
        print_result(wait_for_cdp(timeout_s=5.0))
        return

    pw, browser = connect_browser()
    try:
        if not browser.contexts:
            print_result(err("browser has no contexts"))
        ctx = browser.contexts[0]

        if args.list_pages:
            pages = [
                {"index": i, "url": page_url(pg), "title": page_title(pg)}
                for i, pg in enumerate(ctx.pages)
            ]
            print_result(ok(cdp_url=CDP_URL, pages=pages))
            return

        if args.close_page is not None:
            needle = args.close_page
            for pg in list(ctx.pages):
                if needle in page_url(pg):
                    pg.close()
                    print_result(ok(closed=page_url(pg)))
                    return
            print_result(err(f"no page matches '{needle}'"))

        # Pick the active page.
        page = ctx.pages[0] if ctx.pages else ctx.new_page()

        if args.url:
            try:
                page.goto(args.url, wait_until=args.wait_until, timeout=args.timeout * 1000)
            except Exception as e:  # noqa: BLE001
                # navigation can still partially succeed; report what we have
                print_result(err(f"navigation failed: {e}",
                                  url=page_url(page), title=page_title(page)))
            print_result(ok(
                action="navigate",
                url=page_url(page),
                title=page_title(page),
            ))
            return

        if args.new_url:
            new_page = ctx.new_page()
            new_page.goto(args.new_url, wait_until=args.wait_until,
                          timeout=args.timeout * 1000)
            print_result(ok(
                action="new_tab",
                url=page_url(new_page),
                title=page_title(new_page),
            ))
            return

        if args.reload:
            page.reload(wait_until=args.wait_until, timeout=args.timeout * 1000)
            print_result(ok(action="reload", url=page_url(page), title=page_title(page)))
            return

        # Default: just report current state.
        print_result(ok(
            cdp_url=CDP_URL,
            url=page_url(page),
            title=page_title(page),
            pages=len(ctx.pages),
        ))
    finally:
        try:
            browser.close()
        except Exception:
            pass
        try:
            pw.stop()
        except Exception:
            pass


if __name__ == "__main__":
    main()
