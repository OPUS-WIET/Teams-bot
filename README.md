# Teams AI Agent

An autonomous AI agent that drives Microsoft Teams in a browser via the
**Chrome DevTools Protocol** (CDP). The agent's "brain" is the
[Pi coding agent](https://github.com/earendil-works/pi-coding-agent)
running on the host; the browser lives in an isolated network namespace
inside a single Docker container.

```
┌──────────────────────────────────────────────────────────────┐
│  Pi (LLM brain, on the host)                                 │
│    Sees screenshots, picks one tool per turn, reasons.       │
└─────────────────────┬────────────────────────────────────────┘
                      │ tool <cmd> [args]   (CDP via :9222)
┌─────────────────────▼────────────────────────────────────────┐
│  Docker container: teams-agent                               │
│                                                              │
│  ┌─ main netns ─────────────┐    ┌─ teams-ns netns ─────┐  │
│  │  tools, tshark           │◄──►│  chromium (headless) │  │
│  │  veth0-host (capture)    │ veth│  CDP :9222, TTS via  │  │
│  │  pulseaudio (side setup) │    │  Web Audio API       │  │
│  └──────────────────────────┘    └──────────────────────┘  │
│                                                              │
│  entrypoint.sh supervises both                               │
└──────────────────────────────────────────────────────────────┘
```

## What's new vs the old version

| Old | New |
|---|---|
| Host-side `install.sh` for many distros | Single Dockerfile, one base image |
| Network namespace created on the **host** | Netns + veth pair created **inside the container** |
| `v4l2loopback` + PulseAudio for fake A/V | Chromium's `--use-fake-device-for-media-stream` (silent by default) + Web Audio API / RTCPeerConnection track replacement to inject TTS mid-call |
| `pynput` (X11) for input | Playwright CDP `Input.dispatch*` |
| `mss` + `Xlib` + `xdotool` for capture | Playwright `Page.screenshot` |
| `tool browser` relaunched a Chromium each call | One long-running Chromium, tools `connect_over_cdp` |
| Hardcoded `-o eth0` iptables | Generic MASQUERADE on the veth subnet |
| Hardcoded credentials in `login_teams.py` | Read from `TEAMS_EMAIL` / `TEAMS_PASSWORD` |
| Mounted host's `/` into the container | Only bind volumes for `data/`, `captures/`, `logs/` |

## Quick start (Docker)

```bash
# 1. Build & start
docker compose up -d

# 2. Verify
docker compose logs -f          # follow entrypoint.log / chromium.log
docker compose exec agent /app/setup/setup_inside_container.sh status

# 3. From the host, point your shell at the container's browser
export CDP_URL=http://localhost:9222
source env.bash
tool browser --check
tool capture -o captures/first.png
```

## Quick start (dev mode, no Docker)

```bash
# 1. Install Python deps
python -m venv venv && source venv/bin/activate
pip install -r requirements.txt

# 2. Start Chromium with CDP (any Chromium 120+ works).
#    The fake-device + silent-file combo gives a working mic that
#    produces silence by default. Audio is injected via Web Audio
#    API by `tool stream --speak` / `--inject-audio` (see
#    .pi/skills/av-virtual-devices/SKILL.md).
ffmpeg -f lavfi -i anullsrc=r=16000:cl=mono -t 60 -ac 1 -ar 16000 \
    -f wav $PWD/data/fake-audio.wav -y
chromium --headless=new --no-sandbox \
  --remote-debugging-port=9222 \
  --remote-debugging-address=127.0.0.1 \
  --user-data-dir=$PWD/data/chromium-profile \
  --use-fake-ui-for-media-stream \
  --use-fake-device-for-media-stream \
  --use-file-for-fake-audio-capture=$PWD/data/fake-audio.wav \
  --window-size=1920,1080 \
  about:blank &

# 3. Point the tools at it and run
export CDP_URL=http://localhost:9222
source env.bash
tool browser --check
tool browser --url https://teams.live.com/v2/
tool capture -o captures/landing.png
```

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
| `tool net` | Start / stop / status tshark capture on the veth |
| `tool contacts` | List / find / validate the contacts allowlist |
| `tool login` | Drive the Teams login flow (env-based creds) |
| `tool stream` | Generate audio (tone / TTS) and video files; `--speak` / `--inject-audio` injects TTS or WAV into the active call via Web Audio API; `--capture-remote` taps the remote party's audio for transcription |
| `tool listener` | Long-running daemon: receive 16 kHz PCM over WebSocket, run VAD (webrtcvad), transcribe speech segments with Vosk, write to `data/transcripts/` |
| `tool transcribe` | Read transcript files dropped in `data/transcripts/` (`--get-latest`, `--list`, `--follow`) |
| `tool audit` | Write to / read from the JSONL audit log |

Standard viewport: **1920×1080** — fixed by the browser launch flags.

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
├── docker-compose.yml          One service, NET_ADMIN only
├── entrypoint.sh               Netns + veth + chromium + tshark supervisor
├── env.bash                    Source first; defines the tool dispatcher
├── requirements.txt            Playwright + structlog + edge-tts + …
├── .dockerignore
├── .env.example                Copy to .env; never commit
│
├── tools/                      Stateless Python tools (one per command)
│   ├── _cdp.py                 Shared CDP connection helper
│   ├── browser.py  capture.py  click.py  type_text.py  scroll.py
│   ├── map_buttons.py  network_capture.py  stream.py
│   ├── login_teams.py  contacts.py  audit_logger.py
│
├── setup/
│   └── setup_inside_container.sh   status / teardown / recreate / ping
│
├── config/
│   ├── agent.yaml              Agent metadata
│   └── contacts.yaml           Allowlist (Pi checks before any action)
│
├── .pi/skills/                 Pi's skill files (protocol documents)
│
├── captures/                   Screenshots (bind-mount in Docker)
├── logs/                       Audit log + entrypoint/chromium/tshark logs
└── data/                       Browser profile + generated media
```

## Configuration

`env.bash` (sourced first) sets sensible defaults from the project root.
Override anything via the env vars it exports (see `tool --help`).

For Docker, `docker-compose.yml` publishes CDP on `localhost:9222` so
host-side tools can drive the in-container browser. The host does **not**
need sudo, v4l2loopback, PulseAudio, or any X11 server.

## Audit log

Every `tool` call appends a JSON line to `logs/audit.jsonl` via
`structlog`. The tool layer does this automatically when invoked from Pi
through the standard loop; for ad-hoc runs you can call
`tool audit --event task_start --detail "..."` explicitly.

## License

MIT
