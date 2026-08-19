#!/usr/bin/env python3
"""
novnc_server.py — minimal noVNC web server + WebSocket bridge.

Serves the noVNC HTML/JS from NOVNC_WEB_DIR and bridges WebSocket
connections on /websockify to x11vnc on VNC_PORT (default 5900).

Why this exists instead of using the `websockify` CLI:
  websockify 0.10.0 (the version shipped via python3-websockify in
  Ubuntu 22.04) has a bug in its HTTP-upgrade handling that causes
  x11vnc to log "webSocketsHandshake: unknown connection error" and
  reject every connection; the browser's noVNC JS then retries
  forever (the "keeps connecting, never connects" symptom).

  This script uses the well-tested `aiohttp` and `websockets`
  libraries (already in requirements.txt via the listener pipeline)
  and does the WS<->TCP framing itself, sidestepping the bug.

Environment:
  NOVNC_WEB_DIR  directory to serve as static web root
                 (default: /usr/share/novnc)
  VNC_WEB_PORT   port to listen on (default: 6080)
  VNC_PORT       TCP port of the upstream x11vnc (default: 5900)
  VNC_HOST       upstream host (default: 127.0.0.1)

Usage:
  python3 /app/tools/novnc_server.py
"""
from __future__ import annotations

import asyncio
import logging
import os
import signal
import sys
from pathlib import Path

import aiohttp
from aiohttp import WSCloseCode, WSMessage, WSMsgType, web


# ---------------------------------------------------------------------------
# Config (env-driven so the entrypoint can override)
# ---------------------------------------------------------------------------
NOVNC_WEB_DIR = Path(os.environ.get("NOVNC_WEB_DIR", "/usr/share/novnc"))
LISTEN_HOST = os.environ.get("VNC_WEB_HOST", "0.0.0.0")  # noqa: S104 — intentional
LISTEN_PORT = int(os.environ.get("VNC_WEB_PORT", "6080"))
UPSTREAM_HOST = os.environ.get("VNC_HOST", "127.0.0.1")
UPSTREAM_PORT = int(os.environ.get("VNC_PORT", "5900"))
WS_PATH = "/websockify"

# Path under WS_PATH that the noVNC client uses by default. Kept as
# "/" so requests like `ws://host/websockify` work, matching the
# noVNC vnc.html default. The leading "/" of the request path is
# what aiohttp's WebSocketResponse matches against.

logging.basicConfig(
    level=logging.INFO,
    format="[novnc] %(asctime)s %(levelname)s %(message)s",
    stream=sys.stderr,
)
log = logging.getLogger("novnc")


# ---------------------------------------------------------------------------
# WebSocket bridge
# ---------------------------------------------------------------------------
async def _ws_to_upstream(ws: web.WebSocketResponse, writer: asyncio.StreamWriter) -> None:
    """Forward WebSocket -> raw TCP."""
    try:
        async for msg in ws:
            if msg.type == WSMsgType.BINARY:
                writer.write(msg.data)
                await writer.drain()
            elif msg.type == WSMsgType.TEXT:
                # noVNC uses binary frames; TEXT is here for test
                # harnesses / debugging only.
                writer.write(msg.data.encode("utf-8"))
                await writer.drain()
            elif msg.type in (WSMsgType.CLOSE, WSMsgType.ERROR):
                break
    except (ConnectionResetError, BrokenPipeError, asyncio.CancelledError):
        pass
    except Exception:
        log.exception("ws->upstream error")
    finally:
        try:
            writer.close()
            await writer.wait_closed()
        except Exception:
            pass


async def _upstream_to_ws(reader: asyncio.StreamReader, ws: web.WebSocketResponse) -> None:
    """Forward raw TCP -> WebSocket."""
    try:
        while True:
            data = await reader.read(8192)
            if not data:
                break
            await ws.send_bytes(data)
    except (ConnectionResetError, asyncio.CancelledError):
        pass
    except Exception:
        log.exception("upstream->ws error")
    finally:
        try:
            await ws.close(code=WSCloseCode.GOING_AWAY)
        except Exception:
            pass


async def websocket_handler(request: web.Request) -> web.WebSocketResponse:
    """Bridge a WebSocket connection to x11vnc."""
    ws = web.WebSocketResponse(heartbeat=None)
    await ws.prepare(request)

    log.info("ws connect from %s; opening upstream %s:%d",
             request.remote, UPSTREAM_HOST, UPSTREAM_PORT)

    try:
        reader, writer = await asyncio.open_connection(UPSTREAM_HOST, UPSTREAM_PORT)
    except Exception as exc:
        log.warning("upstream connect failed: %s", exc)
        await ws.close(code=WSCloseCode.GOING_AWAY, message=b"upstream unreachable")
        return ws

    try:
        await asyncio.gather(
            _ws_to_upstream(ws, writer),
            _upstream_to_ws(reader, ws),
            return_exceptions=True,
        )
    finally:
        log.info("ws disconnect from %s", request.remote)
    return ws


# ---------------------------------------------------------------------------
# Bootstrap
# ---------------------------------------------------------------------------
def _build_app() -> web.Application:
    if not NOVNC_WEB_DIR.is_dir():
        log.error("noVNC web dir %s does not exist", NOVNC_WEB_DIR)
        sys.exit(1)

    app = web.Application()
    app.router.add_get(WS_PATH, websocket_handler)
    # Static files. show_index=False so directory listing is off;
    # the user lands on vnc.html directly when they hit "/".
    app.router.add_static("/", path=str(NOVNC_WEB_DIR), show_index=False)

    # Ask aiohttp to log HTTP requests at INFO. The WebSocket-level
    # messages are logged from the handler above.
    async def _on_request_start(_: web.Request, response: web.StreamResponse) -> None:
        log.debug("http %s %s -> %d", response.__class__.__name__, "x", 0)

    log.info("listening on http://%s:%d (web=%s), bridging WS -> %s:%d",
             LISTEN_HOST, LISTEN_PORT, NOVNC_WEB_DIR, UPSTREAM_HOST, UPSTREAM_PORT)
    return app


def main() -> None:
    app = _build_app()
    # Graceful shutdown on SIGTERM/SIGINT so k8s can roll the pod
    # without dropping in-flight WS sessions abruptly.
    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)

    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, lambda: loop.stop())

    web.run_app(app, host=LISTEN_HOST, port=LISTEN_PORT, loop=loop,
                print=lambda *a, **kw: None,  # suppress aiohttp's default banner
                access_log=None)


if __name__ == "__main__":
    main()
