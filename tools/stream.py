#!/usr/bin/env python3
"""Audio/Video streaming tool for virtual devices."""

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

VIRTUAL_CAM_DEVICE = os.environ.get("VIRTUAL_CAM_DEVICE", "/dev/video10")
VIRTUAL_MIC_NAME = os.environ.get("VIRTUAL_MIC_NAME", "teams_virtual_mic")


def detect_audio_system():
    """Detect PulseAudio or PipeWire."""
    try:
        result = subprocess.run(
            ["pactl", "info"],
            capture_output=True, text=True, timeout=5
        )
        if "PipeWire" in result.stdout:
            return "pipewire"
        return "pulse"
    except:
        return "pulse"


def stream_video_to_v4l2(video_file, device=VIRTUAL_CAM_DEVICE, loop=False):
    """Stream video to v4l2loopback device using ffmpeg."""
    if not Path(device).exists():
        return {"status": "error", "error": f"Device {device} not found. Run setup_virtual_devices.sh first."}
    
    if not Path(video_file).exists():
        return {"status": "error", "error": f"Video file not found: {video_file}"}
    
    loop_flag = ["-stream_loop", "-1"] if loop else []
    
    cmd = [
        "ffmpeg", "-re", "-stream_loop", "-1" if loop else "0",
        "-i", video_file,
        "-vf", "format=yuv420p",
        "-f", "v4l2",
        "-pix_fmt", "yuv420p",
        device
    ]
    
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return {"status": "ok", "action": "start_video", "source": video_file, "device": device, "pid": proc.pid}
    except Exception as e:
        return {"status": "error", "error": str(e)}


def stream_image_to_v4l2(image_file, device=VIRTUAL_CAM_DEVICE):
    """Stream a static image as video to v4l2loopback device."""
    if not Path(device).exists():
        return {"status": "error", "error": f"Device {device} not found"}
    
    if not Path(image_file).exists():
        return {"status": "error", "error": f"Image file not found: {image_file}"}
    
    # Use v4l2loopbackctl if available, otherwise ffmpeg with loop
    cmd = [
        "ffmpeg", "-re",
        "-loop", "1",
        "-i", image_file,
        "-f", "v4l2",
        "-pix_fmt", "yuv420p",
        device
    ]
    
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return {"status": "ok", "action": "start_image", "source": image_file, "device": device, "pid": proc.pid}
    except Exception as e:
        return {"status": "error", "error": str(e)}


def stop_stream(device=VIRTUAL_CAM_DEVICE):
    """Stop streaming to a v4l2 device by killing ffmpeg processes."""
    try:
        subprocess.run(["pkill", "-f", f"v4l2.* {device}"], check=True)
        return {"status": "ok", "action": "stop", "device": device}
    except subprocess.CalledProcessError:
        return {"status": "ok", "action": "stop", "note": "No process found"}


def setup_virtual_mic():
    """Setup virtual microphone based on audio system."""
    audio = detect_audio_system()
    
    if audio == "pipewire":
        # Create null sink for PipeWire
        cmd = [
            "pw-cli", "create", "node", "Adapter",
            "{factory.name=passthrough}"
        ]
    else:
        # Create null sink for PulseAudio
        cmd = [
            "pactl", "load-module", "module-null-sink",
            f"sink_name={VIRTUAL_MIC_NAME}",
            "sink_properties=device.description=TeamsVirtualMic"
        ]
    
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        return {"status": "ok", "audio_system": audio, "output": result.stdout.strip()}
    except Exception as e:
        return {"status": "error", "error": str(e)}


def stream_audio_file(audio_file, mic_name=VIRTUAL_MIC_NAME):
    """Stream audio file to virtual microphone."""
    if not Path(audio_file).exists():
        return {"status": "error", "error": f"Audio file not found: {audio_file}"}
    
    # Play audio to the null sink monitor
    cmd = ["ffmpeg", "-re", "-i", audio_file, "-f", "pulse", mic_name]
    
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return {"status": "ok", "action": "stream_audio", "source": audio_file, "mic": mic_name, "pid": proc.pid}
    except Exception as e:
        return {"status": "error", "error": str(e)}


def stream_tts(text, mic_name=VIRTUAL_MIC_NAME):
    """Convert text to speech and stream to virtual microphone."""
    try:
        import edge_tts
    except ImportError:
        return {"status": "error", "error": "edge-tts not installed. Run: pip install edge-tts"}
    
    import asyncio
    
    async def generate_tts():
        output_file = f"/tmp/tts_{int(time.time())}.mp3"
        communicator = edge_tts.Communicate(text)
        await communicator.save(output_file)
        return output_file
    
    try:
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        audio_file = loop.run_until_complete(generate_tts())
        loop.close()
        
        # Stream the TTS to virtual mic
        return stream_audio_file(audio_file, mic_name)
    except Exception as e:
        return {"status": "error", "error": str(e)}


def main():
    parser = argparse.ArgumentParser(description="AV streaming for virtual devices")
    parser.add_argument("--video", help="Video file to stream to virtual camera")
    parser.add_argument("--image", help="Image file to stream (looped)")
    parser.add_argument("--audio", help="Audio file to stream to virtual microphone")
    parser.add_argument("--tts", help="Text to convert and stream")
    parser.add_argument("--stop", action="store_true", help="Stop all streams")
    parser.add_argument("--device", default=VIRTUAL_CAM_DEVICE, help="v4l2 device path")
    parser.add_argument("--mic", default=VIRTUAL_MIC_NAME, help="Virtual microphone name")
    parser.add_argument("--loop", action="store_true", help="Loop video/image")
    parser.add_argument("--setup-mic", action="store_true", help="Setup virtual microphone")
    
    args = parser.parse_args()
    
    import os
    
    try:
        if args.setup_mic:
            result = setup_virtual_mic()
        elif args.stop:
            result = stop_stream(args.device)
        elif args.video:
            result = stream_video_to_v4l2(args.video, args.device, args.loop)
        elif args.image:
            result = stream_image_to_v4l2(args.image, args.device)
        elif args.audio:
            result = stream_audio_file(args.audio, args.mic)
        elif args.tts:
            result = stream_tts(args.tts, args.mic)
        else:
            result = {"status": "error", "error": "No action specified"}
        
        print(json.dumps(result, indent=2))
        sys.exit(0 if result.get("status") == "ok" else 1)
    
    except Exception as e:
        print(json.dumps({"status": "error", "error": str(e)}), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()