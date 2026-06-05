#!/usr/bin/env python3
"""Generate fake media for the browser, and inject audio into an
active Teams call via Web Audio API + RTCPeerConnection track
replacement.

How it works:
  - Chromium is launched with `--use-fake-device-for-media-stream`
    and a silent `--use-file-for-fake-audio-capture` file, so
    getUserMedia() always returns a working (silent) audio track.
    (Headless Chromium does not enumerate PulseAudio audio inputs,
    so the virtual_mic approach alone won't work.)
  - When the user calls `tool stream --speak "..."` (or
    `--inject-audio`), this tool installs a small init script in
    the active page that overrides RTCPeerConnection to capture
    all instances, then on demand:
      1. decodes the WAV via AudioContext
      2. replaces the audio sender's track on every captured
         RTCPeerConnection with a TTS-only track
      3. plays the TTS once
      4. restores the original (silent) track
  - The PulseAudio virtual_mic is also set up in entrypoint.sh as
    a side capability; the legacy `--inject-via-paplay` flag
    uses it. (Useful when no call is active and you just want to
    verify the PulseAudio plumbing.)

Commands:
  --speak TEXT              TTS + Web Audio API injection (default path)
  --inject-audio FILE       Web Audio API injection of an existing WAV
  --inject-via-paplay FILE  legacy path: paplay into the virtual_mic sink
  --silent-call             verify Chromium + the init script are ready
  --tts TEXT                write TTS to a file (no playback)
  --generate-tone, --generate-silence, --convert, --video-smpte
                            pure file generation
"""

from __future__ import annotations

import argparse
import base64
import json
import math
import os
import shutil
import struct
import subprocess
import sys
import time
import uuid
import wave
from pathlib import Path

PROJECT_ROOT: Path = Path(__file__).resolve().parent.parent
DATA_DIR: Path = Path(os.environ.get("TEAMS_DATA_DIR", str(PROJECT_ROOT / "data")))
# Inside the container, the same directory is bind-mounted at /data.
CONTAINER_DATA_DIR: Path = Path(os.environ.get("TEAMS_CONTAINER_DATA_DIR", "/data"))
DEFAULT_AUDIO: Path = DATA_DIR / "fake-audio.wav"
DEFAULT_VIDEO: Path = DATA_DIR / "fake-video.y4m"
# Name of the PulseAudio null-sink created by entrypoint.sh.
VIRTUAL_MIC_SINK = "virtual_mic"


def _ensure_data_dir() -> None:
    DATA_DIR.mkdir(parents=True, exist_ok=True)


def _ffmpeg() -> str:
    for p in ("ffmpeg", "/usr/bin/ffmpeg",
              "/home/kacper/.cache/ms-playwright/ffmpeg-1011/ffmpeg-linux"):
        if shutil.which(p) or __import__("os").path.exists(p):
            return p
    return "ffmpeg"


def generate_tone(out_path: Path, freq_hz: float = 440.0, seconds: float = 5.0,
                  sample_rate: int = 16000) -> dict:
    """Generate a sine-wave WAV."""
    _ensure_data_dir()
    n_samples = int(seconds * sample_rate)
    with wave.open(str(out_path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)  # 16-bit PCM
        w.setframerate(sample_rate)
        amplitude = 0.15 * 32767
        frames = bytearray()
        for i in range(n_samples):
            value = int(amplitude * math.sin(2 * math.pi * freq_hz * i / sample_rate))
            frames += struct.pack("<h", value)
        w.writeframes(bytes(frames))
    return {"status": "ok", "action": "generate_tone",
            "path": str(out_path), "freq_hz": freq_hz, "seconds": seconds}


def generate_silence(out_path: Path, seconds: float = 5.0,
                     sample_rate: int = 16000) -> dict:
    _ensure_data_dir()
    with wave.open(str(out_path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sample_rate)
        w.writeframes(b"\x00\x00" * int(seconds * sample_rate))
    return {"status": "ok", "action": "generate_silence",
            "path": str(out_path), "seconds": seconds}


def convert_to_wav(src: Path, out_path: Path) -> dict:
    """Convert any audio file (mp3, ogg, m4a, …) to 16kHz mono WAV via ffmpeg."""
    if not src.exists():
        return {"status": "error", "error": f"source not found: {src}"}
    ffmpeg = _ffmpeg()
    cmd = [ffmpeg, "-y", "-i", str(src),
           "-ar", "16000", "-ac", "1", "-f", "wav", str(out_path)]
    try:
        subprocess.run(cmd, check=True, capture_output=True)
    except FileNotFoundError:
        return {"status": "error", "error": f"ffmpeg not found (looked for '{ffmpeg}')"}
    except subprocess.CalledProcessError as e:
        return {"status": "error", "error": e.stderr.decode(errors="ignore")}
    return {"status": "ok", "action": "convert",
            "source": str(src), "path": str(out_path)}


def generate_tts(text: str, out_path: Path, voice: str | None = None) -> dict:
    """Synthesise text with edge-tts and save as WAV (after ffmpeg conversion)."""
    _ensure_data_dir()
    try:
        import edge_tts
    except ImportError:
        return {"status": "error", "error": "edge-tts not installed"}

    import asyncio

    async def _run() -> Path:
        mp3_path = out_path.with_suffix(".mp3")
        communicate = edge_tts.Communicate(text, voice=voice) if voice \
            else edge_tts.Communicate(text)
        await communicate.save(str(mp3_path))
        return mp3_path

    try:
        mp3 = asyncio.run(_run())
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "error": f"edge-tts failed: {e}"}

    # Convert to the WAV format Chromium fake-audio expects.
    return convert_to_wav(mp3, out_path)


def generate_video_smpte(out_path: Path, seconds: float = 30.0,
                         width: int = 640, height: int = 480,
                         fps: int = 30) -> dict:
    """Render SMPTE color bars as a y4m file Chromium can play in a loop."""
    _ensure_data_dir()
    ffmpeg = _ffmpeg()
    cmd = [
        ffmpeg, "-y",
        "-f", "lavfi", "-i", f"smptebars=size={width}x{height}:rate={fps}",
        "-f", "lavfi", "-i", "anullsrc=channel_layout=mono:sample_rate=16000",
        "-t", str(seconds),
        "-pix_fmt", "yuv420p",
        "-ac", "1", "-ar", "16000",
        str(out_path),
    ]
    try:
        subprocess.run(cmd, check=True, capture_output=True)
    except FileNotFoundError:
        return {"status": "error", "error": f"ffmpeg not found (looked for '{ffmpeg}')"}
    except subprocess.CalledProcessError as e:
        return {"status": "error", "error": e.stderr.decode(errors="ignore")}
    return {"status": "ok", "action": "generate_video_smpte",
            "path": str(out_path), "width": width, "height": height,
            "seconds": seconds}


def list_media() -> dict:
    _ensure_data_dir()
    items = []
    for p in sorted(DATA_DIR.glob("*")):
        if p.is_file():
            items.append({"name": p.name, "path": str(p), "size": p.stat().st_size})
    return {"status": "ok", "data_dir": str(DATA_DIR), "files": items}


# ---------------------------------------------------------------------------
# Remote-audio capture: inject __teamsStreamRemote into the page
# ---------------------------------------------------------------------------

def _detect_host_ip() -> str:
    """Return the host IP that the container can reach for the WebSocket
    listener. Tries ``host.docker.internal`` first, then asks the
    container for its default gateway."""
    candidates = ["host.docker.internal"]
    try:
        gw_proc = _docker_compose_exec(
            ["ip", "route", "show", "default"], timeout=5,
        )
        if gw_proc.returncode == 0:
            # `default via 172.27.0.1 dev eth0` -> 172.27.0.1
            for tok in gw_proc.stdout.split():
                if tok.count(".") == 3:
                    candidates.append(tok)
                    break
    except Exception:
        pass
    return candidates[1] if len(candidates) > 1 else candidates[0]


def start_remote_capture(ws_port: int = 9224, host_ip: str | None = None) -> dict:
    """Connect to the browser and install the remote-audio capture JS
    (``__teamsStreamRemote(wsUrl)``). The page then streams 16 kHz
    mono Int16 PCM over WebSocket to the listener on the host.
    """
    if host_ip is None:
        host_ip = _detect_host_ip()
    ws_url = f"ws://{host_ip}:{ws_port}"

    try:
        with _connect_browser() as (_, _browser, ctx, page):
            ctx.add_init_script(AUDIO_INJECTOR_INIT_SCRIPT)
            page.evaluate(AUDIO_INJECTOR_INIT_SCRIPT)
            result = page.evaluate(
                "async (url) => await window.__teamsStreamRemote(url)",
                ws_url,
            )
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "action": "start_remote_capture",
                "ws_url": ws_url, "error": f"CDP/playwright: {e}"}

    if not result.get("ok"):
        return {"status": "error", "action": "start_remote_capture",
                "ws_url": ws_url, "js_error": result.get("error"),
                "peer_connections": result.get("peer_connections")}

    return {"status": "ok", "action": "start_remote_capture",
            "ws_url": ws_url, "listeners": result.get("listeners"),
            "peer_connections": result.get("peer_connections")}


def stop_remote_capture() -> dict:
    """Stop the remote-audio capture and close the WebSocket."""
    try:
        with _connect_browser() as (_, _browser, ctx, page):
            ctx.add_init_script(AUDIO_INJECTOR_INIT_SCRIPT)
            page.evaluate(AUDIO_INJECTOR_INIT_SCRIPT)
            result = page.evaluate("() => (window.__teamsRemoteStreamStop ? "
                                   "window.__teamsRemoteStreamStop() : null)")
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "action": "stop_remote_capture",
                "error": f"CDP/playwright: {e}"}
    return {"status": "ok", "action": "stop_remote_capture"}


def remote_capture_status() -> dict:
    """Check whether remote capture is currently active in the page."""
    try:
        with _connect_browser() as (_, _browser, ctx, page):
            ctx.add_init_script(AUDIO_INJECTOR_INIT_SCRIPT)
            page.evaluate(AUDIO_INJECTOR_INIT_SCRIPT)
            status = page.evaluate(
                "() => (window.__teamsRemoteStreamStatus ? "
                "window.__teamsRemoteStreamStatus() : {taps: 0, ws_state: 3})"
            )
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "error": f"CDP/playwright: {e}"}
    return {"status": "ok", "action": "remote_capture_status", **status}


# ---------------------------------------------------------------------------
# Audio injection (PulseAudio virtual microphone)
# ---------------------------------------------------------------------------

def _docker_compose_exec(args: list[str], timeout: float = 120.0) -> subprocess.CompletedProcess:
    """Run `docker compose exec agent <args>` from the project root.

    The container's bind mount means host paths under DATA_DIR are
    visible at CONTAINER_DATA_DIR inside the container. We pass
    container-side paths to paplay / pactl.
    """
    cmd = ["docker", "compose", "exec", "-T", "agent"] + args
    return subprocess.run(cmd, cwd=str(PROJECT_ROOT), capture_output=True,
                          text=True, timeout=timeout)


def _host_to_container_path(host_path: Path) -> Path:
    """Translate a host-side DATA_DIR path to its container-side path."""
    try:
        rel = host_path.resolve().relative_to(DATA_DIR.resolve())
    except ValueError:
        # Not under DATA_DIR; the file is opaque to the container.
        return host_path
    return CONTAINER_DATA_DIR / rel


def verify_silent_call() -> dict:
    """Check that PulseAudio is running in the container and that the
    virtual_mic sink + its monitor source are configured.

    Returns a JSON-serialisable dict with the verification result.
    """
    sinks = _docker_compose_exec(["pactl", "list", "short", "sinks"], timeout=10)
    sources = _docker_compose_exec(["pactl", "list", "short", "sources"], timeout=10)
    default_source = _docker_compose_exec(["pactl", "get-default-source"], timeout=10)
    default_sink = _docker_compose_exec(["pactl", "get-default-sink"], timeout=10)

    sink_lines = (sinks.stdout or "").strip().splitlines()
    source_lines = (sources.stdout or "").strip().splitlines()
    has_virtual_mic = any("virtual_mic" in ln for ln in sink_lines)
    has_virtual_mic_monitor = any("virtual_mic.monitor" in ln for ln in source_lines)

    if sinks.returncode != 0:
        return {"status": "error",
                "error": "pactl list sinks failed",
                "stderr": sinks.stderr}
    if not has_virtual_mic:
        return {"status": "error",
                "error": f"virtual_mic sink not found; sinks={sink_lines}"}
    if not has_virtual_mic_monitor:
        return {"status": "error",
                "error": f"virtual_mic.monitor source not found; sources={source_lines}"}

    return {
        "status": "ok",
        "action": "verify_silent_call",
        "virtual_mic_sink": has_virtual_mic,
        "virtual_mic_monitor": has_virtual_mic_monitor,
        "default_sink": (default_sink.stdout or "").strip(),
        "default_source": (default_source.stdout or "").strip(),
        "sinks": sink_lines,
        "sources": source_lines,
    }


# ---------------------------------------------------------------------------
# Audio injection via Web Audio API + RTCPeerConnection track replacement
# ---------------------------------------------------------------------------
#
# This is the primary injection path. It works in headless Chromium,
# which does NOT enumerate PulseAudio audio inputs. Instead we use the
# fake-device track (always present) as the default silent source,
# then on --speak we replace it on the existing peer connection with
# a TTS track for the duration of the message.
#
# The controller is installed via page.add_init_script() so it runs
# at page load (and on every navigation). The controller is idempotent:
# re-installation is a no-op.

AUDIO_INJECTOR_INIT_SCRIPT = r"""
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
"""


def _connect_browser():
    """Open a Playwright CDP connection to the running Chromium.

    Returns (playwright, browser, context, page) — caller is responsible
    for stopping the playwright instance.
    """
    from _cdp import connect  # local import to avoid loading playwright at module import
    return connect()


def inject_audio_via_js(host_wav: Path) -> dict:
    """Play a WAV file on the host into the active Teams call via
    Web Audio API + RTCPeerConnection track replacement.

    The browser must be on a page with active audio senders (e.g.
    a Teams call). The first call installs the audio-injector
    init script in the browser context; subsequent calls reuse it.
    """
    if not host_wav.exists():
        return {"status": "error", "error": f"file not found: {host_wav}"}
    wav_bytes = host_wav.read_bytes()
    wav_base64 = base64.b64encode(wav_bytes).decode("ascii")

    t0 = time.time()
    try:
        with _connect_browser() as (_, _browser, ctx, page):
            # Install the controller (idempotent).
            ctx.add_init_script(AUDIO_INJECTOR_INIT_SCRIPT)
            # Inject the controller into the *current* page as well
            # (add_init_script only runs on future page loads). This
            # is idempotent too.
            page.evaluate(AUDIO_INJECTOR_INIT_SCRIPT)
            # Speak.
            result = page.evaluate(
                "async (b64) => await window.__teamsSpeak(b64)",
                wav_base64,
            )
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "action": "inject_audio_via_js",
                "file": str(host_wav), "error": f"CDP/playwright error: {e}"}

    duration_s = time.time() - t0
    if not result.get("ok"):
        return {"status": "error", "action": "inject_audio_via_js",
                "file": str(host_wav),
                "duration_s": round(duration_s, 2),
                "js_error": result.get("error"),
                "senders_found": result.get("senders_found"),
                "live_peer_connections": result.get("live_peer_connections"),
                "peer_connections": result.get("peer_connections")}

    return {"status": "ok", "action": "inject_audio_via_js",
            "file": str(host_wav),
            "duration_s": round(duration_s, 2),
            "audio_duration_s": result.get("audio_duration_s"),
            "played_ms": result.get("played_ms"),
            "senders_replaced": result.get("senders_replaced")}


def inject_audio(host_wav: Path, keep_file: bool = False) -> dict:
    """Play a WAV file into the active call via Web Audio API
    track replacement (the primary path). See inject_audio_via_js.
    """
    result = inject_audio_via_js(host_wav)

    if not keep_file and host_wav.parent == DATA_DIR \
            and host_wav.name.startswith("teams-tts-") \
            and host_wav.suffix == ".wav":
        try:
            host_wav.unlink()
        except OSError:
            pass
    return result


def inject_audio_via_paplay(host_wav: Path, keep_file: bool = False) -> dict:
    """Legacy: play a WAV file on the host through the container's
    virtual_mic sink via `paplay`. Only works if a real audio input
    is visible to Chromium (it isn't, in headless mode).
    Kept around for testing the PulseAudio plumbing.
    """
    if not host_wav.exists():
        return {"status": "error", "error": f"file not found: {host_wav}"}
    container_path = _host_to_container_path(host_wav)

    t0 = time.time()
    proc = _docker_compose_exec(
        ["paplay", f"--device={VIRTUAL_MIC_SINK}", str(container_path)],
        timeout=600,
    )
    duration_s = time.time() - t0

    if proc.returncode != 0:
        return {"status": "error", "action": "inject_audio_via_paplay",
                "file": str(host_wav), "container_path": str(container_path),
                "exit_code": proc.returncode, "stderr": proc.stderr.strip(),
                "duration_s": round(duration_s, 2)}
    return {"status": "ok", "action": "inject_audio_via_paplay",
            "file": str(host_wav), "container_path": str(container_path),
            "duration_s": round(duration_s, 2)}


def speak(text: str, voice: str | None = None, keep_file: bool = False) -> dict:
    """Synthesise text with edge-tts and inject it into the active call
    via Web Audio API + RTCPeerConnection track replacement.
    """
    if not text or not text.strip():
        return {"status": "error", "error": "empty text"}
    if len(text) > 1000:
        return {"status": "error", "error": "text too long (cap 1000 chars)"}

    # Generate a unique output path under DATA_DIR.
    _ensure_data_dir()
    short_id = uuid.uuid4().hex[:8]
    out_wav = DATA_DIR / f"teams-tts-{short_id}.wav"

    tts = generate_tts(text, out_wav, voice=voice)
    if tts.get("status") != "ok":
        return tts

    result = inject_audio(out_wav, keep_file=keep_file)
    result["text"] = text
    if voice:
        result["voice"] = voice
    result["tts"] = tts

    # Clean up the intermediate MP3 (the WAV is cleaned up by
    # inject_audio when keep_file is False).
    mp3 = out_wav.with_suffix(".mp3")
    try:
        mp3.unlink()
    except OSError:
        pass

    return result
    result["text"] = text
    if voice:
        result["voice"] = voice
    result["tts"] = tts
    return result


def main() -> None:
    p = argparse.ArgumentParser(
        description="Generate fake media for the browser, and inject audio into the virtual mic",
    )
    p.add_argument("--generate-tone", nargs="?", const="440", metavar="FREQ_HZ",
                   help="Generate a sine tone WAV (default 440 Hz)")
    p.add_argument("--generate-silence", action="store_true",
                   help="Generate a silent WAV")
    p.add_argument("--seconds", type=float, default=5.0,
                   help="Length of generated audio (default 5s)")
    p.add_argument("--tts", metavar="TEXT", help="Synthesise text with edge-tts (writes to file)")
    p.add_argument("--voice", help="edge-tts voice name (e.g. en-US-JennyNeural)")
    p.add_argument("--convert", metavar="SRC", help="Convert audio file to WAV")
    p.add_argument("--video-smpte", action="store_true",
                   help="Render SMPTE color bars as a y4m video loop")
    p.add_argument("--video-seconds", type=float, default=30.0)
    p.add_argument("--output", "-o", help="Output path (default: data-dir standard name)")
    p.add_argument("--list", action="store_true", help="List files in the data dir")

    # New: virtual-mic injection
    p.add_argument("--speak", metavar="TEXT",
                   help="Synthesise TEXT with edge-tts and inject it into the "
                        "active call via Web Audio API (one-shot, no Chromium restart)")
    p.add_argument("--inject-audio", metavar="FILE",
                   help="Inject an existing WAV file into the active call via "
                        "Web Audio API (one-shot)")
    p.add_argument("--inject-via-paplay", metavar="FILE",
                   help="LEGACY: play a WAV through the container's virtual_mic "
                        "sink via paplay. Only useful for testing the PulseAudio "
                        "plumbing; doesn't work in headless Chromium because the "
                        "fake mic is disabled.")
    p.add_argument("--keep-file", action="store_true",
                   help="Don't delete the generated TTS WAV after playback (debugging)")
    p.add_argument("--silent-call", action="store_true",
                   help="Verify the virtual mic is set up (pactl info) and return")

    # Remote-audio capture (for the listener pipeline)
    p.add_argument("--capture-remote", action="store_true",
                   help="Inject __teamsStreamRemote(wsUrl) into the Teams page "
                        "so the listener (running on the host) can receive "
                        "the remote party's audio")
    p.add_argument("--stop-capture-remote", action="store_true",
                   help="Stop the remote-audio capture (close the WebSocket)")
    p.add_argument("--capture-remote-status", action="store_true",
                   help="Show whether remote capture is active in the page")
    p.add_argument("--capture-host", default=None,
                   help="Override the host IP for the remote-capture WebSocket")
    p.add_argument("--capture-port", type=int, default=9224,
                   help="Port for the remote-capture WebSocket (default: 9224)")

    args = p.parse_args()

    if args.list:
        print(json.dumps(list_media(), indent=2))
        return

    if args.silent_call:
        print(json.dumps(verify_silent_call(), indent=2))
        return

    if args.capture_remote:
        print(json.dumps(start_remote_capture(
            ws_port=args.capture_port, host_ip=args.capture_host), indent=2))
        return

    if args.stop_capture_remote:
        print(json.dumps(stop_remote_capture(), indent=2))
        return

    if args.capture_remote_status:
        print(json.dumps(remote_capture_status(), indent=2))
        return

    if args.speak is not None:
        print(json.dumps(speak(args.speak, voice=args.voice,
                               keep_file=args.keep_file), indent=2))
        return

    if args.inject_audio is not None:
        print(json.dumps(inject_audio(Path(args.inject_audio),
                                      keep_file=args.keep_file), indent=2))
        return

    if args.inject_via_paplay is not None:
        print(json.dumps(inject_audio_via_paplay(Path(args.inject_via_paplay),
                                                 keep_file=args.keep_file), indent=2))
        return

    if args.generate_tone is not None:
        out = Path(args.output) if args.output else DEFAULT_AUDIO
        try:
            freq = float(args.generate_tone)
        except ValueError:
            print(json.dumps({"status": "error",
                              "error": f"freq must be a number, got {args.generate_tone!r}"}))
            sys.exit(1)
        print(json.dumps(generate_tone(out, freq_hz=freq, seconds=args.seconds), indent=2))
        return

    if args.generate_silence:
        out = Path(args.output) if args.output else DEFAULT_AUDIO
        print(json.dumps(generate_silence(out, seconds=args.seconds), indent=2))
        return

    if args.tts is not None:
        out = Path(args.output) if args.output else DEFAULT_AUDIO
        print(json.dumps(generate_tts(args.tts, out, voice=args.voice), indent=2))
        return

    if args.convert:
        src = Path(args.convert)
        out = Path(args.output) if args.output else DEFAULT_AUDIO
        print(json.dumps(convert_to_wav(src, out), indent=2))
        return

    if args.video_smpte:
        out = Path(args.output) if args.output else DEFAULT_VIDEO
        print(json.dumps(generate_video_smpte(
            out, seconds=args.video_seconds), indent=2))
        return

    p.print_help()


if __name__ == "__main__":
    main()
