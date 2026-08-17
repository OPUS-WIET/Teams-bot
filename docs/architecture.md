# Architecture

The Teams AI Agent has two parts: the **LLM brain** (Pi) running on
the host, and a **long-running Chromium** inside a single Docker
container. They talk over the Chrome DevTools Protocol on a
published TCP port.

The container also runs a small Python listener (Vosk), a
PulseAudio null-sink, and (per Phase 1-3 of
[`vnc-physical-operations.md`](vnc-physical-operations.md)) an
Xvfb + x11vnc + websockify stack so a human can drive the same
browser via VNC. The audio capture pipeline is described in
[`audio-pipeline.md`](audio-pipeline.md).

## The shape of it

```
┌───────────────────────────────────────────────────────────────┐
│  HOST (the LLM brain + a human at the keyboard)                │
│                                                                │
│  Pi — the agent                                                │
│    • reads screenshots                                         │
│    • reasons turn by turn                                      │
│    • issues one `tool <cmd>` per step                          │
│    • `source env.bash` to put `tool` on PATH                   │
│                                                                │
│  `tool` CLI (tools/*.py)                                       │
│    • stateless Python scripts                                  │
│    • each one connects to CDP at $CDP_URL                      │
│    • appends to logs/audit.jsonl                               │
│                                                                │
│  Human (browser or VNC client)                                 │
│    • opens http://localhost:6080/vnc.html  (noVNC web viewer)  │
│    • or vnc://localhost:5900               (native VNC client) │
└────────────┬────────────────────────────────┬────────────────┬┘
             │ HTTP/WS to localhost:9222 (CDP) │ WS to 9222→5900│
             │ docker-compose publishes 9222  │ (VNC: 5900)     │
             │                                │ noVNC: 6080     │
┌────────────▼────────────────────────────────▼────────────────▼───┐
│  CONTAINER: teams-agent                                            │
│                                                                     │
│  ┌──────────────────────────────────────────────────────────────┐  │
│  │ Display stack (Phases 1+3)                                  │  │
│  │   Xvfb :99 1920x1080x24 (virtual framebuffer)               │  │
│  │   x11vnc :5900 (RFB server; the X display as a VNC server)  │  │
│  │   websockify :6080 (serves noVNC HTML; WS↔TCP proxy)        │  │
│  │   Chromium renders into :99; VNC exposes it to the world.  │  │
│  └──────────────────────────────────────────────────────────────┘  │
│                              ▲                                     │
│                              │ $DISPLAY=:99 + --ozone-platform=x11  │
│  ┌───────────────────────────┴────────────────────────────────┐  │
│  │ Chromium 131 (long-running, NOT headless by default)       │  │
│  │   --user-data-dir=/data/chromium-profile                    │  │
│  │   --use-fake-device-for-media-stream                        │  │
│  │   --use-file-for-fake-audio-capture=/data/fake-audio.wav    │  │
│  │   --remote-debugging-port=9223 (internal)                   │  │
│  │                                                             │  │
│  │  • loads https://teams.live.com/v2/                         │  │
│  │  • gets RTCPeerConnections (calls) and audio tracks         │  │
│  │  • audio senders ← TTS via JS track replacement             │  │
│  │  • audio receivers ─► audio service ─► PulseAudio           │  │
│  └─────────────────────────────────────────────────────────────┘  │
│                              │                                     │
│                              │ Chromium's audio service plays the  │
│                              │ decoded remote-audio to the only   │
│                              │ PulseAudio sink: virtual_mic       │
│                              ▼                                     │
│  ┌─────────────────────────────────────────────────────────────┐  │
│  │ PulseAudio (in-container)                                   │  │
│  │   virtual_mic   ← Chromium's sink-inputs (4 of them)        │  │
│  │   virtual_mic.monitor  ← parec reads this                   │  │
│  └─────────────────────────────────────────────────────────────┘  │
│                              │                                     │
│                              ▼                                     │
│  ┌─────────────────────────────────────────────────────────────┐  │
│  │ listener.py --capture-system                                │  │
│  │   parec 16k mono Int16 LE  ──►  webrtcvad  ──►  Vosk        │  │
│  │                                          │                  │  │
│  │                                          ▼ writes           │  │
│  │                            /data/transcripts/*.txt          │  │
│  └─────────────────────────────────────────────────────────────┘  │
│                              │ bind mount (./data on host)         │
│  ┌───────────────────────────▼──────────────────────────────────┐  │
│  │ tshark on eth0 (capture)                                     │  │
│  │ entrypoint.sh supervisor:                                    │  │
│  │   Chromium · Xvfb · x11vnc · websockify · tshark ·          │  │
│  │   listener · pulseaudio · _cdp_forwarder                    │  │
│  │   (each is restarted on crash; the controller is the        │  │
│  │   old _cdp_forwarder that proxies 0.0.0.0:9222 → 127.0.0.1:9223) │  │
│  └─────────────────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────────────┘
```

## How a `tool` command reaches the browser

1. The user starts the container: `docker compose up -d`.
2. The container's `entrypoint.sh`:
   - Creates a veth pair as a stable capture point (best-effort; if
     `unshare -n` is blocked by Docker seccomp, the pair won't be
     created and capture falls back to `eth0`).
   - Starts PulseAudio in dummy mode and loads a `virtual_mic`
     null-sink.
   - **Starts Xvfb on `:99`** (Phase 1) — a virtual 1920×1080
     framebuffer that Chromium can render into.
   - **Starts x11vnc on `:5900`** (Phase 1) — exposes the X display
     as a VNC server so a human can drive it with a real mouse.
   - **Starts websockify on `:6080`** (Phase 3) — serves the noVNC
     web UI and proxies WebSocket↔TCP traffic to x11vnc. The host
     reaches it through `6080:6080`.
   - Launches Chromium with `--ozone-platform=x11` so it renders
     into Xvfb (Phase 2). CDP binds to `127.0.0.1:9223`. To use
     legacy `--headless=new` mode, set `USE_X_DISPLAY=0`.
   - Starts a tiny TCP forwarder on `0.0.0.0:9222` that proxies to
     `127.0.0.1:9223`. (Chromium 131+ ignores
     `--remote-debugging-address`; this is the workaround.)
   - Starts `tshark` on the capture interface.
   - Supervises all of the above; restart on crash.
3. The user (or Pi) sources `env.bash` from the project root, which
   sets `CDP_URL=http://localhost:9222` and puts the `tool`
   dispatcher on PATH. `print_vnc_url` prints the URLs.
4. `tool <cmd>` runs a Python script under `tools/`. Each script
   opens a Playwright CDP connection, does its thing, closes the
   connection. No long-lived state in the tool layer itself.

The browser is **never relaunched by the agent**. The container's
supervisor owns the browser lifecycle. If Chromium crashes, the
supervisor restarts it; the agent's only response is to call
`tool browser --check` again and recover.

## How audio flows in both directions

The full mechanics are in [`audio-pipeline.md`](audio-pipeline.md).
The short version:

| Direction | Path |
|---|---|
| **Agent → remote** | `tool stream --speak "..."` → `edge-tts` → WAV → `AudioContext.decodeAudioData` → `sender.replaceTrack(ttsTrack)` on every captured `RTCPeerConnection`. The fake silent track is restored when the TTS ends. |
| **Remote → agent** | `parec --device=virtual_mic.monitor` reads the audio Chromium plays to the `virtual_mic` sink. VAD + Vosk transcribe; files appear in `data/transcripts/`. The agent polls with `tool transcribe --get-latest`. |

## What persists

| Persists across sessions | Persists across container restarts | Does not persist |
|---|---|---|
| Browser tabs, scroll, focus | Chromium profile (login cookies, IndexedDB) | In-progress form text |
| `data/chromium-profile/` contents | Service workers | Hover state, ephemeral modals |
| `data/transcripts/` (we don't delete) | `data/vosk-models/` (downloaded once via `tool listener --setup`) | The audio controller's init script (re-install after `tool browser --url`) |
| `data/vosk-models/` (downloaded once) | | |

## What is *not* in the project anymore

These were in earlier versions and have been removed:

- `install.sh` (host installer for many distros) — replaced by the Docker image
- `pynput`, `mss`, `Xlib`, `xdotool` — replaced by Playwright CDP
- `v4l2loopback` + PulseAudio as the audio path — replaced by Chromium's built-in `--use-fake-device-for-media-stream` and the Web Audio API
- A separate network namespace for Chromium — the `entrypoint.sh` veth-pair plan is best-effort fallback only; in practice Chromium runs in the container's main netns
- Host-side `setup/setup_*_namespace.sh` and `setup/setup_virtual_devices.sh` — moved into the container
- Hardcoded credentials in `login_teams.py` — read from `$TEAMS_EMAIL` / `$TEAMS_PASSWORD`

## Where the protocol lives

| If you want to know… | Read this |
|---|---|
| The 4-step perceive/reason/act/observe loop | `.pi/skills/browser-interaction/SKILL.md` and `.pi/skills/teams-agent-loop/SKILL.md` |
| How to drive a specific tool | `tool <cmd> --help` |
| How audio capture actually works | `docs/audio-pipeline.md` |
| How to validate a contact before calling | `.pi/skills/contacts/SKILL.md` and `config/contacts.yaml` |
| What to do when stuck | `docs/troubleshooting.md` and `.pi/skills/error-recovery/SKILL.md` |
| Why the code is the way it is | `docs/dev-notes.md` |
