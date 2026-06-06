#!/usr/bin/env python3
"""Listen to remote-party audio in a Teams call, transcribe it with
Vosk, and write transcripts to data/transcripts/.

How it fits in:

  ┌──────────────────────────────────────────────────────────┐
  │ HOST                                                      │
  │  ┌────────────────────┐    ┌────────────────────────┐    │
  │  │  tool listener     │    │  tool transcribe       │    │
  │  │  --start           │    │  --get-latest          │    │
  │  │                    │    │                        │    │
  │  │  WebSocket :9224 ◀─┼────│  (existing, no change) │    │
  │  │  VAD (webrtcvad)   │    │                        │    │
  │  │  Vosk              │    │                        │    │
  │  │       │            │    │                        │    │
  │  │       ▼            │    │                        │    │
  │  │  data/transcripts/ ├──▶ │  picks up files        │    │
  │  └────────────────────┘    └────────────────────────┘    │
  └──────────────────────────────────────────────────────────┘
              ▲
              │ WebSocket (host.docker.internal:9224)
              │
  ┌───────────┴──────────────────────────────────────────────┐
  │  CONTAINER (Chromium, Teams page)                          │
  │  __teamsStreamRemote("ws://host.docker.internal:9224")    │
  │  Taps every RTCPeerConnection audio receiver and streams   │
  │  16 kHz mono Int16 PCM as base64 over WebSocket.         │
  └────────────────────────────────────────────────────────────┘

Usage:
  tool listener --setup                    # one-time: download Vosk model
  tool listener --start                    # start the listener
  tool listener --status                   # is it running?
  tool listener --stop                     # stop it

The listener is a long-running process. The user typically runs it
in a separate terminal (or backgrounded with `&` / `nohup`).
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import json
import math
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
import zipfile
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

PROJECT_ROOT: Path = Path(__file__).resolve().parent.parent
DATA_DIR: Path = Path(os.environ.get("TEAMS_DATA_DIR", str(PROJECT_ROOT / "data")))
LOG_DIR: Path = Path(os.environ.get("TEAMS_LOGS_DIR", str(PROJECT_ROOT / "logs")))
TRANSCRIPTS_DIR: Path = DATA_DIR / "transcripts"
MODELS_DIR: Path = DATA_DIR / "vosk-models"
PID_FILE: Path = DATA_DIR / "listener.pid"
LOG_FILE: Path = LOG_DIR / "listener.log"

# Default Vosk model (English, lgraph = 128MB, balanced speed/accuracy).
# Other models: https://alphacephei.com/vosk/models
DEFAULT_VOSK_MODEL = "vosk-model-en-us-0.22-lgraph"
DEFAULT_VOSK_MODEL_URL = (
    "https://alphacephei.com/vosk/models/" + DEFAULT_VOSK_MODEL + ".zip"
)

# Audio config (must match what __teamsStreamRemote sends: 16k mono Int16).
SAMPLE_RATE = 16000
SAMPLE_WIDTH = 2  # bytes per sample (Int16)
CHANNELS = 1

# VAD config
VAD_FRAME_MS = 30                       # webrtcvad frame duration
VAD_FRAME_BYTES = SAMPLE_RATE * VAD_FRAME_MS // 1000 * SAMPLE_WIDTH  # 960
VAD_SILENCE_FRAMES_TO_END = int(1500 / VAD_FRAME_MS)   # 1.5s of silence ends segment
VAD_MIN_SPEECH_FRAMES = int(200 / VAD_FRAME_MS)       # 200ms minimum speech
VAD_MAX_SEGMENT_S = 30.0                                # 30s hard cap on segment length


# ---------------------------------------------------------------------------
# Model download / discovery
# ---------------------------------------------------------------------------

def find_vosk_model(name: str = DEFAULT_VOSK_MODEL) -> Optional[Path]:
    """Return the path to an extracted Vosk model, or None if not present."""
    candidate = MODELS_DIR / name
    if (candidate / "am" / "final.mdl").exists() or (candidate / "conf" / "model.conf").exists():
        return candidate
    # Some models have a different structure (small models)
    if (candidate / "model").exists():
        return candidate / "model"
    return None


def download_vosk_model(name: str = DEFAULT_VOSK_MODEL,
                        url: str = DEFAULT_VOSK_MODEL_URL) -> dict:
    """Download a Vosk model zip and extract it under MODELS_DIR."""
    MODELS_DIR.mkdir(parents=True, exist_ok=True)
    target = MODELS_DIR / name
    if find_vosk_model(name) is not None:
        return {"status": "ok", "action": "model_already_present", "path": str(target)}

    zip_path = MODELS_DIR / f"{name}.zip"
    print(f"[listener] downloading {url}", file=sys.stderr, flush=True)
    try:
        with urllib.request.urlopen(url, timeout=300) as resp, open(zip_path, "wb") as f:
            shutil.copyfileobj(resp, f)
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "error": f"download failed: {e}"}

    print(f"[listener] extracting to {target}", file=sys.stderr, flush=True)
    try:
        with zipfile.ZipFile(zip_path, "r") as zf:
            zf.extractall(MODELS_DIR)
    except Exception as e:  # noqa: BLE001
        return {"status": "error", "error": f"extract failed: {e}"}

    zip_path.unlink(missing_ok=True)
    found = find_vosk_model(name)
    if found is None:
        return {"status": "error", "error": "extraction finished but model not found"}
    return {"status": "ok", "action": "model_downloaded", "path": str(found)}


# ---------------------------------------------------------------------------
# Per-client transcription state
# ---------------------------------------------------------------------------

@dataclass
class Segment:
    pcm: bytearray
    start_t: float
    last_speech_t: float
    text: str = ""


class Transcriber:
    """Per-WebSocket-connection: VAD + Vosk + file writer."""

    def __init__(self, model_path: Path, vad_mode: int = 2):
        import webrtcvad
        from vosk import KaldiRecognizer, Model, SetLogLevel

        # Silence Vosk's chatty C++ logs.
        SetLogLevel(-1)

        self.vad = webrtcvad.Vad(vad_mode)
        self.vad_mode = vad_mode
        self.model = Model(str(model_path))
        self.sample_rate = SAMPLE_RATE
        self.recognizer_factory = lambda: KaldiRecognizer(self.model, self.sample_rate)
        # Recognizer is created per-segment (so we can finalize each).
        self.recognizer = self.recognizer_factory()

        self.current: Optional[Segment] = None
        self.in_segment = False
        self.silence_frames = 0
        self.segment_start_t = 0.0
        self.last_final_text = ""

    def feed(self, pcm_bytes: bytes, recv_t: float) -> list[dict]:
        """Feed a chunk of 16 kHz mono Int16 PCM. Returns a list of
        final-transcript events (empty most of the time)."""
        events = []
        # Process in VAD-sized frames. If the chunk isn't frame-aligned,
        # we accumulate the leftover in self._vad_buffer.
        buf = getattr(self, "_vad_buffer", b"") + pcm_bytes
        events_out = []

        while len(buf) >= VAD_FRAME_BYTES:
            frame = buf[:VAD_FRAME_BYTES]
            buf = buf[VAD_FRAME_BYTES:]
            self._vad_buffer = buf

            try:
                is_speech = self.vad.is_speech(frame, SAMPLE_RATE)
            except Exception:
                is_speech = False

            # Feed ALL audio to Vosk (it uses its own internal state
            # and the final AcceptWaveform returns the segment text).
            if self.recognizer.AcceptWaveform(frame):
                res = json.loads(self.recognizer.Result())
                if res.get("text"):
                    self.last_final_text = res["text"]
                    if self.current is not None:
                        self.current.text += " " + res["text"]

            if is_speech:
                if not self.in_segment:
                    self.in_segment = True
                    self.current = Segment(pcm=bytearray(), start_t=recv_t,
                                           last_speech_t=recv_t)
                    self.segment_start_t = recv_t
                self.silence_frames = 0
                if self.current is not None:
                    self.current.pcm.extend(frame)
                    self.current.last_speech_t = recv_t
            else:
                if self.in_segment:
                    self.silence_frames += 1
                    if self.current is not None:
                        self.current.pcm.extend(frame)
                    # End the segment if we've had enough silence OR
                    # if the segment is too long.
                    enough_silence = self.silence_frames >= VAD_SILENCE_FRAMES_TO_END
                    too_long = (recv_t - self.segment_start_t) >= VAD_MAX_SEGMENT_S
                    enough_speech = self.silence_frames > VAD_MIN_SPEECH_FRAMES
                    if (enough_silence or too_long) and enough_speech:
                        events_out.extend(self._finalize_segment())
                # else: still in pre-speech silence, ignore

        self._vad_buffer = buf
        return events_out

    def _finalize_segment(self) -> list[dict]:
        """Close the current segment, write its transcript to disk."""
        if self.current is None:
            return []
        # Flush Vosk's tail.
        try:
            tail = json.loads(self.recognizer.FinalResult())
        except Exception:
            tail = {}
        if tail.get("text"):
            self.current.text += " " + tail["text"]
        text = (self.current.text or self.last_final_text or "").strip()
        if not text:
            self.current = None
            self.in_segment = False
            self.silence_frames = 0
            return []

        ts = time.strftime("%Y%m%d-%H%M%S")
        TRANSCRIPTS_DIR.mkdir(parents=True, exist_ok=True)
        path = TRANSCRIPTS_DIR / f"transcript-{ts}.txt"
        # If a file with this exact timestamp already exists, suffix it.
        suffix = 0
        while path.exists():
            suffix += 1
            path = TRANSCRIPTS_DIR / f"transcript-{ts}-{suffix}.txt"
        path.write_text(text + "\n", encoding="utf-8")

        event = {
            "status": "ok",
            "action": "transcript",
            "file": path.name,
            "timestamp": ts,
            "text": text,
            "duration_s": round(self.current.last_speech_t - self.current.start_t, 2),
        }
        self._log_event(event)

        self.current = None
        self.in_segment = False
        self.silence_frames = 0
        # New recognizer for the next segment.
        self.recognizer = self.recognizer_factory()
        return [event]

    def flush(self) -> list[dict]:
        """Force-end any in-progress segment (e.g. on client disconnect)."""
        if self.in_segment:
            return self._finalize_segment()
        return []

    def _log_event(self, event: dict) -> None:
        try:
            LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
            with LOG_FILE.open("a", encoding="utf-8") as f:
                f.write(json.dumps(event, ensure_ascii=False) + "\n")
        except Exception:  # noqa: BLE001
            pass


# ---------------------------------------------------------------------------
# System-level capture: spawn `parec` and pipe its PCM to a Transcriber.
# This is the fallback path when the page's WebSocket can't reach us
# (e.g. due to mixed-content rules).
# ---------------------------------------------------------------------------

def _system_capture(model_path: Path, vad_mode: int,
                    sink_monitor: str, rate: int) -> int:
    """Spawn parec on the given sink monitor and stream its PCM to a
    Transcriber. Runs in the foreground; Ctrl-C to stop.
    """
    import subprocess

    # parec args: raw 16 kHz mono Int16 LE, the format Vosk / webrtcvad want
    cmd = [
        "parec",
        f"--device={sink_monitor}",
        f"--rate={rate}",
        "--channels=1",
        "--format=s16le",
    ]
    print(f"[listener] system capture: {' '.join(cmd)}", file=sys.stderr, flush=True)

    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    transcriber = Transcriber(model_path, vad_mode=vad_mode)

    try:
        assert proc.stdout is not None
        # Read in VAD-sized frames
        while True:
            frame = proc.stdout.read(VAD_FRAME_BYTES)
            if not frame:
                break
            events = transcriber.feed(frame, time.time())
            for ev in events:
                print(json.dumps(ev, ensure_ascii=False), flush=True)
    except KeyboardInterrupt:
        print("[listener] interrupted, flushing...", file=sys.stderr, flush=True)
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                proc.kill()
        for ev in transcriber.flush():
            print(json.dumps(ev, ensure_ascii=False), flush=True)
    return 0


# ---------------------------------------------------------------------------
# WebSocket server
# ---------------------------------------------------------------------------

async def handle_client(ws, model_path: Path, vad_mode: int) -> None:
    transcriber = Transcriber(model_path, vad_mode=mode) if (mode := vad_mode) else Transcriber(model_path)
    peer = (ws.remote_address[0] if ws.remote_address else "?")
    print(f"[listener] client connected: {peer}", file=sys.stderr, flush=True)
    try:
        async for raw in ws:
            if isinstance(raw, str):
                try:
                    msg = json.loads(raw)
                except Exception:
                    continue
            else:
                # Binary frame: treat as raw PCM (s16le 16k mono).
                events = transcriber.feed(bytes(raw), time.time())
                for ev in events:
                    print(json.dumps(ev, ensure_ascii=False), flush=True)
                continue
            # JSON frame
            pcm_b64 = msg.get("pcm")
            if not pcm_b64:
                continue
            try:
                pcm = base64.b64decode(pcm_b64)
            except Exception:
                continue
            events = transcriber.feed(pcm, time.time())
            for ev in events:
                print(json.dumps(ev, ensure_ascii=False), flush=True)
    except Exception as e:  # noqa: BLE001
        print(f"[listener] client error: {e}", file=sys.stderr, flush=True)
    finally:
        for ev in transcriber.flush():
            print(json.dumps(ev, ensure_ascii=False), flush=True)
        print(f"[listener] client disconnected: {peer}", file=sys.stderr, flush=True)


async def serve(host: str, port: int, model_path: Path, vad_mode: int) -> None:
    import websockets
    async def handler(ws):
        await handle_client(ws, model_path, vad_mode)
    print(f"[listener] WebSocket server on ws://{host}:{port}", file=sys.stderr, flush=True)
    async with websockets.serve(handler, host, port, max_size=8 * 1024 * 1024):
        await asyncio.Future()  # run forever


# ---------------------------------------------------------------------------
# Daemon / PID management
# ---------------------------------------------------------------------------

def _is_running() -> Optional[int]:
    if not PID_FILE.exists():
        return None
    try:
        pid = int(PID_FILE.read_text().strip())
    except Exception:
        return None
    try:
        os.kill(pid, 0)
        return pid
    except ProcessLookupError:
        PID_FILE.unlink(missing_ok=True)
        return None
    except PermissionError:
        return pid  # exists but owned by another user


def start_listener(args) -> dict:
    pid = _is_running()
    if pid is not None:
        return {"status": "error", "error": f"already running (pid {pid})"}

    model = find_vosk_model(args.vosk_model)
    if model is None:
        # Auto-download.
        print(f"[listener] model {args.vosk_model} not found; downloading...",
              file=sys.stderr, flush=True)
        dl = download_vosk_model(args.vosk_model)
        if dl.get("status") != "ok":
            return dl
        model = Path(dl["path"])

    # Spawn ourselves as a daemon, writing logs to LOG_FILE.
    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    LOG_FILE.touch()

    cmd = [sys.executable, str(Path(__file__).resolve()),
           "--_internal-run",
           "--host", args.host, "--port", str(args.port),
           "--vosk-model", str(model), "--vad-mode", str(args.vad_mode),
           "--log-file", str(LOG_FILE)]
    log_fp = open(LOG_FILE, "ab", buffering=0)
    proc = subprocess.Popen(cmd, stdout=log_fp, stderr=log_fp,
                            stdin=subprocess.DEVNULL,
                            start_new_session=True, close_fds=True)
    PID_FILE.write_text(str(proc.pid))
    return {"status": "ok", "action": "started", "pid": proc.pid,
            "port": args.port, "model": str(model)}


def stop_listener() -> dict:
    pid = _is_running()
    if pid is None:
        return {"status": "error", "error": "not running"}
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        PID_FILE.unlink(missing_ok=True)
        return {"status": "ok", "action": "already_dead"}
    # Wait up to 3s.
    for _ in range(30):
        time.sleep(0.1)
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            PID_FILE.unlink(missing_ok=True)
            return {"status": "ok", "action": "stopped", "pid": pid}
    return {"status": "error", "error": f"still running after SIGTERM (pid {pid})"}


def status_listener() -> dict:
    pid = _is_running()
    return {"status": "ok", "running": pid is not None, "pid": pid,
            "log_file": str(LOG_FILE), "transcripts_dir": str(TRANSCRIPTS_DIR)}


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def main() -> None:
    p = argparse.ArgumentParser(
        description="Capture remote audio from a Teams call, transcribe with Vosk, "
                    "write to data/transcripts/",
    )
    g = p.add_mutually_exclusive_group()
    g.add_argument("--start", action="store_true",
                   help="Start the listener as a background daemon")
    g.add_argument("--stop", action="store_true",
                   help="Stop the running listener")
    g.add_argument("--status", action="store_true",
                   help="Show whether the listener is running")
    g.add_argument("--setup", action="store_true",
                   help="Download the default Vosk model (one-time)")
    g.add_argument("--capture-system", action="store_true",
                   help="Run in the foreground: spawn `parec` on virtual_speaker.monitor "
                        "and stream its PCM to Vosk. Use this when the page-side "
                        "WebSocket capture doesn't work (e.g. mixed-content blocks).")
    p.add_argument("--sink-monitor", default="virtual_speaker.monitor",
                   help="PulseAudio sink monitor to capture from "
                        "(default: virtual_speaker.monitor)")

    p.add_argument("--host", default="0.0.0.0",
                   help="Host to bind the WebSocket server to (default: 0.0.0.0)")
    p.add_argument("--port", type=int, default=9224,
                   help="Port for the WebSocket server (default: 9224)")
    p.add_argument("--vosk-model", default=DEFAULT_VOSK_MODEL,
                   help=f"Vosk model name (default: {DEFAULT_VOSK_MODEL})")
    p.add_argument("--vad-mode", type=int, default=2, choices=[0, 1, 2, 3],
                   help="webrtcvad aggressiveness (0=least, 3=most; default: 2)")

    # Internal: invoked by start_listener's Popen.
    p.add_argument("--_internal-run", action="store_true",
                   help=argparse.SUPPRESS)
    p.add_argument("--log-file", help=argparse.SUPPRESS)
    args = p.parse_args()

    if args.setup:
        result = download_vosk_model(args.vosk_model)
        print(json.dumps(result, indent=2))
        return

    if args.status:
        print(json.dumps(status_listener(), indent=2))
        return

    if args.stop:
        print(json.dumps(stop_listener(), indent=2))
        return

    if args.start:
        print(json.dumps(start_listener(args), indent=2))
        return

    if args._internal_run:
        # We're the daemon process. Run the server.
        model_path = Path(args.vosk_model)
        # Set up signal handlers for graceful shutdown.
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        for sig in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(sig, loop.stop)
        try:
            loop.run_until_complete(serve(args.host, args.port, model_path, args.vad_mode))
        finally:
            loop.close()
        return

    if args.capture_system:
        # Foreground: spawn parec, pipe PCM to Transcriber.
        model = find_vosk_model(args.vosk_model)
        if model is None:
            dl = download_vosk_model(args.vosk_model)
            if dl.get("status") != "ok":
                print(json.dumps(dl, indent=2))
                return
            model = Path(dl["path"])
        sys.exit(_system_capture(model, args.vad_mode,
                                 args.sink_monitor, SAMPLE_RATE))

    p.print_help()


if __name__ == "__main__":
    main()
