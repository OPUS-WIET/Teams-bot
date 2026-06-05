#!/usr/bin/env python3
"""Generate fake media for the browser.

There are no kernel devices, no PulseAudio sinks, no v4l2 loopback — the
running Chromium is launched with fake media flags and reads media from
files we generate here. The entrypoint already gave Chromium a default
fake audio file (/data/fake-audio.wav). This tool lets you regenerate it
(with TTS, a sine tone, or a sample audio file) or generate a fake video
loop.

The actual change of audio file in a *running* browser requires a Chromium
restart with a new --use-file-for-fake-audio-capture flag. This tool
generates the files; a separate `tool browser --restart` (planned) will
reload Chromium. We do not auto-restart here — that would surprise Pi.
"""

from __future__ import annotations

import argparse
import json
import math
import shutil
import struct
import subprocess
import sys
import wave
from pathlib import Path

PROJECT_ROOT: Path = Path(__file__).resolve().parent.parent
DATA_DIR: Path = Path(__import__("os").environ.get("TEAMS_DATA_DIR", str(PROJECT_ROOT / "data")))
DEFAULT_AUDIO: Path = DATA_DIR / "fake-audio.wav"
DEFAULT_VIDEO: Path = DATA_DIR / "fake-video.y4m"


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


def main() -> None:
    p = argparse.ArgumentParser(description="Generate fake media for the browser")
    p.add_argument("--generate-tone", nargs="?", const="440", metavar="FREQ_HZ",
                   help="Generate a sine tone WAV (default 440 Hz)")
    p.add_argument("--generate-silence", action="store_true",
                   help="Generate a silent WAV")
    p.add_argument("--seconds", type=float, default=5.0,
                   help="Length of generated audio (default 5s)")
    p.add_argument("--tts", metavar="TEXT", help="Synthesise text with edge-tts")
    p.add_argument("--voice", help="edge-tts voice name (e.g. en-US-JennyNeural)")
    p.add_argument("--convert", metavar="SRC", help="Convert audio file to WAV")
    p.add_argument("--video-smpte", action="store_true",
                   help="Render SMPTE color bars as a y4m video loop")
    p.add_argument("--video-seconds", type=float, default=30.0)
    p.add_argument("--output", "-o", help="Output path (default: data-dir standard name)")
    p.add_argument("--list", action="store_true", help="List files in the data dir")
    args = p.parse_args()

    if args.list:
        print(json.dumps(list_media(), indent=2))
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
