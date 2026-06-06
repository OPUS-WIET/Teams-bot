# Dev notes

Looser, more candid notes on how this project got to its current
state. If you're trying to understand a non-obvious choice in the
code, this is where it's explained.

## The network namespace plan was a good idea that didn't survive contact with Docker

`entrypoint.sh` still contains code to create a veth pair
(`veth0-teams` ↔ `veth0-host`) and put Chromium in a separate
network namespace. The intent was to give the agent a stable
capture interface (`veth0-host` for tshark) and isolate Chromium
from the rest of the host network.

What happened: Docker's default seccomp profile blocks `unshare
-n`. The veth pair creation sometimes works and sometimes
doesn't, depending on the kernel and the container runtime
version. The `entrypoint.sh` handles this gracefully:

```
[entrypoint] veth create failed (continuing — will capture on main iface)
```

…and falls back to capturing on `eth0`. In practice, **we always
fall back to `eth0`**, and that's fine — Chromium's traffic
goes out on the default route and tshark sees it.

The `env.bash` default `CDP_URL` was originally
`http://10.200.200.2:9222` (the IP of the veth inside the
container). This was wrong for the fallback case — when the veth
isn't created, the browser listens on `127.0.0.1:9223` and is
exposed via the forwarder on `0.0.0.0:9222` (the published port).
The default is now `http://localhost:9222`, which is correct in
both cases.

**Lesson**: if you're tempted to "clean up" the netns code in
`entrypoint.sh`, leave it. It documents the original intent and
the supervisor's fallback handling is correct.

## PulseAudio is in the container, not on the host

The container runs its own PulseAudio daemon (in dummy mode, with
`--disable-shm`). The `virtual_mic` null-sink is a container-local
sink. The host's PulseAudio (or PipeWire) doesn't know about it.

This means:

- You cannot capture from the host with `parec` and have it see
  the container's `virtual_mic.monitor`. They are different
  PulseAudio instances.
- The system-capture (`tool listener --capture-system`) **must
  run inside the container**, with `parec` pointing at the
  container's sink monitor.

The container's `parec` runs as a child of `listener.py`. There's
no need to manage it as a separate service.

## The WebSocket audio-capture path doesn't work, and the CSP is why

The codebase has two audio-capture paths:

1. `__teamsStreamRemote(wsUrl)` (page-side JS) → `tool listener
   --start` (host-side WebSocket server on `ws://0.0.0.0:9224`).
   This was the original design.

2. `parec --device=virtual_mic.monitor` → `tool listener
   --capture-system` (in-container foreground command). This is
   the one that works.

Path 1 fails because of Teams' Content Security Policy. The page's
`connect-src` directive allows only:

- `'self'`, `blob:`, `data:`, `https:`
- `http://localhost:4318`
- `ws://localhost:8097`
- `wss://*.trouter.skype.com`
- `wss://*.trouter-df.teams.microsoft.com`
- `wss://*.trouter.teams.microsoft.com`
- `wss://*.pptservicescast.edog.officeapps.live.com`
- `wss://*.pptservicescast.officeapps.live.com`
- `wss://pptservicescast.edog.officeapps.live.com`
- `wss://pptservicescast.officeapps.live.com`
- `wss://augloop.office.com`
- `wss://augloop-dogfood.officeppe.com`
- `wss://*.augloop-dogfood.officeppe.com`
- `wss://*.augloop.office.com`
- `wss://augloop.svc.cloud.microsoft`
- `wss://*.augloop.svc.cloud.microsoft`
- `wss://*.pushfp.svc.ms`
- `wss://*.pushfs.svc.ms`

Our listener is on `ws://localhost:9224`, which is not in the
list. The browser refuses the connection with:

> Refused to connect to 'ws://localhost:9224/' because it violates
> the following Content Security Policy directive: "connect-src
> ... ws://localhost:8097 wss://*.trouter.skype.com ..."

The workarounds we considered and rejected:

- **Run a TLS-terminating proxy in front of the listener, with
  `wss://` instead of `ws://`**: still violates CSP because the
  host isn't in the allowlist.
- **Patch Teams' CSP via a Chrome extension**: Chromium's
  `--use-fake-device-for-media-stream` doesn't load extensions by
  default, and adding `--load-extension` would require packaging
  one. Way too much complexity.
- **Use `http://localhost:4318`**: this is allowed, but it's
  HTTP, not WebSocket. Would require a different transport.
- **Use a CSP-permitted host**: there's no host in the list that
  we control. The trouter/skype/augloop hosts are Microsoft
  infrastructure.

So the WebSocket path is dead. The code is still there because
deleting it would lose a useful diagnostic: `tool stream
--capture-remote-status` will report `taps: 0` and `ws_state: 3`
(closed), which is a quick way to confirm the page is up but the
CSP is blocking the connection.

## Why the receiver-track `MediaStream` tap doesn't reach PulseAudio

We tried to capture the WebRTC receiver audio by attaching it to
a `<audio>` element:

```js
const stream = new MediaStream([receiverTrack]);
const audio = new Audio();
audio.srcObject = stream;
audio.autoplay = true;
document.body.appendChild(audio);
```

The intent: route the receiver's audio through Chromium's audio
service → PulseAudio → `parec`. In a real browser, this works
(you'd hear the remote party). In headless Chromium with the
fake-device flags, it doesn't.

We confirmed by checking the receiver track's level with Web
Audio API. `maxLevel` was 0.0001 — i.e. the track *is* live, but
no audio is being delivered to it. Either:

- The remote party isn't actually sending audio (most likely
  with test contacts), or
- Chromium is decoding the audio internally and the Web Audio
  pipeline doesn't see it.

Either way, the `<audio>` element's autoplay either didn't fire
or produced no output. The sink-inputs on `virtual_mic` were
unchanged.

The breakthrough: even without the `<audio>` element, Chromium's
audio service in this headless setup **does** render the
WebRTC-decoded audio to the default sink (`virtual_mic`). We
don't fully understand why — the audio service probably has
some default behavior for media streams that bypasses the normal
`<audio>` autoplay path. The fact is: `parec` on
`virtual_mic.monitor` reads the audio, regardless of whether
anything is visibly playing in the page.

**Lesson**: don't trust intuition about headless audio. Test
directly with `parec` and check the actual levels.

## Vosk and the "the" problem

The Vosk model (English, lgraph) almost always prefixes
transcripts with "the" or appends "the". This is a model
artifact, not a bug. The transcripts we got look like:

- "the hello how are you the"
- "the are you doing here"
- "the can you say about yourself"

If you strip the leading "the" and trailing "the", the
transcripts are usable. The conversational loop does this
informally (the LLM just reads the whole string and
understands). If you wanted to post-process, you could
sed the strings.

## Timezones and the `get_latest` fix

The container's system clock is in UTC. `time.strftime` in the
listener produces filenames like `transcript-20260606-064703.txt`
(06:47 UTC). The host runs in CEST, so 06:47 UTC is 08:47 local.

The original `get_latest` sorted by filename (lexicographic
max). The bug: when the user is interacting around 08:00 CEST
(06:00 UTC), a file from 08:31 CEST (= 06:31 UTC) sorts
**after** files from 08:47 CEST (= 06:47 UTC), because 06:31 <
06:47 as strings — even though 08:31 < 08:47 in wall-clock time.

This made the loop "miss" the most recent transcript for the
first ~3 minutes of any new session. The fix: sort by
filesystem `st_mtime`, which is wall-clock on the host's
filesystem.

**The `modified_iso` field** in the `get_latest` response is
derived from `st_mtime` (in UTC, ISO format). The `timestamp`
field is parsed from the filename (also UTC). They will disagree
on day boundaries — that's expected and not a bug.

## File ownership: the listener runs as root, the host reads fine

`parec` and `listener.py` run as root inside the container. The
files they write to `/data/transcripts/` are root-owned. The
`/data/` mount is 0777 inside the container, so the host user
can read and write to it without `chown`. No special handling
needed.

## Why we don't tear down on every task

The system-capture (`parec` + `listener.py`) is a long-lived
process inside the container. We could tear it down after
every call, but:

- It takes 2–3 seconds to start up (model loading is the
  bottleneck).
- It doesn't consume significant resources when silent
  (Vosk is idle until VAD triggers).
- The `parec` → sink-monitor connection is the only way we
  capture audio, and we want it always on during a session.

The teardown is documented in the tutorials (Step 8 of
tutorial 2). It's just `pkill` on the listener and parec
processes.

## The `_cdp_forwarder.py` is needed because Chromium 131+ ignores `--remote-debugging-address`

Chromium 131 changed the default for the CDP server: it binds
to `127.0.0.1` only, and the `--remote-debugging-address` flag
is silently ignored. This means Chromium in the container
listens on `127.0.0.1:9223` and nothing else.

The forwarder (`tools/_cdp_forwarder.py`) is a 50-line Python
script that proxies `0.0.0.0:9222` (the published port) to
`127.0.0.1:9223` (Chromium's actual listen address). The
host's `localhost:9222` reaches the forwarder, which reaches
Chromium.

If you see `localhost:9222` working and the container's
`127.0.0.1:9222` not, that's expected — the forwarder listens
on the container's main interface, not on the loopback. The
docker-compose port publish (`9222:9222`) reaches the
forwarder via the bridge network.

## Things that look like bugs but aren't

- **`pactl list sinks short` shows only `virtual_mic`**: that's
  by design. The entrypoint loads a single null-sink and makes
  it the default. There's no `virtual_speaker` sink because we
  don't need one — we only need a sink that Chromium writes to.
  The myth that "we need a `virtual_speaker` for system
  capture" is leftover from a previous version of the project.
- **The first `tool stream --speak` after a container restart
  can fail**: the init script needs to be installed for the
  new context. `tool stream` does install it on every call,
  so subsequent calls work. The first call may need a retry.
- **`pactl` warnings about "no global default"**: harmless. The
  container is in dummy mode and some PulseAudio subsystems
  aren't fully initialized. Doesn't affect anything we do.

## Future directions (not implemented, but on the radar)

- **Better Vosk model selection**: the lgraph model is large
  (~128 MB) and slow to load. A small model
  (`vosk-model-small-en-us-0.15`, ~40 MB) would be faster.
- **Speaker diarization**: Vosk can identify who spoke when,
  with the right configuration. We don't use this because the
  calls are typically 1-on-1.
- **Streaming transcripts** (instead of files): we'd use
  `tool transcribe --follow` and have the agent react in
  real-time. The current file-based design is simpler and
  matches how the LLM consumes text.
- **Multi-language**: Vosk has separate models per language.
  Switching the model and re-running `--capture-system` is
  the right way to add non-English support.
- **Audio from the host mic** (instead of TTS): would require
  the agent to be on a machine with a real audio device and
  a way to feed it into the container. Not in scope for the
  headless/Docker design.
