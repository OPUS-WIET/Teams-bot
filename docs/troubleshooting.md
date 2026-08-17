# Troubleshooting

A symptom → fix table for things that have actually gone wrong, plus
diagnostic commands you can run.

## Browser / CDP

### `tool browser --check` times out or returns an error

```json
{"status": "error", "error": "CDP at http://localhost:9222 did not respond within 5.0s"}
```

**Likely cause**: the container isn't running, or Chromium inside
it hasn't bound CDP yet.

**Diagnose**:
```bash
docker compose ps                              # container should be "Up"
docker compose logs --tail 30                  # entrypoint output
curl -s --max-time 3 http://localhost:9222/json/version
```

**Fix**:
- If `docker compose ps` shows nothing: `docker compose up -d`.
- If the container is up but CDP doesn't respond: wait 5–10 more
  seconds. The entrypoint waits 2 seconds for Chromium to start
  before binding the forwarder.
- If the entrypoint log shows "chromium died; restarting in 2s"
  in a loop: `docker compose logs --tail 100 chromium` — the
  Chromium stderr is in there.

### `tool browser --url X` succeeds but the page is blank / 404

**Likely cause**: the page hasn't loaded yet. The `tool browser
--url` command only waits for the navigation event, not for the
page to be useful.

**Fix**: `sleep 3` (or more for slow pages), then `tool capture`
to see what's actually there.

### `__teamsSpeak is not a function` when calling `tool stream --speak`

**Likely cause**: the page was reloaded (or navigated) after the
last `tool stream` call, and the audio injector init script
wasn't re-installed. (It usually *is* installed via the context's
`add_init_script`, but if the page was opened in a fresh
context — e.g. after a container restart — it's missing.)

**Fix**: re-install the controller:
```bash
python3 -c "
import sys; sys.path.insert(0, 'tools')
from _cdp import connect
from stream import AUDIO_INJECTOR_INIT_SCRIPT
with connect() as (pw, browser, ctx, page):
    ctx.add_init_script(AUDIO_INJECTOR_INIT_SCRIPT)
    page.evaluate(AUDIO_INJECTOR_INIT_SCRIPT)
    print('installed')
"
```

Then retry `tool stream --speak`.

## Login

### "Stay signed in?" prompt after `tool login`

The `tool login` command handles this automatically, but if you
drove the login manually and got stuck, click "Yes" by selector:

```bash
tool map --find "Yes" --first
tool click --x <cx> --y <cy>
```

### 2FA prompt appears

**The agent does not handle 2FA.** The login command is
deliberately conservative on 2FA: it pauses and asks the human
to complete the prompt in a real browser. If you need to handle
this from a script, you're doing it wrong.

### Login succeeded but the page shows the wrong account

**Likely cause**: cookies from a previous session are still in
`data/chromium-profile/`. The agent doesn't see this, but the
browser auto-loads the previous account.

**Fix**: sign out manually, then log in with the new account.
Or, if you want a clean slate, delete the profile:

```bash
docker compose down
rm -rf data/chromium-profile
docker compose up -d
# log in again
```

This loses all browser-side state (open tabs, IndexedDB, etc.)
but is the cleanest reset.

## Audio — outgoing (TTS)

### `tool stream --speak` returns `js_error: no audio senders found`

**Likely cause**: there's no active call, or the peer connection
hasn't been established yet (the page shows "Calling...").

**Fix**: wait for the call to connect (duration timer > 00:00, and
`window.__teamsPeerConnections.length > 0`). Then retry.

### `tool stream --speak` returns `js_error: ... is not a function`

**Likely cause**: see "audio controller not installed" above.
Reload the page or re-install the controller.

### `senders_replaced: 0` even though the call is connected

**Likely cause**: the controller found the peer connection, but
the connection has no audio senders — which is rare but can
happen if the call is a video-only call and the page is muted.

**Fix**: check that the call is audio (not video) and that the
mic is not muted. `tool capture` the call UI and look at the mic
button.

### Remote party doesn't hear the TTS

**Likely cause 1**: the WebRTC sender was replaced correctly, but
the remote party is on a path that doesn't process the replaced
track (Teams sometimes renegotiates).

**Likely cause 2**: the call has been connected for a long time
and Teams has torn down the original `RTCPeerConnection`, creating
a new one that the controller didn't see. The override of
`window.RTCPeerConnection` only catches connections created
*after* the override was installed.

**Fix**: hang up and re-call. The new peer connection will be
captured by the override (it's idempotent and persists in the
context).

## Audio — incoming (transcription)

### No transcript files appear after starting system-capture

**Diagnose**:
```bash
docker exec teams-agent ps aux | grep -E 'parec|listener.py' | grep -v grep
# expect: 1 listener + 1 parec

docker exec teams-agent bash -c "tail -20 /logs/system_capture_container.log"
# expect: just the startup line; no errors

docker exec teams-agent bash -c "ls -la /data/transcripts/"
# expect: empty or growing list of transcript-*.txt files
```

**Likely cause 1**: `--capture-system` is not in the image.

**Check**:
```bash
docker exec teams-agent python3 /app/tools/listener.py --help | grep capture-system
```

If empty, the image is outdated. **Rebuild**:
```bash
docker compose build
docker compose down
docker compose up -d
```

**Likely cause 2**: `parec` can't read `virtual_mic.monitor`.

**Check**:
```bash
docker exec teams-agent bash -c "
  timeout 2 parec --device=virtual_mic.monitor --rate=16000 \
      --channels=1 --format=s16le 2>/dev/null > /tmp/check.raw
  ls -la /tmp/check.raw
  python3 -c '
import struct
with open(\"/tmp/check.raw\",\"rb\") as f: data=f.read()
n=len(data)//2; s=struct.unpack(\"<\"+\"h\"*n,data)
print(f\"samples={n} peak={max(abs(x) for x in s)} rms={(sum(x*x for x in s)/n)**0.5:.1f}\")
'
"
```

If `peak` is 0 and the call is active, no audio is reaching the
sink. Check the sink-inputs:
```bash
docker exec teams-agent pactl list sink-inputs short
# expect: 4 lines, all routed to sink 1 (virtual_mic)
```

If there are no sink-inputs, Chromium is not playing audio. The
call is not actually connected.

### Transcripts appear but are all "the" or noise

**Likely cause**: the call is in a state where audio is flowing
but no one is speaking, and Vosk is triggering on background
noise. The VAD is too sensitive.

**Fix**: re-start the capture with `--vad-mode 3` (most
aggressive noise rejection):
```bash
docker exec teams-agent bash -c "pkill -f 'listener.py --capture-system'; pkill -f parec"
docker exec -d teams-agent bash -c '
  cd /app
  nohup python3 tools/listener.py --capture-system \
    --sink-monitor virtual_mic.monitor \
    --vad-mode 3 \
    --vosk-model /data/vosk-models/vosk-model-en-us-0.22-lgraph \
    > /logs/system_capture_container.log 2>&1 &
'
```

### `tool transcribe --get-latest` returns stale files

**Likely cause**: filename sort instead of mtime sort. This was
the bug in an earlier version of `tool transcribe.py`; it's been
fixed.

**Check**:
```bash
tool transcribe --get-latest
# look at "modified_iso" — it should be a recent timestamp
# look at "timestamp" — it's the filename timestamp (UTC)
# both should agree
```

If `modified_iso` is much later than `timestamp`, the file is
from an earlier UTC cycle but was modified just now. That can
happen if the Vosk model was just downloaded and the system
capture was just started.

If `modified_iso` is the same as before, the capture isn't
writing new files — see "no transcript files appear" above.

### Remote party is talking but no transcripts appear

**Likely cause**: the call is using video-only mode (no audio
senders/receivers), OR the call hasn't actually been answered
yet (still in "Calling..." state).

**Check**:
```bash
python3 -c "
import sys; sys.path.insert(0, 'tools')
from _cdp import connect
with connect() as (pw, browser, ctx, page):
    d = page.evaluate('() => document.getElementById(\"call-duration-custom\")?.textContent')
    pcs = page.evaluate('() => window.__teamsPeerConnections?.length || 0')
    print(f'duration={d} pcs={pcs}')
"
# duration should be > 00:00 and pcs should be 1
```

If `pcs=0` after 30 seconds, the call isn't connecting. See
"call doesn't connect" below.

### Call doesn't connect (stays in "Calling..." forever)

**Likely cause 1**: the contact isn't actually online. The
"User2 Surname" in `config/contacts.yaml` is a test contact; in
a real environment the contact would be a real Microsoft
account.

**Likely cause 2**: the network is firewalled and Teams can't
reach the relay servers.

**Likely cause 3**: the account is in a Teams for Business
tenant and the contact is in a different tenant; cross-tenant
calls are sometimes blocked.

**Diagnose**:
```bash
docker exec teams-agent bash -c "pactl list sink-inputs short"
# In an active call, expect 4 sink-inputs routed to virtual_mic.
# In a stuck "Calling..." state, expect 1 or 2.

docker exec teams-agent bash -c "timeout 2 parec --device=virtual_mic.monitor --rate=16000 --channels=1 --format=s16le 2>/dev/null | wc -c"
# expect: ~64000 bytes (32k samples * 2 bytes)
# 0 bytes means Chromium is not playing audio.
```

## VNC / X display

The container runs Xvfb + x11vnc + websockify (noVNC) so a human can
drive the browser with a real mouse and keyboard. See
[`vnc-physical-operations.md`](vnc-physical-operations.md) for the
architecture.

### `http://localhost:6080/vnc.html` shows a black/empty display

**Likely cause**: Chromium is running with `--headless=new` (the
legacy mode), not `--ozone-platform=x11`. The X display is up but
nothing is rendering into it.

**Diagnose**:
```bash
curl -s http://localhost:9222/json/version | grep User-Agent
# expect: Mozilla/5.0 (X11; Linux x86_64) ... Chrome/131.0.0.0
# bad:    Mozilla/5.0 (X11; Linux x86_64) ... HeadlessChrome/131.0.0.0
docker exec teams-agent bash -c 'cat /proc/$(pgrep -f "chrome.*about:blank" | head -1)/environ | tr "\0" "\n" | grep DISPLAY'
# expect: DISPLAY=:99
```

**Fix**: in `.env`, set `USE_X_DISPLAY=1` (or unset it; the default
is 1). Rebuild the image and restart the container.

### `vncviewer localhost:5900` connects but the screen is black

Same as above — the X display is up but nothing is rendering into it.
Check the Chromium User-Agent and env vars.

### `http://localhost:6080/vnc.html` returns 404

**Likely cause**: websockify is not running, or the `novnc` package
was not installed in the image.

**Diagnose**:
```bash
docker exec teams-agent pgrep -af websockify
# expect: /usr/bin/python3 /usr/bin/websockify --web=/usr/share/novnc 6080 localhost:5900
docker exec teams-agent ls -la /usr/share/novnc/vnc.html
# expect: -rw-r--r-- ... /usr/share/novnc/vnc.html
docker exec teams-agent tail -20 /logs/novnc.log
```

**Fix**: if websockify is not running, check `NOVNC_AUTOSTART=1` in
the environment. If `novnc` is missing, rebuild the image (the
Dockerfile installs it).

### Browser keyboard input is duplicated or scrambled

**Likely cause**: the VNC client and the CDP `tool type` command are
both sending key events to the same page. They can race.

**Fix**: pick one input method at a time. Either drive via VNC or
via `tool`, not both. If you must mix, type into the VNC window and
let CDP finish before clicking.

### The mouse cursor in VNC is offset from the actual click target

**Likely cause**: the VNC client is scaling the desktop. The agent
uses a 1920×1080 fixed viewport; if the VNC client rescales to fit
its window, the click coordinates don't match.

**Fix**: disable scaling in the VNC client (in noVNC, "Resize
remote desktop" off; in TigerVNC, "View → Scaling → None"). Or use
`tool capture` for programmatic clicks and only use VNC for visual
inspection.

### Container rebuild blows away the VNC password

**Likely cause**: `VNC_PASSWORD` is read from the environment at
container start. The `x11vnc -storepasswd` file at `/root/.vnc/passwd`
is inside the image, but the password comes from the env var.

**Fix**: set `VNC_PASSWORD=...` in `.env` (or compose env). The
password is regenerated on each container start.

### `VNC_PASSWORD` is set but x11vnc accepts no password

**Likely cause**: the password file wasn't written because the
`x11vnc -storepasswd` call failed.

**Diagnose**:
```bash
docker exec teams-agent ls -la /root/.vnc/passwd 2>&1
docker exec teams-agent tail -10 /logs/x11vnc.log
```

**Fix**: the `start_x11vnc` function in `entrypoint.sh` writes the
password file before launching x11vnc. If `-storepasswd` fails (e.g.
environment too short, special characters), x11vnc starts without
authentication. Use a longer password and avoid special characters.

## Container / build

### `docker compose build` fails on `pip install`

Look for the specific error in the build output. Common causes:

- **`webrtcvad` fails to build**: missing `gcc` and `python3-dev`.
  The Dockerfile should install them, but if it doesn't, the
  current fix is `apt-get install -y gcc python3-dev` and rebuild.
- **`pkg_resources` ImportError**: setuptools 81+ removed it. The
  Dockerfile pins `setuptools<81`; if you removed that line,
  add it back.

### `docker compose up -d` exits but no container is running

```bash
docker compose logs --tail 30
```

Look for the supervisor's startup messages. The first sign of
trouble is usually in the `entrypoint.log`:

```
[entrypoint] using chromium at /ms-playwright/chromium-1148/chrome-linux/chrome
[entrypoint] creating veth pair veth0-teams <-> veth0-host
[entrypoint] veth create failed (continuing — will capture on main iface)
[entrypoint] starting pulseaudio (dummy mode, no /dev/snd)
...
[entrypoint] pulseaudio ready after 1 attempts
[entrypoint] virtual_mic sink ready; default-source=virtual_mic.monitor
[entrypoint] starting chromium (cdp 127.0.0.1:9223)
[entrypoint] chromium pid 61
[entrypoint] starting CDP forwarder on 0.0.0.0:9222 -> 127.0.0.1:9223
[entrypoint] forwarder pid 165
[entrypoint] starting tshark on veth0-teams
[entrypoint] tshark pid 181 on eth0 -> ...
[entrypoint] supervisor running (chromium=61 forwarder=165 tshark=181)
```

If you see fewer lines, look at the last successful one and read
the next line. The error will be there.

### `parec: command not found` inside the container

`pulseaudio-utils` is missing. The Dockerfile installs it, but if
you have a custom image without it:

```bash
docker exec -u root teams-agent bash -c "apt-get update && apt-get install -y pulseaudio-utils"
```

## Contacts

### `tool contacts --validate "X" --action call` returns `allowed: false`

```json
{"allowed": false, "reason": "X is not in the contacts allowlist"}
```

**Fix**: edit `config/contacts.yaml` and add the contact, or pick
a different one. Don't bypass the allowlist — it's there for a
reason.

## Network capture (tshark)

### `tool net --start --session foo` fails

The tshark process is started by the entrypoint. If it's not
running, the entrypoint didn't start it. Look at the entrypoint
log. The session file is at `captures/<session>.pcap`.

### pcap file is empty

tshark is running but no traffic is flowing. Check that the call
is actually connected (`pcs=1`) and that the tshark interface is
the right one. The entrypoint picks `eth0` by default, which
captures all container traffic; the in-container veth pair is
best-effort.

## What to do when nothing else helps

1. **Read the entrypoint log**: `docker compose logs --tail 100`.
2. **Read the Chromium log**: `cat logs/chromium/stderr.log`.
3. **Read the system-capture log**: `docker exec teams-agent cat
   /logs/system_capture_container.log`.
4. **Read the agent audit log**: `tail -20 logs/audit.jsonl`.
5. **Read the listener log**: `tail -20 logs/listener.log` (if
   the WebSocket listener is running; usually not in our setup).
6. **Ask the user** to verify their environment. Common things
   they need to check: the contact is online, the contact
   accepted the call, the host's `parec` is not capturing
   instead of the container's.

If you're still stuck after all that, the `.pi/skills/error-recovery/SKILL.md`
file has a structured approach to diagnosing 5-iteration stalls.
