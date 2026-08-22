#!/usr/bin/env python3
"""
Tool for managing the fake video source used by Chromium's
--use-file-for-fake-video-capture flag.

This replaces the fragile track-replacement approach (video_stream.py)
with Chromium's native fake video device, which is reliable and
works at the device level for any WebRTC application (Teams, Meet, etc.).

Usage:
  tool video_source --set data/my_video.mp4    # Convert MP4 to Y4M and set as fake video (requires Chromium restart)
  tool video_source --reset                    # Reset to default test pattern
  tool video_source --status                   # Show current fake video file
"""

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path


DATA_DIR = Path(os.environ.get("TEAMS_DATA_DIR", "/data"))
DEFAULT_VIDEO = DATA_DIR / "fake-video.y4m"
DEFAULT_PATTERN = "testsrc=duration=30:size=1280x720:rate=30"


def run_ffmpeg(args, capture_output=False):
    """Run ffmpeg with the given arguments."""
    cmd = ["ffmpeg", "-y", *args]
    result = subprocess.run(cmd, capture_output=capture_output, text=True)
    return result


def convert_to_y4m(input_path: Path, output_path: Path, duration: int = None) -> dict:
    """Convert any video file to Y4M format for Chromium fake video capture."""
    # Build ffmpeg command
    # Use testsrc if duration is specified (for generating patterns)
    # Otherwise convert the input file
    if duration and input_path is None:
        # Generate test pattern for the specified duration
        filter_spec = f"testsrc=duration={duration}:size=1280x720:rate=30"
        cmd_args = ["-f", "lavfi", "-i", filter_spec]
    else:
        if input_path is None or not input_path.exists():
            return {"status": "error", "error": f"Input file not found: {input_path}"}
        cmd_args = ["-i", str(input_path)]

    cmd_args += [
        "-pix_fmt", "yuv420p",
        "-f", "yuv4mpegpipe",
        str(output_path)
    ]

    result = run_ffmpeg(cmd_args, capture_output=True)

    if result.returncode != 0:
        return {
            "status": "error",
            "error": f"ffmpeg conversion failed: {result.stderr}"
        }

    # Get file info
    stat = output_path.stat()
    return {
        "status": "ok",
        "output": str(output_path),
        "size_bytes": stat.st_size,
    }


def generate_default_y4m(output_path: Path, duration: int = 30) -> dict:
    """Generate a default test pattern Y4M file."""
    return convert_to_y4m(None, output_path, duration=duration)


def check_v4l2_status() -> dict:
    """Check v4l2loopback device status."""
    v4l2_device = os.environ.get("V4L2_DEVICE", "/dev/video10")
    device_path = Path(v4l2_device)
    
    info = {"v4l2_device": v4l2_device, "exists": device_path.exists()}
    
    if device_path.exists():
        # Get device info via v4l2-ctl
        try:
            result = subprocess.run(
                ["v4l2-ctl", "--device", v4l2_device, "--info"],
                capture_output=True, text=True, timeout=5
            )
            info["v4l2_info"] = result.stdout
            if "Teams Virtual Cam" in result.stdout:
                info["card_label"] = "Teams Virtual Cam"
        except Exception as e:
            info["v4l2_info_error"] = str(e)
        
        # Check if ffmpeg feed is running
        try:
            result = subprocess.run(
                ["pgrep", "-f", f"ffmpeg.*{v4l2_device}"],
                capture_output=True, text=True
            )
            info["feed_running"] = result.returncode == 0
            info["feed_pids"] = result.stdout.strip().split() if result.stdout.strip() else []
        except Exception as e:
            info["feed_check_error"] = str(e)
    
    return info


def get_video_info(y4m_path: Path) -> dict:
    """Get information about a Y4M file."""
    if not y4m_path.exists():
        return {"exists": False}

    stat = y4m_path.stat()
    # Read the Y4M header to get dimensions and frame rate
    try:
        with open(y4m_path, "rb") as f:
            header = f.readline().decode("ascii", errors="ignore").strip()
        # Y4M header format: YUV4MPEG2 W1280 H720 F30:1 Ip A0:0 C420
        info = {"header": header}
        for part in header.split():
            if part.startswith("W"):
                info["width"] = int(part[1:])
            elif part.startswith("H"):
                info["height"] = int(part[1:])
            elif part.startswith("F"):
                info["framerate"] = part[1:]
    except Exception as e:
        info = {"header": "unreadable", "error": str(e)}

    info["exists"] = True
    info["path"] = str(y4m_path)
    info["size_bytes"] = stat.st_size
    return info


def restart_chromium() -> dict:
    """Signal the supervisor to restart Chromium by killing the process."""
    # The supervisor in entrypoint.sh will restart Chromium automatically
    # when it detects the process has died.
    try:
        # Find the chromium process
        result = subprocess.run(
            ["pkill", "-f", "chromium.*--remote-debugging-port"],
            capture_output=True
        )
        return {
            "status": "ok",
            "message": "Chromium restart signaled (supervisor will restart it)",
            "pkill_returncode": result.returncode
        }
    except Exception as e:
        return {"status": "error", "error": f"Failed to signal restart: {e}"}


def main():
    p = argparse.ArgumentParser(
        description="Manage the fake video source for Chromium's --use-file-for-fake-video-capture"
    )
    p.add_argument("--set", metavar="FILE", help="Set fake video from FILE (MP4, WebM, etc.) - converts to Y4M")
    p.add_argument("--reset", action="store_true", help="Reset to default test pattern")
    p.add_argument("--status", action="store_true", help="Show current fake video file info")
    p.add_argument("--v4l2-status", action="store_true", help="Show v4l2loopback device status")
    p.add_argument("--duration", type=int, default=30, help="Duration in seconds for generated content (default: 30)")
    p.add_argument("--restart", action="store_true", help="Restart Chromium after changing video")

    args = p.parse_args()

    if args.status:
        info = get_video_info(DEFAULT_VIDEO)
        # Also include v4l2 status
        v4l2_info = check_v4l2_status()
        info["v4l2"] = v4l2_info
        print(json.dumps(info, indent=2))
        return

    if args.v4l2_status:
        info = check_v4l2_status()
        print(json.dumps(info, indent=2))
        return

    if args.reset:
        result = generate_default_y4m(DEFAULT_VIDEO, args.duration)
        print(json.dumps(result, indent=2))
        if args.restart and result.get("status") == "ok":
            print(json.dumps(restart_chromium(), indent=2))
        return

    if args.set:
        input_path = Path(args.set)
        result = convert_to_y4m(input_path, DEFAULT_VIDEO)
        print(json.dumps(result, indent=2))
        if args.restart and result.get("status") == "ok":
            print(json.dumps(restart_chromium(), indent=2))
        return

    p.print_help()


if __name__ == "__main__":
    main()