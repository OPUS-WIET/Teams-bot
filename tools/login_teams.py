#!/usr/bin/env python3
"""Drive the Teams login flow against the running browser.

Connects to the existing Chromium via CDP (the entrypoint already launched
it in the netns). Reads credentials from environment variables — never
hardcoded. The flow is intentionally simple: it does the email + password
loop and handles the common "Stay signed in?" prompt, then takes a final
screenshot. More complex flows (MFA, consent) are out of scope and should
be driven manually before the agent runs.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path

from _cdp import (
    CAPTURES_DIR,
    connect,
    err,
    ok,
    page_title,
    page_url,
    print_result,
)


def main() -> None:
    p = argparse.ArgumentParser(description="Drive the Teams login flow against the running browser")
    p.add_argument("--url", default="https://teams.live.com/v2/",
                   help="Initial URL (default: teams.live.com)")
    p.add_argument("--email", default=os.environ.get("TEAMS_EMAIL"),
                   help="Email (or set $TEAMS_EMAIL)")
    p.add_argument("--password", default=os.environ.get("TEAMS_PASSWORD"),
                   help="Password (or set $TEAMS_PASSWORD)")
    p.add_argument("--no-submit", action="store_true",
                   help="Fill the form but do not click Sign in")
    p.add_argument("--no-stay-signed-in", action="store_true",
                   help="Do not click 'Yes' on the 'Stay signed in?' prompt")
    p.add_argument("--screenshot-prefix", default="login",
                   help="Filename prefix for screenshots")
    p.add_argument("--timeout", type=float, default=20.0,
                   help="Per-step timeout (seconds)")
    p.add_argument("--check", action="store_true",
                   help="Just report current login state (URL, title); don't drive flow")
    args = p.parse_args()

    if not args.check and (not args.email or not args.password):
        print_result(err("--email and --password required (or set TEAMS_EMAIL/TEAMS_PASSWORD)"))

    CAPTURES_DIR.mkdir(parents=True, exist_ok=True)

    with connect() as (_pw, _browser, ctx, page):
        try:
            if args.check:
                print_result(ok(
                    url=page_url(page),
                    title=page_title(page),
                    logged_in=("login.live.com" not in page_url(page)
                               and "login.microsoftonline.com" not in page_url(page)),
                ))
                return

            # Step 1: navigate to the landing page.
            page.goto(args.url, wait_until="domcontentloaded",
                      timeout=args.timeout * 1000)
            page.wait_for_timeout(2000)
            page.screenshot(path=str(CAPTURES_DIR / f"{args.screenshot_prefix}_01_landing.png"))

            # Step 2: cookie banner (best-effort).
            for selector in ['button:has-text("Accept all")',
                             'button:has-text("Accept")',
                             '[aria-label*="Accept" i]']:
                try:
                    loc = page.locator(selector).first
                    if loc.count() and loc.is_visible(timeout=1500):
                        loc.click(timeout=3000)
                        page.wait_for_timeout(1500)
                        break
                except Exception:
                    continue

            # Step 3: click "Sign in" — try several variants.
            clicked = False
            for selector in ['a:has-text("Sign in")',
                             'button:has-text("Sign in")',
                             '[aria-label*="Sign in" i]']:
                try:
                    loc = page.locator(selector).first
                    if loc.count() and loc.is_visible(timeout=2000):
                        loc.click(timeout=5000)
                        clicked = True
                        break
                except Exception:
                    continue
            if not clicked:
                print_result(err("could not find a Sign in link/button",
                                  url=page_url(page)))

            # Wait for the login page (live.com or microsoftonline).
            page.wait_for_url("**/login.live.com/**", timeout=int(args.timeout * 1000))
            page.wait_for_timeout(2000)
            page.screenshot(path=str(CAPTURES_DIR / f"{args.screenshot_prefix}_02_login.png"))

            # Step 4: email.
            page.locator("#usernameEntry, input[name='loginfmt'], "
                         "input[type='email']").first.fill(args.email)
            page.screenshot(path=str(CAPTURES_DIR / f"{args.screenshot_prefix}_03_email.png"))

            # Step 5: Next.
            for selector in ['input[type="submit"]', 'button:has-text("Next")',
                             '#idSIButton9']:
                try:
                    loc = page.locator(selector).first
                    if loc.count() and loc.is_visible(timeout=2000):
                        loc.click(timeout=5000)
                        break
                except Exception:
                    continue
            page.wait_for_timeout(3000)
            page.screenshot(path=str(CAPTURES_DIR / f"{args.screenshot_prefix}_04_after_next.png"))

            # Step 6: "Use your password" link (only if present).
            try:
                use_pw = page.locator('a:has-text("Use your password"), '
                                      'a:has-text("password")').first
                if use_pw.count() and use_pw.is_visible(timeout=2000):
                    use_pw.click(timeout=5000)
                    page.wait_for_timeout(2000)
            except Exception:
                pass

            # Step 7: password.
            page.locator('input[type="password"]').first.fill(args.password)
            page.screenshot(path=str(CAPTURES_DIR / f"{args.screenshot_prefix}_05_password.png"))

            if not args.no_submit:
                # Step 8: submit.
                for selector in ['input[type="submit"]', 'button:has-text("Sign in")',
                                 '#idSIButton9']:
                    try:
                        loc = page.locator(selector).first
                        if loc.count() and loc.is_visible(timeout=2000):
                            loc.click(timeout=5000)
                            break
                    except Exception:
                        continue
                page.wait_for_timeout(5000)
                page.screenshot(path=str(CAPTURES_DIR / f"{args.screenshot_prefix}_06_submitted.png"))

                # Step 9: "Stay signed in?" — Yes.
                if not args.no_stay_signed_in:
                    try:
                        yes_btn = page.locator('input[type="submit"][value="Yes"], '
                                               'button:has-text("Yes")').first
                        if yes_btn.count() and yes_btn.is_visible(timeout=3000):
                            yes_btn.click(timeout=5000)
                            page.wait_for_timeout(3000)
                    except Exception:
                        pass
                page.screenshot(path=str(CAPTURES_DIR / f"{args.screenshot_prefix}_07_final.png"))

            print_result(ok(
                action="login_flow_complete",
                url=page_url(page),
                title=page_title(page),
                email=args.email,
                screenshots_dir=str(CAPTURES_DIR),
            ))
        except Exception as e:  # noqa: BLE001
            try:
                page.screenshot(path=str(CAPTURES_DIR / f"{args.screenshot_prefix}_ERROR.png"))
            except Exception:
                pass
            print_result(err(f"login flow failed: {e}",
                              url=page_url(page), title=page_title(page)))


if __name__ == "__main__":
    main()
