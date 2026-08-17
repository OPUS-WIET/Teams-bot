# Teams AI Agent

An autonomous AI agent that drives Microsoft Teams in a browser via the
**Chrome DevTools Protocol** (CDP). The agent's "brain" is the
[Pi coding agent](https://github.com/earendil-works/pi-coding-agent)
running on the host; the browser lives in a single Docker container.

```
┌──────────────────────────────────────────────────────────────┐
│  HOST: Pi (LLM) + `tool` CLI                                 │
│   • reads screenshots                                        │
│   • drives browser via CDP over localhost:9222               │
│   • injects TTS via `tool stream --speak` (Web Audio API)    │
│   • reads transcripts from data/transcripts/ (mtime order)  │
└─────────────────────┬────────────────────────────────────────┘
                      │ tool <cmd>                bind mount
┌─────────────────────▼────────────────────────────────────────┐
│  CONTAINER: teams-agent                                      │
│                                                              │
│  Chromium 131 (headless, long-running)                       │
│    ├─ audio senders  ← TTS via replaceTrack                  │
│    └─ audio receivers ─► PulseAudio virtual_mic sink         │
│                              │  monitor source               │
│                              ▼                               │
│                         parec (16 kHz mono PCM)              │
│                              │                               │
│                              ▼                               │
│                     listener.py _system_capture              │
│                       (webrtcvad + Vosk)                     │
│                              │                               │
│                              ▼ writes                        │
│                     /data/transcripts/transcript-*.txt       │
│                                                              │
│  entrypoint.sh supervises Chromium, tshark, the forwarder,   │
│  and the system-capture process.                             │
└──────────────────────────────────────────────────────────────┘
```

## Audio: the working pipeline

The agent can both **speak** (TTS into the call) and **listen**
(transcribe the remote party). Both work without restarting Chromium.

| Direction | Mechanism |
|---|---|
| **Out** (agent → remote) | `tool stream --speak "..."` → edge-tts → WAV → Web Audio API → `sender.replaceTrack(ttsTrack)` on every captured `RTCPeerConnection`. The fake silent track is restored when the TTS ends. |
| **In** (remote → agent) | `parec --device=virtual_mic.monitor` reads the audio Chromium plays to the container's `virtual_mic` sink. VAD + Vosk transcribe, files appear in `data/transcripts/`. The agent polls with `tool transcribe --get-latest`. |

> ⚠️ **There is a second, broken audio-capture path in the codebase.**
> The page-side `__teamsStreamRemote(wsUrl)` (which sends PCM over a
> WebSocket to `tool listener --start`) does **not work** because
> Teams' Content Security Policy blocks `ws://` URLs other than
> `ws://localhost:8097` and `wss://*.trouter.skype.com`. Always use
> the `parec` system-capture path. See
> `.pi/skills/transcripts/SKILL.md` for details.

## What's new vs the old version

| Old | New |
|---|---|
| Host-side `install.sh` for many distros | Single Dockerfile, one base image |
| Network namespace created on the **host** | Netns + veth pair **inside** the container (best-effort; falls back to main netns if `unshare` is blocked) |
| `v4l2loopback` + PulseAudio for fake A/V | Chromium's `--use-fake-device-for-media-stream` (silent by default) + Web Audio API / RTCPeerConnection track replacement to inject TTS mid-call |
| `pynput` (X11) for input | Playwright CDP `Input.dispatch*` |
| `mss` + `Xlib` + `xdotool` for capture | Playwright `Page.screenshot` |
| `tool browser` relaunched Chromium on every call | One long-running Chromium; tools `connect_over_cdp` |
| Hardcoded credentials in `login_teams.py` | Read from `TEAMS_EMAIL` / `TEAMS_PASSWORD` |
| Mounted host's `/` into the container | Only bind volumes for `data/`, `captures/`, `logs/` |
| (None — old version had no transcription) | `parec` + Vosk pipeline for remote-party transcription |

## Quick start (Docker)

```bash
# 1. Build & start
docker compose up -d

# 2. Verify
docker compose ps
docker compose logs -f                  # follow entrypoint.log / chromium.log
curl -s http://localhost:9222/json/version | head

# 3. From the host, point the tool CLI at the container's browser
cd /path/to/Teams-bot
source env.bash                          # sets CDP_URL=http://localhost:9222
tool browser --check                     # confirm CDP
tool browser --url https://teams.live.com/v2/
tool capture -o captures/landing.png
```

## Watching the browser with a real mouse

The container runs an Xvfb virtual display + x11vnc + noVNC stack
(see [`docs/vnc-physical-operations.md`](docs/vnc-physical-operations.md)).
A human can connect to the **same Chromium** that the `tool` CLI
drives, with a real mouse and keyboard.

Three ways to connect:

```bash
# 1. noVNC web viewer — open in any host browser
http://localhost:6080/vnc.html?autoconnect=1&resize=scale

# 2. Native VNC client (TigerVNC, Remmina, Apple Screen Sharing, etc.)
vnc://localhost:5900
#   or: vncviewer localhost:5900

# 3. From the host shell, print all URLs
source env.bash && print_vnc_url
```

The CDP tool layer and the VNC viewer share the same browser
process — anyone in the VNC window sees exactly what `tool capture`
would screenshot, and clicking in the VNC window is exactly what
`tool click` does at the CDP level. They can be used side-by-side.

To gate the VNC port with a password, set `VNC_PASSWORD=...` in
`.env`. Empty value (default) means open access — fine for LAN
testing, not for anything exposed.

To run the agent without the X display (legacy headless mode),
set `USE_X_DISPLAY=0` in `.env`. The container will then skip
Xvfb, x11vnc, and websockify, and Chromium will run with
`--headless=new` as before.

## Quick start (dev mode, no Docker)

```bash
# 1. Install Python deps
python -m venv venv && source venv/bin/activate
pip install -r requirements.txt

# 2. Generate the silent file Chromium will play as the default mic input
ffmpeg -f lavfi -i anullsrc=r=16000:cl=mono -t 60 -ac 1 -ar 16000 \
    -f wav $PWD/data/fake-audio.wav -y

# 3. Start Chromium with CDP and the fake-media flags
chromium --headless=new --no-sandbox \
  --remote-debugging-port=9222 \
  --remote-allow-origins=* \
  --user-data-dir=$PWD/data/chromium-profile \
  --use-fake-ui-for-media-stream \
  --use-fake-device-for-media-stream \
  --use-file-for-fake-audio-capture=$PWD/data/fake-audio.wav \
  --window-size=1920,1080 \
  about:blank &

# 4. Drive it
cd /path/to/Teams-bot
source env.bash                          # CDP_URL=http://localhost:9222
tool browser --check
tool browser --url https://teams.live.com/v2/
```

In dev mode the TTS-injection path works the same. The
`parec`-based capture path requires PulseAudio on the host with a
`virtual_mic` sink set up (the container's `entrypoint.sh` does this
inside the container).

## The `tool` CLI

All commands are stateless and live in `tools/`. They talk to the
running browser via CDP.

| Command | Purpose |
|---|---|
| `tool browser` | Connect / navigate / list pages (no relaunch) |
| `tool capture` | Screenshot the active page (1920×1080) |
| `tool click` | Mouse click by coordinates OR CSS / text locator |
| `tool type` | Type text, send keys, or shortcuts |
| `tool scroll` | Scroll by wheel events or scroll-into-view |
| `tool map` | Find UI elements by fuzzy label or DOM scan |
| `tool net` | Start / stop / status tshark capture |
| `tool contacts` | List / find / validate the contacts allowlist |
| `tool login` | Drive the Teams login flow (env-based creds) |
| `tool stream` | Generate audio / video files; `--speak` / `--inject-audio` inject TTS or WAV into the active call via Web Audio API |
| `tool listener` | Long-running daemon: transcribe 16 kHz PCM with Vosk. Two modes: `--start` (WebSocket server, **blocked by Teams CSP**) and `--capture-system` (`parec` on a sink monitor, **the working path**) |
| `tool transcribe` | Read transcript files dropped in `data/transcripts/` (`--get-latest` returns the most recent by mtime, `--list`, `--follow`) |
| `tool audit` | Write to / read from the JSONL audit log |

Standard viewport: **1920×1080** — fixed by the browser launch flags.

## Conversational call: end-to-end example

1. **Start the system capture** inside the container (it reads
   `virtual_mic.monitor`, transcribes, and writes files):
   ```bash
   docker exec -d teams-agent bash -c '
     cd /app && nohup python3 tools/listener.py --capture-system \
       --sink-monitor virtual_mic.monitor \
       --vosk-model /data/vosk-models/vosk-model-en-us-0.22-lgraph \
       --vad-mode 2 > /logs/system_capture_container.log 2>&1 &'
   ```

2. **Call someone** (validate against the allowlist first):
   ```bash
   tool contacts --validate "User2 Surname" --action call
   tool click --x 248 --y 314              # click the contact in the sidebar
   tool click --locator '[data-tid="chat-call-audio-button"]'  # start audio call
   ```

3. **Listen → think → speak → repeat**:
   ```bash
   LAST_FILE=$(tool transcribe --get-latest | jq -r .file)
   while true; do
     sleep 2
     CUR=$(tool transcribe --get-latest)
     if [ "$(echo $CUR | jq -r .file)" != "$LAST_FILE" ]; then
       TEXT=$(echo $CUR | jq -r .text)
       # think about $TEXT in your own context
       tool stream --speak "<real, contextual reply>"
       sleep 8
       LAST_FILE=$(tool transcribe --get-latest | jq -r .file)
     fi
   done
   ```

4. **Hang up** when done:
   ```bash
   tool click --locator '#hangup-button'
   docker exec teams-agent pkill -f 'listener.py --capture-system'
   ```

See `.pi/skills/transcripts/SKILL.md` for the full skill with all
the gotchas (timezone-sorted transcripts, TTS echo handling, the
CSP-blocked WebSocket path, etc.).

## The brain (Pi agent)

Pi is the LLM. For each user task it loads the relevant
`.pi/skills/*/SKILL.md` and follows the 4-step loop:

1. **Observe** — `tool capture` → read the screenshot.
2. **Reason** — in Pi's own context (no tool call), decide the next action.
3. **Act** — exactly **one** `tool <cmd>` call.
4. **Observe** — `tool capture` again, compare, reason.

See `AGENTS.md` and the skill files for the full protocol. The agent
never executes a script; it reasons turn by turn.

## Layout

```
Teams-bot/
├── Dockerfile                  Single self-contained image
├── docker-compose.yml          One service, NET_ADMIN, port 9222 published
├── entrypoint.sh               Chromium + tshark + PulseAudio + forwarder supervisor
├── env.bash                    Source first; defines the tool dispatcher
├── requirements.txt            Playwright + structlog + edge-tts + Vosk + webrtcvad
├── .env.example                Copy to .env; never commit
│
├── tools/                      Stateless Python tools (one per command)
│   ├── _cdp.py                 Shared CDP connection helper
│   ├── browser.py  capture.py  click.py  type_text.py  scroll.py
│   ├── map_buttons.py  network_capture.py  stream.py
│   ├── login_teams.py  contacts.py  audit_logger.py
│   ├── listener.py             WebSocket + system-capture (Vosk)
│   └── transcribe.py           Read transcript files (sorts by mtime)
│
├── setup/
│   └── setup_inside_container.sh   status / teardown / recreate / ping
│
├── config/
│   ├── agent.yaml              Agent metadata
│   └── contacts.yaml           Allowlist (Pi checks before any action)
│
├── .pi/skills/                 Pi's skill files (protocol documents)
│   ├── browser-interaction/    START HERE for browser tasks
│   ├── transcripts/            Conversational call loop (listen → respond)
│   ├── av-virtual-devices/     TTS injection mechanism
│   ├── teams-agent-loop/       4-step loop, termination conditions
│   ├── screen-capture/  button-mapper/  clicker/  keyboard-input/
│   ├── network-capture/  contacts/  audit-logger/  error-recovery/
│
├── captures/                   Screenshots (bind-mount in Docker)
├── logs/                       Audit log + entrypoint/chromium/tshark logs
└── data/                       Browser profile + transcripts + Vosk models
    └── transcripts/            Vosk output (bind-mounted from container)
```

## Configuration

`env.bash` (sourced first) sets sensible defaults from the project root.
Override anything via the env vars it exports (see `tool --help`).

The most important env var is `CDP_URL`, which defaults to
`http://localhost:9222` — the published port of the docker
container. In the rare case where the netns plan works and the
browser listens on a private IP, set `CDP_URL` explicitly.

For Docker, `docker-compose.yml` publishes CDP on `localhost:9222`
so host-side tools can drive the in-container browser. The host
does **not** need sudo, v4l2loopback, PulseAudio, or any X11 server.

## Audit log

Every `tool` call appends a JSON line to `logs/audit.jsonl` via
`structlog`. The tool layer does this automatically when invoked
from Pi through the standard loop; for ad-hoc runs you can call
`tool audit --event task_start --detail "..."` explicitly.

## License

MIT
