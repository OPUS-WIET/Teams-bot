---
name: teams-agent-project
description: "Top-level project context for the Teams AI Agent. Read this first to understand the layout and the runtime model. Then load `.pi/skills/browser-interaction/SKILL.md` for the actual how-to-drive-the-browser instructions."
---

# Teams AI Agent — project context

## What this is

An autonomous agent that drives Microsoft Teams in a Chromium browser that lives **inside a single Docker container**. The agent's "brain" is the [Pi coding agent](https://github.com/earendil-works/pi-coding-agent) running **on the host**. The agent talks to the browser via the **Chrome DevTools Protocol** (CDP) over the published port `9222`.

```
HOST (where you, the LLM, run)               CONTAINER: teams-agent
───────────────────────────                  ──────────────────────────
Pi (the LLM — that's you)                    Chromium 131  (long-running)
  reads skill files                          CDP: 127.0.0.1:9223
  runs `tool <cmd>`                          forwarder: 0.0.0.0:9222
  reasons between calls                      tshark on eth0
       │                                            │
       │                                    PulseAudio (in-container):
       │                                      virtual_mic sink ← Chromium audio
       │                                          │ monitor source
       │                                          ▼
       │                                    parec + Vosk (system capture)
       │                                          │
       │                                          ▼ writes
       │                                    /data/transcripts/*.txt
       │                                          ▲ bind mount
       │  ./data/transcripts/  ◄─────────────────┘
       │
       └─────── HTTP over localhost:9222 ────────────┘
                  (docker port forward)
```

The veth pair / network namespace plan in the entrypoint is a
best-effort fallback; in practice the kernel doesn't allow
`unshare -n` under Docker's default seccomp profile. The container
runs Chromium in its main netns, and `tshark` captures on the
default-route interface (`eth0`). The CDP endpoint exposed to the
host is `http://localhost:9222` (the published docker-compose port).

## Runtime model

- **No Teams API. No Selenium. No pynput. No X11.**
- Every action goes through the `tool` dispatcher, which talks to the running Chromium over CDP using Playwright.
- The browser is launched once by the container's `entrypoint.sh` and supervised — if it crashes, it restarts. **You never launch or kill the browser.**
- Login cookies persist in `data/chromium-profile/` (bind-mounted), so a container restart does not log the user out.

## Layout

```
Teams-bot/
├── AGENTS.md                       ← this file
├── README.md                       ← human-facing docs
├── env.bash                        ← source first; defines the `tool` dispatcher
├── entrypoint.sh                   ← in-container: netns, chromium, tshark, forwarder
├── Dockerfile                      ← single self-contained image
├── docker-compose.yml              ← one service, NET_ADMIN, port 9222 published
├── requirements.txt
│
├── tools/                          ← stateless Python tools (one per `tool` command)
│   ├── _cdp.py                     ← shared CDP connection helper
│   ├── browser.py  capture.py      ← URL/navigation + screenshots
│   ├── click.py  type_text.py      ← input via CDP (no pynput)
│   ├── scroll.py  map_buttons.py   ← scrolling + element lookup
│   ├── network_capture.py          ← tshark via `docker exec` from host
│   ├── stream.py  login_teams.py   ← media generation + login automation
│   ├── video_stream.py             ← video (mp4/webm) as camera
│   ├── contacts.py  audit_logger.py
│   └── _cdp_forwarder.py           ← runs inside container: 0.0.0.0:9222 → 127.0.0.1:9223
│
├── setup/
│   └── setup_inside_container.sh   ← `status` / `teardown` / `recreate` / `ping`
│
├── config/
│   ├── agent.yaml
│   └── contacts.yaml               ← allowlist (Pi checks before any outgoing action)
│
├── .pi/skills/                     ← SKILL.md files you can load on demand
│   ├── browser-interaction/        ← START HERE for browser tasks
│   ├── teams-agent-loop/           ← 4-step loop, termination
│   ├── screen-capture/  button-mapper/  clicker/  keyboard-input/
│   ├── network-capture/  av-virtual-devices/  contacts/  audit-logger/
│   └── error-recovery/
│
├── captures/                       ← screenshots (bind-mounted)
├── logs/                           ← audit + entrypoint/chromium/tshark logs
└── data/                           ← persistent chromium-profile + fake-media files
```

## How to start a session

1. **Confirm the container is up.** The user already did `docker compose up -d`. You can verify:
   ```bash
   docker compose ps
   curl -s --max-time 3 http://localhost:9222/json/version
   ```

2. **Source the env.** From the project root, in any new shell:
   ```bash
   source env.bash
   ```
   This sets `CDP_URL=http://localhost:9222` and puts `tool` on PATH.

3. **Run a tool to verify the browser is reachable from this shell:**
   ```bash
   tool browser --check
   # → {"status":"ok","browser":"Chrome/131.0.6778.33",...}
   ```

4. **Load the relevant skill.** For browser tasks, **always load `.pi/skills/browser-interaction/SKILL.md` first.** It contains the 4-step loop, the viewport contract, the DOM-first rules, a cookbook, and a complete worked example of logging into Teams. For audio capture/transcription in a call, load `.pi/skills/transcripts/SKILL.md` (the working `parec` + Vosk path; the WebSocket path is blocked by Teams' CSP).

## Hard rules (enforced by the tool layer)

- `tool <cmd>` only. Never `python3 -c`. Never raw `playwright` from a one-off script.
- One tool call per reasoning step. Reason between calls.
- The 1920×1080 viewport is fixed. Coordinates are page pixels, not screen pixels.
- Never launch a new Chromium, never `kill` Chromium, never touch `data/chromium-profile/`.
- Never put credentials in your output. Use `$TEAMS_EMAIL` / `$TEAMS_PASSWORD` (env) and the `tool login` command.
- Every `tool` invocation appends to `logs/audit.jsonl`. If the user asks "what did you do?", read that file.

## What's *not* in this project anymore

These were in the previous version and have been intentionally removed:

- `install.sh` (multi-distro host installer) — replaced by the Docker image.
- `pynput`, `mss`, `Xlib`, `xdotool` — replaced by CDP.
- `v4l2loopback` + PulseAudio — replaced by Chromium's built-in `--use-fake-{ui,device}-for-media-stream`.
- Host-side `setup/setup_*_namespace.sh` and `setup/setup_virtual_devices.sh` — moved inside the container.
- Hardcoded credentials in `login_teams.py` — read from env.

## Common commands

```bash
# Day-to-day
docker compose up -d                    # start the container
docker compose logs -f                  # follow logs
docker compose exec agent bash          # shell into the container
docker compose restart teams-agent      # restart (browser + tshark + forwarder)

# From the host, with env sourced
tool browser --url https://teams.live.com/v2/
tool capture -o captures/peek.png
tool net --start --session my_session
tool net --status
tool net --stop --session my_session
tool contacts --list
tool audit --event task_end --detail "..."
tool stream --speak "Hello"             # TTS into the active call (if any)
tool video_stream --inject-video data/fake-video.mp4  # using video as camera in teams

# Conversational call: listen to remote party and reply
docker exec -d teams-agent bash -c 'cd /app && nohup python3 tools/listener.py --capture-system --sink-monitor virtual_mic.monitor --vosk-model /data/vosk-models/vosk-model-en-us-0.22-lgraph --vad-mode 2 > /logs/system_capture_container.log 2>&1 &'
tool transcribe --get-latest            # read what was said

# Inside the container
/app/setup/setup_inside_container.sh status
docker exec teams-agent ps aux | grep -E 'parec|listener'   # check capture is running
```

## When the user asks for browser work

→ **Read `.pi/skills/browser-interaction/SKILL.md`.** It is the single source of truth for the 4-step loop, the tool layer, the DOM-first rules, the failure modes, and a worked example.
