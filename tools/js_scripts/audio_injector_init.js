(function () {
    if (window.__teamsAudioInjectorInstalled) return;
    window.__teamsAudioInjectorInstalled = true;

    // Capture every RTCPeerConnection constructed on this page. We need
    // the instances to find audio senders and replace their tracks.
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

    // The speak function: take a base64-encoded WAV, decode it via
    // AudioContext, create a new MediaStreamTrack, replace every audio
    // sender's track on every captured peer connection, play once, then
    // restore the original track.
    window.__teamsSpeak = async function (wavBase64) {
        // Find audio senders across all live peer connections.
        const audioSenders = [];
        const livePCs = peerConnections.filter(
            (pc) => pc.connectionState !== "closed" && pc.connectionState !== "failed"
        );
        for (const pc of livePCs) {
            try {
                for (const sender of pc.getSenders()) {
                    if (sender.track && sender.track.kind === "audio") {
                        audioSenders.push({ sender, originalTrack: sender.track });
                    }
                }
            } catch (e) { /* ignore */ }
        }

        if (audioSenders.length === 0) {
            return { ok: false, error: "no audio senders found",
                     peer_connections: peerConnections.length,
                     live_peer_connections: livePCs.length };
        }

        // Decode base64 -> ArrayBuffer -> AudioBuffer.
        let audioBuffer, ctx, dest, source, newTrack;
        try {
            const bin = atob(wavBase64);
            const bytes = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);

            ctx = new (window.AudioContext || window.webkitAudioContext)();
            audioBuffer = await ctx.decodeAudioData(bytes.buffer);

            dest = ctx.createMediaStreamDestination();
            source = ctx.createBufferSource();
            source.buffer = audioBuffer;
            source.connect(dest);
            newTrack = dest.stream.getAudioTracks()[0];
        } catch (e) {
            if (ctx) try { await ctx.close(); } catch (_) {}
            return { ok: false, error: "decode/setup failed: " + e.message };
        }

        // Replace the track on every audio sender.
        let replaced = 0;
        for (const { sender } of audioSenders) {
            try {
                await sender.replaceTrack(newTrack);
                replaced++;
            } catch (e) { /* some senders may not allow replacement */ }
        }

        if (replaced === 0) {
            try { newTrack.stop(); } catch (_) {}
            try { await ctx.close(); } catch (_) {}
            return { ok: false, error: "replaceTrack failed on all senders",
                     senders_found: audioSenders.length };
        }

        // Play and wait for completion.
        const t0 = performance.now();
        source.start(0);
        await new Promise((resolve) => { source.onended = resolve; });
        const played_ms = Math.round(performance.now() - t0);

        // Restore the original (silent) track on every sender.
        for (const { sender, originalTrack } of audioSenders) {
            try { await sender.replaceTrack(originalTrack); } catch (e) { /* ignore */ }
        }

        // Cleanup.
        try { newTrack.stop(); } catch (_) {}
        try { await ctx.close(); } catch (_) {}

        return {
            ok: true,
            audio_duration_s: Math.round(audioBuffer.duration * 100) / 100,
            played_ms,
            senders_found: audioSenders.length,
            senders_replaced: replaced,
        };
    };

    // ------------------------------------------------------------------
    // Remote-audio capture: tap every audio RECEIVER on every captured
    // RTCPeerConnection, decode to 16 kHz mono Int16 PCM, and ship
    // the samples out over a WebSocket. The host runs VAD + Vosk on
    // the stream and writes transcripts to data/transcripts/.
    //
    // Returns { ok, listeners, peer_connections } where listeners is
    // the number of audio taps that were set up.
    // ------------------------------------------------------------------
    window.__teamsStreamRemote = function (wsUrl) {
        if (!window.__teamsPeerConnections || window.__teamsPeerConnections.length === 0) {
            return { ok: false, error: "no peer connections captured yet" };
        }

        let ws;
        try {
            ws = new WebSocket(wsUrl);
        } catch (e) {
            return { ok: false, error: "WebSocket ctor failed: " + e.message };
        }

        // Stop the existing stream if any (so re-injection is safe).
        if (window.__teamsRemoteStreamStop) {
            try { window.__teamsRemoteStreamStop(); } catch (_) {}
        }

        const taps = [];   // { source, processor, ctx }
        const ready = new Promise((resolve, reject) => {
            ws.onopen = resolve;
            ws.onerror = (e) => reject(new Error("WebSocket error: " + (e.message || "unknown")));
        });

        // We do NOT await ready() here — set up the audio taps first
        // so we don't miss the first chunks. The taps will start
        // dropping messages until the socket is open, but the caller
        // can call __teamsStreamRemoteStatus() to check the state.

        for (const pc of window.__teamsPeerConnections) {
            if (pc.connectionState === "closed" || pc.connectionState === "failed") continue;
            try {
                for (const receiver of pc.getReceivers()) {
                    if (!receiver.track || receiver.track.kind !== "audio") continue;
                    if (receiver.track.muted) continue;
                    if (receiver.track.readyState !== "live") continue;

                    const stream = new MediaStream([receiver.track]);
                    const ctx = new (window.AudioContext || window.webkitAudioContext)({ sampleRate: 16000 });
                    const source = ctx.createMediaStreamSource(stream);
                    const processor = ctx.createScriptProcessor(4096, 1, 1);
                    source.connect(processor);
                    // Deliberately do NOT connect to ctx.destination:
                    // we just want to observe the stream, not play it.

                    processor.onaudioprocess = (e) => {
                        if (ws.readyState !== 1) return;   // 1 == OPEN
                        const f32 = e.inputBuffer.getChannelData(0);
                        // Float32 -> Int16 PCM (16 kHz mono)
                        const i16 = new Int16Array(f32.length);
                        for (let i = 0; i < f32.length; i++) {
                            const s = Math.max(-1, Math.min(1, f32[i]));
                            i16[i] = s < 0 ? s * 0x8000 : s * 0x7fff;
                        }
                        const u8 = new Uint8Array(i16.buffer);
                        // base64-encode
                        let bin = "";
                        for (let i = 0; i < u8.length; i++) bin += String.fromCharCode(u8[i]);
                        const b64 = btoa(bin);

                        try {
                            ws.send(JSON.stringify({
                                t: Date.now(),
                                track_id: receiver.track.id,
                                pcm: b64,
                            }));
                        } catch (e) { /* socket might be closing */ }
                    };

                    taps.push({ source, processor, ctx });
                }
            } catch (e) { /* ignore this peer connection */ }
        }

        window.__teamsRemoteStreamStop = function () {
            for (const { source, processor, ctx } of taps) {
                try { processor.disconnect(); } catch (_) {}
                try { source.disconnect(); } catch (_) {}
                try { ctx.close(); } catch (_) {}
            }
            try { ws.close(); } catch (_) {}
            taps.length = 0;
        };
        window.__teamsRemoteStreamStatus = function () {
            return {
                taps: taps.length,
                ws_state: ws.readyState,   // 0=CONNECTING 1=OPEN 2=CLOSING 3=CLOSED
                peer_connections: window.__teamsPeerConnections.length,
            };
        };

        return {
            ok: true,
            listeners: taps.length,
            peer_connections: window.__teamsPeerConnections.length,
        };
    };
})();
