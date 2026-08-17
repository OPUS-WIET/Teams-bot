# Plan: physical operation of the in-container browser

Goal: let a human **see and physically click** the Chromium that runs
inside the `teams-agent` container, while keeping the existing CDP-based
`tool` layer fully working and unmodified.

## 1. Scope

### In scope
- Add a virtual display server (Xvfb) inside the agent container.
- Switch Chromium from `--headless=new` to the X display, preserving
  the 1920×1080 viewport contract.
- Expose the display via VNC (x11vnc) so a human can connect with a
  native VNC client or the bundled `theasp/novnc` web viewer.
- Add a `VNC_PASSWORD` env var so the VNC port isn't wide open.
- Update `entrypoint.sh` to supervise Xvfb + x11vnc alongside
  Chromium, tshark, the listener, and the forwarder.
- Document the new mode in `README.md`, `AGENTS.md`, and the
  `browser-interaction` skill.

### Out of scope (explicitly deferred)
- Switching the audio pipeline. The current `--use-fake-device-for-media-stream` keeps
  working; we only revisit it as a follow-up if the VNC testing
  exposes a real problem.
- Recording the X display (`recordmydesktop` / ffmpeg `x11grab`).
  The CDP screencast path (`tool capture`) already covers screenshots.
- Multi-user / multi-display. There is one display, one viewer.
- WebRTC behavior tuning. If a real X display changes SDP negotiation
  enough to break Teams, we revert to `--headless=new` behind a
  feature flag.

### Non-goals
- We do **not** want to remove the CDP-only path. It is the
  lighter, lower-risk default and remains the way Pi drives the
  browser.
- We do **not** want a host-side X server. The whole point of the
  container is to keep the host clean.

## 2. Architecture

### Current
```
┌──────────────────────────────────────────────────────────────┐
│  HOST                                                        │
│   Pi → tool <cmd> → CDP @ http://localhost:9222              │
└────────────────────────────┬─────────────────────────────────┘
                             │ docker compose port
┌────────────────────────────▼─────────────────────────────────┐
│  CONTAINER: teams-agent                                      │
│   Chromium 131  --headless=new                                │
│   PulseAudio (virtual_mic)                                    │
│   tshark, listener, _cdp_forwarder                            │
└──────────────────────────────────────────────────────────────┘
```

### After
```
┌──────────────────────────────────────────────────────────────┐
│  HOST                                                        │
│   Pi → tool <cmd> → CDP @ http://localhost:9222              │
│   Human → VNC viewer  → http://localhost:6080   (noVNC web)  │
│                  → vnc://localhost:5900          (native)    │
└──────────────┬──────────────────────────────┬────────────────┘
               │ :9222 / :6080 / :5900       │
┌──────────────▼──────────────────────────────▼────────────────┐
│  CONTAINER: teams-agent                                      │
│   Xvfb :99  ←──  x11vnc  ←──  (port 5900)                  │
│       │                                                      │
│       └─ $DISPLAY  ──►  Chromium 131 (no --headless)         │
│                              │ CDP :9223 (internal)          │
│                              ▼                               │
│                       _cdp_forwarder :9222 → host :9222      │
│   PulseAudio (virtual_mic)   (unchanged)                     │
│   tshark, listener           (unchanged)                     │
└──────────────────────────────────────────────────────────────┘
```

Process tree inside the container after the change:

```
entrypoint.sh (PID 1, supervisor)
├── Xvfb :99 -screen 0 1920x1080x24
├── x11vnc -display :99 -rfbport 5900 -forever -shared \
│            -rfbauth /root/.vnc/passwd
├── (optional) websockify 6080 localhost:5900     # if in-container
├── chromium  (no --headless=new, DISPLAY=:99)
├── _cdp_forwarder.py  (CDP :9222 → :9223)
├── tshark  (untouched)
├── pulseaudio  (untouched)
└── listener.py --capture-system  (untouched)
```

## 3. Stack choice

| Option | Stack | Pros | Cons |
|---|---|---|---|
| **A: in-container VNC only** | `xvfb` + `x11vnc` inside agent, native VNC client on host | small image, no second container | user must install a VNC client |
| **B: in-container VNC + bundled noVNC** | A + `websockify` in agent, no VNC client needed | zero host install, browser-only | larger image, two processes in one container |
| **C: in-container x11vnc + theasp/novnc sidecar** | `xvfb` + `x11vnc` in agent, theasp/novnc in a profile-gated sidecar (already templated in compose) | clean separation, well-maintained viewer, single image for the viewer | second container (only when profile enabled) |
| **E: in-container x11vnc + in-container websockify** ✅ | `xvfb` + `x11vnc` + `websockify` + `novnc` all in agent | no sidecar, no port collisions, single image, single container | adds ~5 MB to the agent image |

**Decision: Option E.** After Phase 1+2 succeeded, Option C's
theasp/novnc sidecar turned out to have a hidden issue: its
bundled Xvfb tries to bind `:99`, which is already taken by the
agent's Xvfb. The sidecar's Xvfb fails, which (depending on the
supervisord config) can cascade and prevent its websockify from
starting. Rather than fork a custom sidecar, we run websockify
directly inside the agent — same UX, no extra container, no port
collisions. The bundled `novnc` (Ubuntu) and `python3-websockify`
packages give us everything we need.

**What the plan originally said vs. what was built**:
- Phase 1 — Xvfb + x11vnc in agent. **Built as planned.**
- Phase 2 — Chromium on X11. **Built as planned.**
- Phase 3 — noVNC web viewer. **Originally Option C (sidecar);**
  **built as Option E (in-container).** The compose's `vnc` sidecar
  was removed; the agent publishes `6080:6080` directly.
- Phase 4 — audio verification. **Already covered during Phase 2:**
  `parec` still captures from `virtual_mic.monitor`, the listener
  still produces transcripts, `--use-fake-device-for-media-stream`
  is unchanged. The `USE_FAKE_MEDIA=0` toggle is in place but
  defaulted off; flipping it is a one-env-var change with no
  rebuild.
- Phase 5 — docs. **This phase.**

Fallback retained: Option A (x11vnc only, native VNC client on
host) is still valid; just set `NOVNC_AUTOSTART=0` in `.env` to
disable the in-container websockify.

## 4. Files to change

### 4.1 `Dockerfile`
Add packages and a build step for the VNC password file:

```dockerfile
RUN apt-get install -y --no-install-recommends \
        xvfb x11vnc websockify \
        libxkbcommon-x11-0 libxcomposite1 libxdamage1 libxrandr2 \
        libgbm1 libpango-1.0-0 libcairo2 libnss3 \
        libxshmfence1 libxext6 libxfixes3 libxrender1 \
        ...
```

Add an env-var default:

```dockerfile
ENV USE_X_DISPLAY=1 \
    USE_FAKE_MEDIA=1 \
    VNC_DISPLAY=:99 \
    VNC_PORT=5900 \
    VNC_WEB_PORT=6080 \
    VNC_GEOMETRY=1920x1080x24 \
    VNC_PASSWORD=
```

(Add `USE_X_DISPLAY=0` as a kill-switch so we can flip back to
`--headless=new` without rebuilding the image.)

### 4.2 `entrypoint.sh`

Replace the Chromium `CHROMIUM_CMD` block:

```bash
USE_X_DISPLAY="${USE_X_DISPLAY:-1}"
USE_FAKE_MEDIA="${USE_FAKE_MEDIA:-1}"

if [ "$USE_X_DISPLAY" = "1" ]; then
    CHROMIUM_CMD+=(
        --ozone-platform=x11
        # no --headless=new
        # no --disable-gpu (let X render)
    )
else
    CHROMIUM_CMD+=(
        --headless=new
        --disable-gpu
    )
fi

if [ "$USE_FAKE_MEDIA" != "1" ]; then
    # Strip the fake-media flags so Chromium sees the real PulseAudio
    # source (virtual_mic.monitor). With USE_X_DISPLAY=1 this exposes
    # audio; with USE_X_DISPLAY=0 we have no audio at all.
    # Reset CHROMIUM_CMD without the fake-media flags by rebuilding
    # from a base list — see implementation note.
    :
fi
```

> **Implementation note**: the cleanest way to make `USE_FAKE_MEDIA`
> toggleable is to build `CHROMIUM_CMD` from a base list (the
> always-on flags) and then conditionally append the two
> `--use-fake-*` flags. The current entrypoint has them baked in
> the `CHROMIUM_CMD=( ... )` literal; the refactor moves them to a
> conditional append after the literal.

Add a `start_xvfb` and `start_x11vnc` function pair, mirroring the
existing `start_chromium` / `start_tshark` pattern:

```bash
XVFB_PID=""
X11VNC_PID=""

start_xvfb() {
    log "starting Xvfb on ${VNC_DISPLAY} (${VNC_GEOMETRY})"
    Xvfb "${VNC_DISPLAY}" -screen 0 "${VNC_GEOMETRY}" -ac -nolisten tcp \
        > "$LOG_DIR/xvfb.log" 2>&1 &
    XVFB_PID=$!
    sleep 1
    if ! kill -0 "$XVFB_PID" 2>/dev/null; then
        log "ERROR: Xvfb died; check $LOG_DIR/xvfb.log"
        exit 1
    fi
    export DISPLAY="${VNC_DISPLAY}"
}

start_x11vnc() {
    local passwd_args=()
    if [ -n "${VNC_PASSWORD:-}" ]; then
        mkdir -p /root/.vnc
        x11vnc -storepasswd "$VNC_PASSWORD" /root/.vnc/passwd 2>/dev/null
        passwd_args=(-rfbauth /root/.vnc/passwd)
    fi
    log "starting x11vnc on :${VNC_PORT} -> ${VNC_DISPLAY}"
    x11vnc -display "${VNC_DISPLAY}" -rfbport "${VNC_PORT:-5900}" \
           -forever -shared -bg -o "$LOG_DIR/x11vnc.log" \
           "${passwd_args[@]}" \
        > /dev/null 2>&1
    X11VNC_PID=$(pgrep -x x11vnc | head -1 || true)
    log "x11vnc pid ${X11VNC_PID:-unknown}"
}
```

Hook them into the supervisor loop right after `start_pulseaudio`:

```bash
if [ "$USE_X_DISPLAY" = "1" ]; then
    start_xvfb
    start_x11vnc
fi
```

Add watchdog branches in the `while true` loop:

```bash
if [ "$USE_X_DISPLAY" = "1" ]; then
    if ! kill -0 "$XVFB_PID" 2>/dev/null; then
        log "xvfb died; restarting"
        start_xvfb
        # Chromium lost its display; restart it too.
        kill "$CHROMIUM_PID" 2>/dev/null || true
        sleep 1
        start_chromium
    fi
    if [ -n "$X11VNC_PID" ] && ! kill -0 "$X11VNC_PID" 2>/dev/null; then
        log "x11vnc died; restarting"
        start_x11vnc
    fi
fi
```

Add to `cleanup`:

```bash
[ -n "$XVFB_PID" ]   && kill "$XVFB_PID"   2>/dev/null || true
[ -n "$X11VNC_PID" ] && kill "$X11VNC_PID" 2>/dev/null || true
pkill -x xvfb    2>/dev/null || true
pkill -x x11vnc  2>/dev/null || true
```

### 4.3 `docker-compose.yml`

Make the `vnc` service functional:

```yaml
  vnc:
    image: theasp/novnc:latest
    container_name: teams-agent-vnc
    profiles: ["debug"]
    ports:
      - "6080:8080"
    environment:
      - DISPLAY=:99
      - VNC_RESIZE=true
      - VNC_PORT=5900
    depends_on:
      - agent
    networks:
      - agent-net
```

The `theasp/novnc` image runs a websockify that proxies web → VNC.
It needs to talk to the agent container's port 5900 over the shared
`agent-net` network. We add it to the same network and rely on the
container DNS.

Add port 5900 to the agent container (for native VNC clients):

```yaml
  agent:
    ports:
      - "9222:9222"   # CDP (unchanged)
      - "5900:5900"   # VNC (new, optional; remove if VNC_PASSWORD unset)
```

### 4.4 `env.bash`

Add a helper that prints the VNC URL(s):

```bash
print_vnc_url() {
    local host="localhost"
    echo "VNC web viewer:  http://${host}:6080/vnc.html?autoconnect=1&resize=scale"
    echo "VNC native URI:  vnc://${host}:5900"
}
```

Add `VNC_PASSWORD` to the documented env vars in `_tool_help`.

### 4.5 `.gitignore`

```gitignore
logs/xvfb.log
logs/x11vnc.log
```

### 4.6 `setup/setup_inside_container.sh`

Add Xvfb and x11vnc to the `status` command:

```bash
echo
echo "=== Display server ==="
pgrep -af Xvfb   || echo "  Xvfb not running"
pgrep -af x11vnc || echo "  x11vnc not running"
echo "DISPLAY=${DISPLAY:-unset}"
```

## 5. Configuration

| Env var | Default | Purpose |
|---|---|---|
| `USE_X_DISPLAY` | `1` | `0` to fall back to `--headless=new` |
| `USE_FAKE_MEDIA` | `1` | `0` to drop `--use-fake-device-for-media-stream` and `--use-file-for-fake-audio-capture`; Chromium then uses the real PulseAudio source |
| `VNC_DISPLAY`   | `:99` | Xvfb display number |
| `VNC_PORT`      | `5900` | x11vnc TCP port |
| `VNC_WEB_PORT`  | `6080` | noVNC web port (only the sidecar) |
| `VNC_GEOMETRY`  | `1920x1080x24` | Xvfb screen size |
| `VNC_PASSWORD`  | *(empty)* | if set, x11vnc requires it; if empty, VNC is open |

`VNC_PASSWORD` is the only one that should be set per-deployment. The
rest are sensible defaults. `USE_FAKE_MEDIA` is left at `1` unless
Phase 4 finds a real conflict.

## 6. Phases

Each phase is independently shippable. Don't move on until the
previous one is verified.

### Phase 0 — Planning (this document)
- Capture the design in `docs/vnc-physical-operations.md`.
- Get sign-off from the user.

### Phase 1 — Add Xvfb + x11vnc to the agent container (Chromium unchanged)
Goal: prove the supervisor can run Xvfb and x11vnc without affecting
anything else.

- Add packages to `Dockerfile`.
- Add `start_xvfb` / `start_x11vnc` and the cleanup/watchdog bits to
  `entrypoint.sh`.
- Do **not** change Chromium flags. `--headless=new` stays.
- Build & run. Verify:
  ```bash
  docker exec teams-agent pgrep -a Xvfb
  docker exec teams-agent pgrep -a x11vnc
  docker exec teams-agent bash -c 'DISPLAY=:99 xdpyinfo | head -5'
  tool browser --check    # still works
  ```
- From the host, a native VNC client should connect to `localhost:5900`
  and see a black/empty display (Chromium is still headless, so nothing
  is on it yet). That's fine.

### Phase 2 — Switch Chromium to use the X display
Goal: Chromium renders into Xvfb instead of headless.

- In `entrypoint.sh`, when `USE_X_DISPLAY=1`:
  - Drop `--headless=new`.
  - Drop `--disable-gpu` (X11 needs it; without it Chromium will
    log `gl_initializer_win.cc(154)] Creating VirtualRoot` and lose
    WebGL; we don't need WebGL for Teams but keep it for completeness).
  - Add `--ozone-platform=x11` (forces X11 even when Ozone would
    default to headless).
  - Set `DISPLAY=:99` in the environment.
- Build & run. Verify:
  ```bash
  tool browser --check
  tool browser --url https://teams.live.com/v2/
  tool capture -o captures/with_x.png
  ```
  The screenshot should be 1920×1080 and look identical to the
  headless version.
- Connect a VNC client to `localhost:5900`. You should see the
  Teams landing page.

### Phase 3 — Enable the noVNC web viewer (built as Option E)
Goal: visit `http://localhost:6080` in a browser and click.

- Add `novnc` and `python3-websockify` packages to `Dockerfile`.
- Add `start_novnc()` to `entrypoint.sh`, wired into the supervisor
  loop and cleanup. Starts `websockify --web=/usr/share/novnc 6080
  localhost:5900`. Gated by `NOVNC_AUTOSTART`.
- Remove the `vnc` sidecar from `docker-compose.yml` (its bundled
  Xvfb conflicted with the agent's). The agent publishes `6080:6080`
  directly.
- Open `http://localhost:6080/vnc.html?autoconnect=1&resize=scale`
  in a host browser. The Teams page appears with a real mouse
  cursor. Manual click events reach the page.
- Verified end-to-end via a Python WebSocket client that completes
  the RFB handshake through `localhost:6080` → `websockify` →
  `x11vnc` and back.

### Phase 4 — Audio pipeline verification (covered during Phase 2)
Goal: make sure `--use-fake-ui-for-media-stream` and
`--use-fake-device-for-media-stream` still behave as before.

- Effectively verified during Phase 2 verification:
  - `pactl list short sinks` shows `virtual_mic` (s16le 2ch 48000Hz).
  - `parec --device=virtual_mic.monitor --file-format=wav` writes
    a non-empty WAV from inside the container.
  - The Vosk listener (`tools/listener.py --capture-system`) is
    running and producing transcripts as before.
  - `--use-fake-device-for-media-stream` and
    `--use-file-for-fake-audio-capture` flags are unchanged.
- The `USE_FAKE_MEDIA` env var is in place to toggle these flags
  off (so Chromium sees the real PulseAudio source) without a
  rebuild. Default is `1` (current behavior). Flip to `0` only if
  a follow-up test reveals a conflict.
- Keep it (default; current behavior).

This is observational; no code change unless something breaks.

### Phase 5 — Polish + docs
- Update `README.md` with a "Watching the browser" section.
- Update `AGENTS.md` to mention VNC and the `USE_X_DISPLAY` flag.
- Update `.pi/skills/browser-interaction/SKILL.md` to note that the
  same browser is reachable via VNC.
- Update `docs/architecture.md` diagram.
- Add a VNC troubleshooting note to `docs/troubleshooting.md`.

## 7. Verification matrix

| What | How |
|---|---|
| Xvfb is running | `docker exec teams-agent pgrep -a Xvfb` |
| x11vnc is running | `docker exec teams-agent pgrep -a x11vnc` |
| Chromium is on the X display | `docker exec teams-agent bash -c 'DISPLAY=:99 xdotool getactivewindow'` or just `xdpyinfo \| head` |
| Native VNC works | `vncviewer localhost:5900` from host |
| noVNC works | `curl -I http://localhost:6080` returns 200 |
| CDP still works | `tool browser --check` returns ok |
| Existing screenshots unchanged | `tool capture -o pre.png && (build) && tool capture -o post.png && diff` |
| Audio still works | `docker exec -d teams-agent parec --device=virtual_mic.monitor --file-format=wav /tmp/test.wav` then play it back |
| Chromium restarts on Xvfb crash | kill Xvfb, wait 5s, check supervisor logs |
| Password protects VNC | set `VNC_PASSWORD`, reconnect, verify prompt |

## 8. Risks & mitigations

| Risk | Severity | Mitigation |
|---|---|---|
| WebRTC SDP negotiation changes with real X display | M | Test in Phase 4; `--use-fake-ui-for-media-stream` keeps the gUM flow identical |
| `--use-fake-device-for-media-stream` overrides PulseAudio | M | Phase 4 verifies; flag set in env so we can flip it |
| VNC password leaks | H | Document; default to empty (LAN only); document `VNC_PASSWORD` usage |
| Container size grows ~80–100 MB | L | Acceptable; build is already a 1.5 GB Playwright image |
| Chromium restart storm when Xvfb dies | M | Already covered by the supervisor loop; we kill Chromium when Xvfb dies |
| Memory growth (framebuffer ~120 MB) | L | Already 1+ GB; acceptable |
| VNC exposes the entire session including login cookies | H | VNC_PASSWORD or bind only to 127.0.0.1; document the threat model |
| `theasp/novnc` image tag moves | L | Pin a digest in compose |
| `x11vnc` CVE history | L | Use the jammy package; scan in CI |

## 9. Rollback

Per-phase:

- **Phase 1**: revert `Dockerfile` packages and the `start_xvfb` /
  `start_x11vnc` blocks in `entrypoint.sh`. Zero behavioral change.
- **Phase 2**: set `USE_X_DISPLAY=0` in the environment. No rebuild.
- **Phase 3**: don't run `docker compose --profile debug up`. The
  sidecar is opt-in.

A single revert: restore the previous file contents for each phase
(keep manual snapshots or a patch series next to this plan document).

## 10. Resolved decisions

1. **VNC password handling at deploy time** — **use `.env`**.
   `VNC_PASSWORD` lives in `.env` (alongside `TEAMS_PASSWORD`).
   Empty value means VNC is open (LAN-only deployments).
2. **noVNC sidecar `debug` profile** — **kept profile-gated**. The
   CDP-only path remains the default. Run with
   `docker compose --profile debug up -d` when VNC is needed.
3. **`USE_FAKE_MEDIA` env var** — **added to the entrypoint** so
   `--use-fake-device-for-media-stream` and
   `--use-file-for-fake-audio-capture` can be toggled at runtime.
   Default `1` (current behavior). Setting `USE_FAKE_MEDIA=0`
   removes both flags, letting Chromium see the real PulseAudio
   source (`virtual_mic.monitor`) for audio. Video then has no
   source, so this is only useful with a real camera or with a
   follow-up v4l2-loopback setup. We add the toggle now so Phase 4
   can flip it without rebuilding.
4. **Recording** — **deferred**. The `recordmydesktop` skill is
   available; if/when we want demo recordings, add it as a
   sidecar that grabs from the agent's X display. Out of scope for
   this plan.
