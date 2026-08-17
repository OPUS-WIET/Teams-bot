"""Shared helpers for CDP-based tools.

Browser connection: Set CDP_URL env var, or it auto-detects from:
  - http://172.27.0.2:9222 (teams-browser container from agent container)
  - http://localhost:9222 (host machine with docker compose)
  - http://10.200.200.2:9222 (legacy)

Every tool in this project talks to a long-running Chromium via the
Chrome DevTools Protocol. The browser is launched once (by the entrypoint
inside Docker, or by `chromium --remote-debugging-port=9222` in dev) and
exposed at $CDP_URL (default http://172.27.0.2:9222).

This module owns the connection lifecycle and the "which page is the
active one" rule, so the individual tools stay tiny.
"""

from __future__ import annotations

import json
import os
import sys
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

from playwright.sync_api import (
    Browser,
    BrowserContext,
    Page,
    Playwright,
    TimeoutError as PWTimeoutError,
    sync_playwright,
)

# Project root: this file lives in <root>/tools/_cdp.py, so the parent of
# the parent is the project root. All defaults are project-relative unless
# the env vars are explicitly set.
PROJECT_ROOT: Path = Path(__file__).resolve().parent.parent

CDP_URL: str = os.environ.get("CDP_URL", "http://172.27.0.2:9222")
VIEWPORT_W: int = int(os.environ.get("BROWSER_VIEWPORT_WIDTH", "1920"))
VIEWPORT_H: int = int(os.environ.get("BROWSER_VIEWPORT_HEIGHT", "1080"))

CAPTURES_DIR: Path = Path(os.environ.get("TEAMS_CAPTURES_DIR", str(PROJECT_ROOT / "captures")))
LOGS_DIR: Path = Path(os.environ.get("TEAMS_LOGS_DIR", str(PROJECT_ROOT / "logs")))
DATA_DIR: Path = Path(os.environ.get("TEAMS_DATA_DIR", str(PROJECT_ROOT / "data")))


def ok(**fields: Any) -> dict[str, Any]:
    """Return a standard success envelope."""
    return {"status": "ok", **fields}


def err(message: str, **fields: Any) -> dict[str, Any]:
    """Return a standard error envelope."""
    return {"status": "error", "error": message, **fields}


def print_result(result: dict[str, Any]) -> None:
    """Print the result as compact JSON and exit with the right code."""
    print(json.dumps(result, indent=2))
    sys.exit(0 if result.get("status") == "ok" else 1)


def ensure_dirs() -> None:
    """Create the persistent directories (idempotent)."""
    for d in (CAPTURES_DIR, LOGS_DIR, DATA_DIR):
        try:
            d.mkdir(parents=True, exist_ok=True)
        except OSError:
            pass


@contextmanager
def connect() -> Iterator[tuple[Playwright, Browser, BrowserContext, Page]]:
    """Connect to the running browser and yield (playwright, browser, ctx, page).

    Picks the first page in the first context; if there is none, opens about:blank
    in the first context. The connection is closed on exit.
    """
    ensure_dirs()
    pw = sync_playwright().start()
    try:
        browser = pw.chromium.connect_over_cdp(CDP_URL)
        ctx = _pick_context(browser)
        page = _pick_page(ctx)
        yield pw, browser, ctx, page
    finally:
        try:
            pw.stop()
        except Exception:
            pass


def connect_browser() -> tuple[Playwright, Browser]:
    """Like connect() but stop after returning the Browser. Caller must close."""
    pw = sync_playwright().start()
    browser = pw.chromium.connect_over_cdp(CDP_URL)
    return pw, browser


def _pick_context(browser: Browser) -> BrowserContext:
    if not browser.contexts:
        raise RuntimeError(f"browser at {CDP_URL} has no contexts")
    return browser.contexts[0]


def _pick_page(ctx: BrowserContext) -> Page:
    pages = ctx.pages
    if pages:
        return pages[0]
    return ctx.new_page()


def wait_for_cdp(url: str = CDP_URL, timeout_s: float = 30.0) -> dict[str, Any]:
    """Poll the CDP /json/version endpoint until it responds or timeout."""
    import urllib.request
    import urllib.error

    deadline = time.time() + timeout_s
    last_err: Exception | None = None
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(f"{url}/json/version", timeout=2) as r:
                data = json.loads(r.read().decode())
                return ok(cdp_url=url, browser=data.get("Browser"),
                          protocol=data.get("Protocol-Version"))
        except Exception as e:  # noqa: BLE001
            last_err = e
            time.sleep(0.5)
    return err(f"CDP at {url} did not respond within {timeout_s}s: {last_err}")


def page_url(page: Page) -> str:
    try:
        return page.url
    except Exception:
        return ""


def page_title(page: Page) -> str:
    try:
        return page.title()
    except Exception:
        return ""
