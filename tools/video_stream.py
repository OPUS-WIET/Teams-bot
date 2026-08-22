#!/usr/bin/env python3
"""
Tool for injecting a video file as a camera feed into an active Teams meeting.
It uses Web Audio/Video API (captureStream) and track replacement (replaceTrack)
inside live RTCPeerConnection objects.

Use case: ON-DEMAND video injection during an active call.

How it works:
  - Playwright connects to the active Chromium session.
  - A JS injector patches RTCPeerConnection to track active connections.
  - Playwright intercepts network requests to a fake relative URL to bypass CSP.
  - The JS script creates a hidden <video> tag, plays the intercepted local file,
    captures its stream, and replaces the camera track for all peers.
  - When the video ends, the original camera track is restored.

Note: This works alongside Chromium's native --use-file-for-fake-video-capture.
The native flag provides a default camera feed; this tool temporarily replaces
it during active calls for on-demand video.
"""

import argparse
import json
import time
from pathlib import Path

# JS script injected into the browser.
# Uses relative URL to bypass Content Security Policy (CSP) and CORS.
JS_DIR = Path(__file__).parent / "js_scripts"

VIDEO_INJECTOR_INIT_SCRIPT = (
    JS_DIR / "video_injector_init.js"
).read_text(encoding="utf-8")

def _connect_browser():
    """Import local _cdp helper to connect to Chromium inside Docker."""
    from _cdp import connect
    return connect()


def inject_video_via_js(host_video: Path, mime_type: str = "video/webm") -> dict:
    if not host_video.exists():
        return {"status": "error", "error": f"File not found: {host_video}"}

    # Guess MIME type if the file is an MP4
    if host_video.suffix.lower() == ".mp4":
        mime_type = "video/mp4"

    t0 = time.time()
    try:
        with _connect_browser() as (_, _browser, ctx, page):
            # Install the injector (idempotent)
            ctx.add_init_script(VIDEO_INJECTOR_INIT_SCRIPT)
            page.evaluate(VIDEO_INJECTOR_INIT_SCRIPT)
            
            # We use a relative URL to bypass CSP and CORS. Teams will think
            # it's requesting a file from its own domain.
            fake_path = "/__teams-fake-video-injection.mp4"
            fake_url_pattern = f"**{fake_path}"
            
            def handle_route(route):
                # Serve the local video file directly from disk
                route.fulfill(path=str(host_video.resolve()), content_type=mime_type)
            
            # Register the network interceptor
            page.route(fake_url_pattern, handle_route)
            
            # Send the virtual path to the browser
            result = page.evaluate(
                "async ({url, mime}) => await window.__teamsPlayVideo(url, mime)",
                {"url": fake_path, "mime": mime_type}
            )
            
            # Cleanup the interceptor so it doesn't linger
            page.unroute(fake_url_pattern, handle_route)

    except Exception as e:
        return {"status": "error", "action": "inject_video",
                "file": str(host_video), "error": f"CDP/Playwright error: {e}"}

    duration_s = time.time() - t0
    
    if not result.get("ok"):
        return {
            "status": "error", 
            "action": "inject_video",
            "file": str(host_video),
            "duration_s": round(duration_s, 2),
            "js_error": result.get("error"),
            "senders_found": result.get("senders_found"),
            "live_peer_connections": result.get("live_peer_connections")
        }

    return {
        "status": "ok", 
        "action": "inject_video",
        "file": str(host_video),
        "duration_s": round(duration_s, 2),
        "played_ms": result.get("played_ms"),
        "senders_replaced": result.get("senders_replaced")
    }


def main() -> None:
    p = argparse.ArgumentParser(
        description="Inject a video file as a camera feed into an active Teams meeting (on-demand).",
    )
    p.add_argument("--inject-video", metavar="FILE", required=True,
                   help="Path to the video file (e.g., .webm or .mp4) to inject")
    p.add_argument("--mime", default="video/webm",
                   help="MIME type of the video file (default: video/webm. For .mp4 it guesses automatically)")

    args = p.parse_args()
    
    # Run the injection and output formatted JSON
    print(json.dumps(inject_video_via_js(Path(args.inject_video), mime_type=args.mime), indent=2))


if __name__ == "__main__":
    main()
