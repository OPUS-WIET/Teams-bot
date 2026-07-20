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
