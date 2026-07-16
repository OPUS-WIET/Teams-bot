# Video Stream Injection Guide

## Quick Start

```bash
# 1. Install the RTCPeerConnection patch (BEFORE starting a call)
cd /home/qubox/Downloads/Teams-bot-main
python3 -c "
from tools._cdp import connect
import json

INIT_SCRIPT = open('tools/video_stream.py').read().split('VIDEO_INJECTOR_INIT_SCRIPT = r\"\"\"')[1].split('\"\"\"')[0]

with connect() as (_, browser, ctx, page):
    ctx.add_init_script(INIT_SCRIPT)
    page.evaluate(INIT_SCRIPT)
    result = page.evaluate('() => ({ patched: !!window.__teamsPeerConnections })')
    print(json.dumps(result))
"

# 2. Start a video call (click the video call button)
tool click --x 1740 --y 118

# 3. Wait for the call to connect (10-15 seconds)
sleep 10

# 4. Inject the video
tool video_stream --inject-video data/test-video.webm --mime video/webm
```

## Prerequisites

### 1. Chromium Browser Must Be Running
```bash
tool browser --check
# Should return: {"status":"ok", "browser":"Chrome/131...", ...}
```

### 2. Video File Requirements

**Supported Codecs:**
- ✅ VP8/WebM
- ✅ VP9/WebM (recommended)
- ✅ H.264/MP4
- ❌ HEVC/H.265 (NOT supported by Chromium)
- ❌ AV1 (may have issues)

**Convert your video:**
```bash
# Convert to WebM (recommended)
ffmpeg -i input.mp4 -c:v libvpx-vp9 -b:v 1M -pix_fmt yuv420p output.webm

# Convert to H.264 MP4 (remove extra streams)
ffmpeg -i input.mp4 -c:v libx264 -preset fast -crf 23 -an -map 0:v:0 output.mp4
```

**Verify codec:**
```bash
ffprobe -v quiet -show_streams -select_streams v:0 your_video.mp4 | grep codec_name
# Should show: codec_name=h264 or codec_name=vp9
```

### 3. Call Must Be Active
The video injection requires an active Teams call with:
- At least 1 RTCPeerConnection in "connected" state
- At least 1 video sender (camera must be ON)

## Step-by-Step Instructions

### Step 1: Install the RTCPeerConnection Patch

**Why:** The patch captures new RTCPeerConnection instances created during the call. Without it, the tool can't find video senders to replace.

**When:** BEFORE starting the call (critical!)

**How:**
```python
from tools._cdp import connect
import json

INIT_SCRIPT = open('tools/video_stream.py').read().split('VIDEO_INJECTOR_INIT_SCRIPT = r\"\"\"')[1].split('\"\"\"')[0]

with connect() as (_, browser, ctx, page):
    ctx.add_init_script(INIT_SCRIPT)
    page.evaluate(INIT_SCRIPT)
    result = page.evaluate('() => ({ patched: !!window.__teamsPeerConnections })')
    print(json.dumps(result))  # Should print: {"patched": true}
```

### Step 2: Start a Video Call

**Call a contact**
```bash
# Click the video call button (coordinates may vary)
tool click --x 1740 --y 118
```

### Step 3: Wait for Call to Connect

**Check connection status:**
```python
from tools._cdp import connect
import json

with connect() as (_, browser, ctx, page):
    result = page.evaluate('''() => {
        const pcs = window.__teamsPeerConnections || [];
        const live = pcs.filter(pc => pc.connectionState !== 'closed');
        return {
            total: pcs.length,
            live: live.length,
            states: live.map(pc => ({
                state: pc.connectionState,
                signalingState: pc.signalingState,
                videoSenders: pc.getSenders().filter(s => s.track && s.track.kind === 'video').length
            }))
        };
    }''')
    print(json.dumps(result, indent=2))
```

**Expected output when ready:**
```json
{
  "total": 1,
  "live": 1,
  "states": [
    {
      "state": "connected",
      "signalingState": "stable",
      "videoSenders": 1
    }
  ]
}
```

### Step 4: Inject the Video

```bash
tool video_stream --inject-video data/test-video.webm --mime video/webm
```

**Expected output:**
```json
{
  "status": "ok",
  "action": "inject_video",
  "file": "data/test-video.webm",
  "duration_s": 9.42,
  "played_ms": 4965,
  "senders_replaced": 1
}
```

## Troubleshooting

### Error: "No captured RTCPeerConnections found"

**Cause:** The RTCPeerConnection patch wasn't installed before the call started.

**Fix:**
1. Hang up the current call
2. Install the patch (Step 1)
3. Start a new call (Step 2)
4. Wait for connection (Step 3)
5. Inject video (Step 4)

### Error: "No video senders found"

**Cause:** Camera is OFF in Teams.

**Fix:**
1. Click the camera button to turn it ON
2. Wait 2-3 seconds
3. Try injection again

### Error: "DEMUXER_ERROR_NO_SUPPORTED_STREAMS"

**Cause:** Video codec not supported by Chromium.

**Fix:**
```bash
# Convert to WebM (VP9)
ffmpeg -i input.mp4 -c:v libvpx-vp9 -b:v 1M -pix_fmt yuv420p output.webm

# Or convert to H.264 MP4
ffmpeg -i input.mp4 -c:v libx264 -preset fast -crf 23 -an -map 0:v:0 output.mp4
```

### Error: "Failed to load video source from the virtual URL"

**Cause:** File path incorrect or file doesn't exist.

**Fix:**
```bash
# Verify file exists
ls -la data/your_video.webm

# Use absolute path if needed
tool video_stream --inject-video /full/path/to/video.webm --mime video/webm
```

## How It Works

1. **RTCPeerConnection Patch:** Overrides `window.RTCPeerConnection` to capture all instances Teams creates during a call.

2. **Virtual URL:** Creates a fake URL (`/__teams-fake-video-injection.mp4`) that bypasses Content Security Policy (CSP) and CORS restrictions.

3. **Route Interception:** Playwright intercepts requests to the virtual URL and serves the local video file directly from disk.

4. **Track Replacement:** The JS script:
   - Finds all video senders in active peer connections
   - Creates a hidden `<video>` element and plays the file
   - Captures frames as a `MediaStream`
   - Calls `sender.replaceTrack(newTrack)` to replace the camera feed
   - Waits for the video to end
   - Restores the original camera track

5. **One-Shot Injection:** The video plays once, then the original camera feed is restored. Multiple injections work sequentially.

## Example: Complete Bot Script

```python
#!/usr/bin/env python3
"""Example: Inject video into a Teams call."""

import json
import time
from pathlib import Path
from tools._cdp import connect

def install_patch():
    """Install RTCPeerConnection patch before starting a call."""
    INIT_SCRIPT = open('tools/video_stream.py').read().split(
        'VIDEO_INJECTOR_INIT_SCRIPT = r"""')[1].split('"""')[0]
    
    with connect() as (_, browser, ctx, page):
        ctx.add_init_script(INIT_SCRIPT)
        page.evaluate(INIT_SCRIPT)
        result = page.evaluate('() => ({ patched: !!window.__teamsPeerConnections })')
        return result.get('patched', False)

def check_call_status():
    """Check if we're in an active call with video senders."""
    with connect() as (_, browser, ctx, page):
        result = page.evaluate('''() => {
            const pcs = window.__teamsPeerConnections || [];
            const live = pcs.filter(pc => pc.connectionState !== 'closed');
            return {
                live: live.length,
                videoSenders: live.reduce((acc, pc) => 
                    acc + pc.getSenders().filter(s => 
                        s.track && s.track.kind === 'video'
                    ).length, 0)
            };
        }''')
        return result

def inject_video(video_path, mime_type='video/webm'):
    """Inject a video file into the active call."""
    import subprocess
    
    cmd = [
        'python3', 'tools/video_stream.py',
        '--inject-video', str(video_path),
        '--mime', mime_type
    ]
    
    result = subprocess.run(cmd, capture_output=True, text=True)
    return json.loads(result.stdout)

# Main workflow
if __name__ == '__main__':
    # Step 1: Install patch
    print("Installing RTCPeerConnection patch...")
    if not install_patch():
        print("Failed to install patch!")
        exit(1)
    
    # Step 2: Start call (manual or automated)
    print("Starting call... (click the video call button)")
    input("Press Enter after starting the call...")
    
    # Step 3: Wait for connection
    print("Waiting for call to connect...")
    for i in range(30):  # Wait up to 30 seconds
        status = check_call_status()
        if status['live'] > 0 and status['videoSenders'] > 0:
            print(f"Call connected! Found {status['videoSenders']} video sender(s)")
            break
        time.sleep(1)
    else:
        print("Call did not connect in time!")
        exit(1)
    
    # Step 4: Inject video
    print("Injecting video...")
    result = inject_video('data/test-video.webm')
    
    if result['status'] == 'ok':
        print(f"Video played for {result['played_ms']}ms")
    else:
        print(f"Error: {result.get('js_error', 'Unknown error')}")
```

## Common Issues & Solutions

| Issue | Solution |
|-------|----------|
| Patch not working | Reinstall patch, restart call |
| Camera shows "Turn camera on" | Click camera button to enable |
| Video plays but other party can't see | Check if camera is ON in Teams |
| Video quality is poor | Use higher bitrate in ffmpeg command |
| Video loops unexpectedly | The tool plays once by design; re-inject to repeat |

## Performance Notes

- **Video duration:** The tool waits for the video to finish playing before returning
- **File size:** Larger files take longer to load through the virtual URL
- **Bitrate:** Lower bitrate = faster loading but lower quality
- **Recommended:** 5-10 second videos for testing, 30-60 seconds for real use

## Security Notes

- The virtual URL bypasses CSP for testing purposes only
- Video files are served from the local filesystem via Playwright
- No external network requests are made during injection
- The original camera track is always restored after injection
