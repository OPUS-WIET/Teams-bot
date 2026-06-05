#!/usr/bin/env python3
"""Generate fake media for the browser, and inject audio into the
container's PulseAudio virtual microphone.

There are no kernel devices, no v4l2 loopback — the running Chromium
uses a PulseAudio null-sink ("virtual_mic") as its real microphone
(see entrypoint.sh). This tool can:

  - generate WAV / MP3 / y4m files (legacy file-based mode, kept for
    debugging and for the `--tts` shortcut that writes a file)
  - INJECT audio into the virtual mic on the live container
    (`--speak`, `--inject-audio`), playing it through Chromium's
    mic → WebRTC → remote party without restarting the browser.
"""

from __future__ import annotations

import argparse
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


def inject_audio(host_wav: Path, keep_file: bool = False) -> dict:
    """Play a WAV file on the host through the container's virtual_mic
    sink via `paplay`. Blocks until paplay exits.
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

    if not keep_file and host_wav.parent == DATA_DIR \
            and host_wav.name.startswith("teams-tts-") \
            and host_wav.suffix == ".wav":
        try:
            host_wav.unlink()
        except OSError:
            pass

    if proc.returncode != 0:
        return {"status": "error", "action": "inject_audio",
                "file": str(host_wav), "container_path": str(container_path),
                "exit_code": proc.returncode, "stderr": proc.stderr.strip(),
                "duration_s": round(duration_s, 2)}
    return {"status": "ok", "action": "inject_audio",
            "file": str(host_wav), "container_path": str(container_path),
            "duration_s": round(duration_s, 2)}


def speak(text: str, voice: str | None = None, keep_file: bool = False) -> dict:
    """Synthesise text with edge-tts and inject it into the virtual mic."""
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

    # Clean up the intermediate MP3 (the WAV is also deleted by
    # inject_audio when keep_file is False; the MP3 is always removed
    # since the user only asked for the audio to play, not the file).
    mp3 = out_wav.with_suffix(".mp3")
    try:
        mp3.unlink()
    except OSError:
        pass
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
                   help="Synthesise TEXT with edge-tts and play it through the "
                        "container's virtual mic (one-shot, no Chromium restart)")
    p.add_argument("--inject-audio", metavar="FILE",
                   help="Play an existing WAV file through the virtual mic (one-shot)")
    p.add_argument("--keep-file", action="store_true",
                   help="Don't delete the generated TTS WAV after playback (debugging)")
    p.add_argument("--silent-call", action="store_true",
                   help="Verify the virtual mic is set up (pactl info) and return")

    args = p.parse_args()

    if args.list:
        print(json.dumps(list_media(), indent=2))
        return

    if args.silent_call:
        print(json.dumps(verify_silent_call(), indent=2))
        return

    if args.speak is not None:
        print(json.dumps(speak(args.speak, voice=args.voice,
                               keep_file=args.keep_file), indent=2))
        return

    if args.inject_audio is not None:
        print(json.dumps(inject_audio(Path(args.inject_audio),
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
