#!/usr/bin/env python3
"""
Tool for injecting a video file as a camera feed into an active Teams meeting.
It uses Web Audio/Video API (captureStream) and track replacement (replaceTrack)
inside live RTCPeerConnection objects.

How it works:
  - Playwright connects to the active Chromium session.
  - A JS injector patches RTCPeerConnection to track active connections.
  - Playwright intercepts network requests to a fake relative URL to bypass CSP.
  - The JS script creates a hidden <video> tag, plays the intercepted local file,
    captures its stream, and replaces the camera track for all peers.
  - When the video ends, the original camera track is restored.
"""

import argparse
import json
import time
from pathlib import Path

# JS script injected into the browser.
# Uses relative URL to bypass Content Security Policy (CSP) and CORS.
VIDEO_INJECTOR_INIT_SCRIPT = r"""
(function () {
    // 1. Fallback: if RTCPeerConnection hasn't been tapped yet (e.g., no audio used),
    // we patch it now to collect P2P connections.
    if (!window.__teamsPeerConnections) {
        const OriginalPC = window.RTCPeerConnection;
        const peerConnections = [];
        window.__teamsPeerConnections = peerConnections;

        function PatchedPC() {
            const pc = new OriginalPC(...arguments);
            peerConnections.push(pc);
            return pc;
        }
        PatchedPC.prototype = OriginalPC.prototype;
        if (OriginalPC.generateCertificate) {
            PatchedPC.generateCertificate = OriginalPC.generateCertificate.bind(OriginalPC);
        }
        if (OriginalPC.prototype) {
            PatchedPC.prototype.constructor = PatchedPC;
        }
        Object.setPrototypeOf(PatchedPC, OriginalPC);
        window.RTCPeerConnection = PatchedPC;
    }

    // 2. The actual video injector script
    if (window.__teamsVideoInjectorInstalled) return;
    window.__teamsVideoInjectorInstalled = true;

    // We accept a relative path/URL instead of Base64 to handle large files.
    window.__teamsPlayVideo = async function (videoUrl, mimeType = "video/webm") {
        if (!window.__teamsPeerConnections || window.__teamsPeerConnections.length === 0) {
            return { ok: false, error: "No captured RTCPeerConnections found. Make sure you are in a meeting." };
        }

        // Search for video senders in live connections
        const videoSenders = [];
        const livePCs = window.__teamsPeerConnections.filter(
            (pc) => pc.connectionState !== "closed" && pc.connectionState !== "failed"
        );
        
        for (const pc of livePCs) {
            try {
                for (const sender of pc.getSenders()) {
                    if (sender.track && sender.track.kind === "video") {
                        videoSenders.push({ sender, originalTrack: sender.track });
                    }
                }
            } catch (e) { /* ignore single PC errors */ }
        }

        if (videoSenders.length === 0) {
            return { 
                ok: false, 
                error: "No video senders found. Is the camera turned ON in the Teams UI?", 
                live_peer_connections: livePCs.length 
            };
        }

        // Load the video from the virtual URL
        const video = document.createElement('video');
        video.src = videoUrl;
        video.type = mimeType;
        video.muted = true; // Muting is required for autoplay policies in many browsers
        video.playsInline = true;
        
        // Wait for metadata to load before playing
        await new Promise((resolve, reject) => {
            video.onloadedmetadata = resolve;
            video.onerror = () => reject(new Error("Failed to load video source from the virtual URL."));
        });

        try {
            await video.play();
        } catch (e) {
            return { ok: false, error: "Failed to play video: " + e.message };
        }

        // Capture frames as MediaStream
        let stream;
        if (video.captureStream) {
            stream = video.captureStream();
        } else if (video.mozCaptureStream) {
            stream = video.mozCaptureStream();
        } else {
            return { ok: false, error: "captureStream method is not supported in this browser." };
        }

        const newTrack = stream.getVideoTracks()[0];
        if (!newTrack) {
            return { ok: false, error: "Failed to extract video track from the playing file." };
        }

        // Replace the camera track for all found receivers
        let replaced = 0;
        for (const { sender } of videoSenders) {
            try {
                await sender.replaceTrack(newTrack);
                replaced++;
            } catch (e) { /* some senders might block the replacement */ }
        }

        if (replaced === 0) {
            video.pause();
            return { ok: false, error: "replaceTrack failed for all video senders.", senders_found: videoSenders.length };
        }

        // Wait for the video to end naturally
        const t0 = performance.now();
        await new Promise((resolve) => { video.onended = resolve; });
        const played_ms = Math.round(performance.now() - t0);

        // Restore original camera tracks
        for (const { sender, originalTrack } of videoSenders) {
            try { await sender.replaceTrack(originalTrack); } catch (e) { /* ignore */ }
        }

        // Cleanup
        try { newTrack.stop(); } catch (_) {}
        video.pause();
        video.removeAttribute('src');
        video.load();
        video.remove();

        return {
            ok: true,
            played_ms,
            senders_found: videoSenders.length,
            senders_replaced: replaced
        };
    };
})();
"""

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
        description="Inject a video file as a camera feed into an active Teams meeting.",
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