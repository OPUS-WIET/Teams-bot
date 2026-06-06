#!/usr/bin/env python3
"""Watch a directory of transcription files.

External process (e.g., a Whisper-based transcriber) drops text files
named ``transcript-YYYYMMDD-HHMMSS.txt`` into
``data/transcripts/``. This tool returns the latest one (or watches
the directory continuously) so the LLM can read what the remote
party just said, reason about it, and call ``tool stream --speak``
to inject a response.

Commands:
  --get-latest             Return the most recent file's content
                           (lexicographic max). The default LLM-loop
                           step.
  --follow [--interval N]  Continuously poll; print a new JSON line
                           whenever the latest file changes.
                           Ctrl-C to stop. Designed to be run in a
                           background terminal or driven by an
                           orchestrator loop.
  --list                   List all files in the directory, oldest
                           first. Diagnostic.

No "mark read" semantics — the latest file is the latest file
(by filesystem mtime, not by filename, so transcripts written by
processes in different timezones are still ordered correctly).
If the LLM is re-prompted, it should compare the returned filename
against the one it last acted on (tracked in conversation context)
and only respond when they differ.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path

PROJECT_ROOT: Path = Path(__file__).resolve().parent.parent
DATA_DIR: Path = Path(os.environ.get("TEAMS_DATA_DIR", str(PROJECT_ROOT / "data")))
TRANSCRIPTS_DIR: Path = DATA_DIR / "transcripts"


def _ensure_dir() -> None:
    TRANSCRIPTS_DIR.mkdir(parents=True, exist_ok=True)


def _parse_timestamp(name: str) -> str:
    """Extract the YYYYMMDD-HHMMSS suffix from a transcript filename."""
    # transcript-20260605-143105.txt -> 20260605-143105
    stem = name.removesuffix(".txt")
    if stem.startswith("transcript-"):
        return stem[len("transcript-"):]
    return stem


def get_latest() -> dict:
    """Return the most recent transcript file's content.

    Files are sorted by filesystem mtime (not filename) so transcripts
    written by processes running in a different timezone (e.g. the
    container's UTC vs the host's CEST) are still ordered correctly.
    """
    _ensure_dir()
    files = list(TRANSCRIPTS_DIR.glob("transcript-*.txt"))
    if not files:
        return {
            "status": "ok",
            "file": None,
            "timestamp": None,
            "text": None,
            "message": "no transcripts yet (directory is empty)",
        }

    latest = max(files, key=lambda p: p.stat().st_mtime)
    text = latest.read_text(encoding="utf-8", errors="replace").rstrip("\n")
    stat = latest.stat()
    return {
        "status": "ok",
        "file": latest.name,
        "timestamp": _parse_timestamp(latest.name),
        "text": text,
        "size_bytes": stat.st_size,
        "modified_iso": time.strftime("%Y-%m-%dT%H:%M:%SZ",
                                      time.gmtime(stat.st_mtime)),
    }


def list_all() -> dict:
    """List all transcript files, oldest first."""
    _ensure_dir()
    files = sorted(p for p in TRANSCRIPTS_DIR.glob("transcript-*.txt"))
    items = [
        {
            "file": f.name,
            "timestamp": _parse_timestamp(f.name),
            "size_bytes": f.stat().st_size,
        }
        for f in files
    ]
    return {"status": "ok", "count": len(items), "files": items}


def follow(interval: float) -> int:
    """Continuously poll and print the latest whenever it changes.
    Returns 0 on graceful Ctrl-C exit, 1 on other errors.
    """
    _ensure_dir()
    last_file: str | None = None
    try:
        while True:
            try:
                latest = get_latest()
                if latest.get("file") and latest["file"] != last_file:
                    print(json.dumps(latest, ensure_ascii=False), flush=True)
                    last_file = latest["file"]
            except Exception as e:  # noqa: BLE001
                # Don't let a transient I/O error kill the loop.
                print(json.dumps({"status": "error", "error": str(e)}),
                      file=sys.stderr, flush=True)
            time.sleep(interval)
    except KeyboardInterrupt:
        return 0


def main() -> None:
    p = argparse.ArgumentParser(
        description="Watch a directory of transcription files (latest = most recent by mtime)",
    )
    g = p.add_mutually_exclusive_group()
    g.add_argument("--get-latest", action="store_true",
                   help="Return the most recent file's content (one-shot)")
    g.add_argument("--follow", action="store_true",
                   help="Continuously poll; print JSON when latest file changes")
    g.add_argument("--list", action="store_true",
                   help="List all files in the directory, oldest first")
    p.add_argument("--interval", type=float, default=2.0,
                   help="Polling interval for --follow in seconds (default: 2)")
    args = p.parse_args()

    if args.get_latest:
        print(json.dumps(get_latest(), ensure_ascii=False, indent=2))
        return

    if args.list:
        print(json.dumps(list_all(), ensure_ascii=False, indent=2))
        return

    if args.follow:
        sys.exit(follow(args.interval))

    p.print_help()


if __name__ == "__main__":
    main()
