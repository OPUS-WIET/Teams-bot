# Teams AI Agent – Architecture Reference (Linux)

## Executive Summary

This document is the **architecture reference** for an autonomous AI agent that controls Microsoft Teams' web UI on any modern Linux distribution via visual perception and mouse/keyboard simulation. The decision-making brain is **Pi** — a minimal terminal coding agent that loads domain-specific skills on demand. All skill definitions live in separate `SKILL.md` files under `.pi/skills/`; this document describes system design, component responsibilities, and how the pieces connect — not the skill instructions themselves.[^1][^2][^3]

The `presence` subsystem (Redis pub/sub cross-machine agent availability) has been intentionally **excluded** from the current scope to keep the project simple. It can be re-added as a clean future extension without modifying any existing components.

***

## 1. System Architecture

```
┌──────────────────────────────────────────────────────────────────────┐
│                     DECISION LAYER                                   │
│                     Pi Agent (LLM)                                   │
│  Loads skills → calls tools via bash → iterates on screenshot       │
│  Models: Claude 3.5 / GPT-4o / Gemini Flash (configured in .env)    │
└──────────────────────┬───────────────────────────────────────────────┘
                       │ skill instructions + bash/read/write
┌──────────────────────▼───────────────────────────────────────────────┐
│                    TOOLS LAYER (Python)                              │
│  screen-capture │ ui-parser │ button-mapper │ clicker │ keyboard     │
│  network-capture │ av-devices │ contacts │ audit-logger              │
└──────────────────────┬───────────────────────────────────────────────┘
                       │ syscalls / X11 / netns
┌──────────────────────▼───────────────────────────────────────────────┐
│              OS / INFRASTRUCTURE LAYER (any Linux distro)            │
│                                                                      │
│  ┌─────────────────────────────────────────────────────────────┐    │
│  │  Network Namespace: teams-ns                                │    │
│  │  veth0-teams (inside) ←→ veth0-host (outside, NAT)         │    │
│  │  Chrome/Edge PWA running teams.microsoft.com                │    │
│  │  tshark listening on veth0-teams → pcap/JSONL               │    │
│  └─────────────────────────────────────────────────────────────┘    │
│                                                                      │
│  X11/Xorg or Xwayland │ PulseAudio or PipeWire │ v4l2loopback       │
│  structlog → logs/audit.jsonl                                        │
└──────────────────────────────────────────────────────────────────────┘
```

### Technology decisions

| Requirement | Solution | Rationale |
|-------------|----------|-----------|
| Teams on Linux | Chrome/Edge + `teams.microsoft.com` PWA | Official Linux path, works on all distros[^4][^5] |
| Isolated browser network | Linux network namespace `teams-ns` + `veth` pair | Kernel-level isolation; all Teams traffic on one interface[^6][^7][^8] |
| Traffic capture | `tshark` on `veth0-teams` → `.pcap` + `.jsonl` | Per-interface capture, zero cross-contamination[^9][^10] |
| Structured logs | `structlog` → JSON lines | Machine-readable, ELK-compatible audit trail[^11][^12] |
| Allowed contacts | `config/contacts.yaml` | Static allowlist validated before every outgoing action |
| A/V simulation | `v4l2loopback` + PulseAudio/PipeWire | Available on all major Linux distros, WebRTC-compatible[^13][^14] |
| Brain | Pi coding agent | Minimal, skill-extensible, all major LLMs supported[^1][^2] |

***

## 2. Linux Compatibility

The project targets any modern Linux distribution. All components are based on kernel features and standard tooling available across distros.

### Package manager detection

`install.sh` auto-detects the package manager at runtime:

| Distro family | Package manager | Examples |
|---------------|----------------|---------|
| Debian/Ubuntu | `apt` | Ubuntu, Debian, Linux Mint, Pop!_OS |
| Fedora/RHEL | `dnf` | Fedora, RHEL, Rocky Linux, AlmaLinux |
| Arch | `pacman` | Arch Linux, Manjaro, EndeavourOS |
| openSUSE | `zypper` | openSUSE Leap, Tumbleweed |

### Display server compatibility

| Session type | Status | Notes |
|-------------|--------|-------|
| X11/Xorg | ✅ Fully supported | `mss` works natively; pynput uses xorg backend[^15][^16] |
| Wayland + Xwayland | ✅ Supported | Launch browser with `--ozone-platform=x11`, set `DISPLAY=:0` |
| Pure Wayland (no Xwayland) | ❌ Not supported | Install `xwayland` or switch session to X11 |

Detect current session: `echo $XDG_SESSION_TYPE`

### Audio system compatibility

| Audio stack | Status | Notes |
|-------------|--------|-------|
| PulseAudio | ✅ Supported | Uses `module-pipe-source` via `pactl`[^17] |
| PipeWire | ✅ Supported | PulseAudio-compatible `pactl` interface available on all major distros[^18][^19] |

`setup_virtual_devices.sh` auto-detects the running audio system via `pactl info` and uses the correct setup path.

### tshark privileges

Two methods, auto-selected by `install.sh`:
- `wireshark` group membership — Debian/Ubuntu/Arch
- `setcap cap_net_raw` on the dumpcap binary — Fedora/RHEL and distros without a wireshark group

### NAT / iptables

Network namespace NAT uses `iptables`. On nftables-based distros (RHEL 9+, Fedora 34+), the `iptables-nft` compatibility shim is present by default — no additional configuration needed.

***

## 3. Network Namespace Architecture

Teams runs inside a named network namespace `teams-ns`. Inside the namespace there is only one interface: `veth0-teams`. Outside, `veth0-host` is bridged to the main network via NAT. Only traffic from the browser process launched via `ip netns exec teams-ns` is visible on `veth0-teams`, so `tshark` binds there and captures 100% of Teams traffic with zero cross-contamination.[^6][^20][^9]

X11 forwarding works unaffected because the display socket is a Unix domain socket, not a network connection. The namespace setup runs once per boot from `setup/setup_network_namespace.sh`, which uses standard `iproute2` tools available on all Linux distributions.[^7]

***

## 4. Agent Operating Loop

Pi executes an iterative four-step loop for every Teams task:

```
Goal (e.g. "Call Jan Kowalski")
    │
    ▼ Step 1 – PERCEIVE
    capture.py     → screenshot
    parse_ui.py    → JSON element list
    map_buttons.py → {label: [x,y]} map
    audit_logger.py → log "perceive"
    │
    ▼ Step 2 – DECIDE
    LLM analyzes screenshot + elements
    Selects next action: click / type / scroll / wait / done / recover
    │
    ▼ Step 3 – ACT
    click.py or type_text.py with coords from map
    audit_logger.py → log "act"
    │
    ▼ Step 4 – OBSERVE
    Wait 1–5s (action-dependent)
    Return to Step 1
    │
    ▼ TERMINATE when:
      goal confirmed │ 30 iterations │ 5× no progress │ unrecoverable error
```

***

## 5. Project Structure

```
teams-ai-agent/
├── install.sh                         ← auto-generated; distro-agnostic installer
├── AGENTS.md                          ← Pi auto-loads on every start
├── .pi/
│   └── skills/
│       ├── teams-agent-loop/SKILL.md
│       ├── screen-capture/SKILL.md
│       ├── ui-parser/SKILL.md
│       ├── button-mapper/SKILL.md
│       ├── clicker/SKILL.md
│       ├── keyboard-input/SKILL.md
│       ├── network-capture/SKILL.md
│       ├── av-virtual-devices/SKILL.md
│       ├── contacts/SKILL.md
│       ├── audit-logger/SKILL.md
│       └── error-recovery/SKILL.md
├── tools/
│   ├── capture.py
│   ├── parse_ui.py
│   ├── map_buttons.py
│   ├── click.py
│   ├── type_text.py
│   ├── scroll.py
│   ├── network_capture.py
│   ├── contacts.py
│   ├── audit_logger.py
│   └── stream.py
├── config/
│   ├── contacts.yaml
│   └── agent.yaml
├── setup/
│   ├── setup_network_namespace.sh
│   ├── teardown_network_namespace.sh
│   ├── setup_virtual_devices.sh
│   └── teardown_virtual_devices.sh
├── logs/
│   └── audit.jsonl
├── captures/
├── requirements.txt
└── README.md
```

***

## 6. AGENTS.md – Pi Project Context File

`AGENTS.md` in the project root is auto-loaded by Pi on every start. It defines the agent's purpose, environment, safety rules, and the skill routing table. Full content is in the downloadable skills package.[^21][^22]

Key rules encoded in `AGENTS.md`:
- Take a fresh screenshot at the start of every iteration; never reuse stale state
- Only contact persons listed in `contacts.yaml`; validate before every outgoing action
- Log every tool call via `audit_logger.py` immediately after execution
- Maximum 30 iterations per task; invoke `error-recovery` after 5 with no progress
- When scaffolding the project, generate a distro-agnostic `install.sh` that auto-detects the package manager and audio system

***

## 7. Skills Reference

All skill instructions are standalone `SKILL.md` files. The table below maps each skill to its file, Python tool, and purpose. Full instruction text is in the downloadable skills package.

| Skill | File path | Python tool | Purpose |
|-------|-----------|-------------|---------|
| `teams-agent-loop` | `.pi/skills/teams-agent-loop/SKILL.md` | orchestrates all | Main perceive→decide→act→observe loop |
| `screen-capture` | `.pi/skills/screen-capture/SKILL.md` | `tools/capture.py` | Screenshot; handles X11 and Xwayland |
| `ui-parser` | `.pi/skills/ui-parser/SKILL.md` | `tools/parse_ui.py` | Identify buttons, inputs, icons via OmniParser or GPT-4o[^23][^24] |
| `button-mapper` | `.pi/skills/button-mapper/SKILL.md` | `tools/map_buttons.py` | Fuzzy-match element labels to `[x,y]` coordinates |
| `clicker` | `.pi/skills/clicker/SKILL.md` | `tools/click.py` | Left/right click, double-click, scroll via pynput[^16][^25] |
| `keyboard-input` | `.pi/skills/keyboard-input/SKILL.md` | `tools/type_text.py` | Type text, special keys, shortcuts |
| `network-capture` | `.pi/skills/network-capture/SKILL.md` | `tools/network_capture.py` | tshark on `veth0-teams`; handles privilege setup per distro[^9][^10] |
| `av-virtual-devices` | `.pi/skills/av-virtual-devices/SKILL.md` | `tools/stream.py` | Virtual camera (v4l2loopback) and microphone (PulseAudio or PipeWire)[^13][^14] |
| `contacts` | `.pi/skills/contacts/SKILL.md` | `tools/contacts.py` | Load and validate allowed contact list |
| `audit-logger` | `.pi/skills/audit-logger/SKILL.md` | `tools/audit_logger.py` | Structured JSON tool audit log via structlog[^11][^12] |
| `error-recovery` | `.pi/skills/error-recovery/SKILL.md` | orchestrates others | Recover from popups, stuck UI, no-progress loops; wmctrl/xdotool fallback |

### How Pi loads skills

Pi uses progressive disclosure: only the skill `name` and `description` from the YAML front-matter are visible by default. When Pi decides a task matches a skill, it reads the full `SKILL.md` body and follows its instructions. This keeps LLM context lean — full instructions for all 11 skills are only loaded on demand.[^2][^26]

***

## 8. Configuration Files

### `config/agent.yaml`

```yaml
agent:
  id: agent_laptop_01
  display_name: Teams Agent 01

network:
  namespace: teams-ns
  interface: veth0-teams

logging:
  output: logs/audit.jsonl
  level: info
  rotation: daily
  retention_days: 30

capture:
  output_dir: captures/
  filter: "not arp and not icmp"
```

### `config/contacts.yaml`

```yaml
contacts:
  - name: Jan Kowalski
    teams_display_name: Jan Kowalski
    allowed_actions: [call, message]

  - name: Anna Nowak
    teams_display_name: Anna N.
    allowed_actions: [message]

  - name: Bot Agent 02
    teams_display_name: TeamsBot02
    notes: peer agent on server-02
    allowed_actions: [call, message]
```

***

## 9. System Dependencies

### System packages (distro-agnostic names)

`install.sh` maps these to the correct package names for the detected package manager:

| Package | apt (Debian/Ubuntu) | dnf (Fedora/RHEL) | pacman (Arch) | zypper (openSUSE) |
|---------|--------------------|--------------------|--------------|-------------------|
| iproute2 | `iproute2` | `iproute` | `iproute2` | `iproute2` |
| iptables | `iptables` | `iptables` | `iptables` | `iptables` |
| tshark | `tshark` | `wireshark-cli` | `wireshark-cli` | `wireshark` |
| v4l2loopback | `v4l2loopback-dkms` | `v4l2loopback` | `v4l2loopback-dkms` | `v4l2loopback-kmp` |
| ffmpeg | `ffmpeg` | `ffmpeg` | `ffmpeg` | `ffmpeg` |
| wmctrl | `wmctrl` | `wmctrl` | `wmctrl` | `wmctrl` |
| sox | `sox` | `sox` | `sox` | `sox` |
| Node.js | `nodejs npm` | `nodejs npm` | `nodejs npm` | `nodejs npm` |

### Python packages (`requirements.txt`)

```
mss>=9.0.0            # ultra-fast X11 screenshots
Pillow>=10.0.0
pynput>=1.7.6         # mouse and keyboard via xorg backend
opencv-python>=4.9.0
numpy>=1.26.0
rapidfuzz>=3.0.0      # fuzzy label matching in button-mapper
openai>=1.40.0        # GPT-4o vision fallback for ui-parser
structlog>=24.0.0     # structured JSON logging
pydantic>=2.0.0
python-dotenv>=1.0.0
pyaudio>=0.2.14
edge-tts>=6.1.0       # TTS for virtual microphone
pyyaml>=6.0
```

### Pi agent

```
npm install -g --ignore-scripts @earendil-works/pi-coding-agent
```

### `.env`

```
DISPLAY=:0
OPENAI_API_KEY=sk-...
AGENT_ID=agent_laptop_01
VIRTUAL_CAM_DEVICE=/dev/video10
VIRTUAL_MIC_NAME=teams_virtual_mic
TEAMS_NETNS=teams-ns
TEAMS_IFACE=veth0-teams
```

***

## 10. First-Run Checklist

| # | Step | Command | Frequency |
|---|------|---------|-----------|
| 1 | Run installer | `chmod +x install.sh && sudo ./install.sh` | Once |
| 2 | Setup network namespace | `bash setup/setup_network_namespace.sh` | Every boot |
| 3 | Setup virtual A/V | `bash setup/setup_virtual_devices.sh` | Every boot |
| 4 | Launch Teams in netns | `ip netns exec teams-ns google-chrome --app=https://teams.microsoft.com` | Every session |
| 5 | Start network capture | `python tools/network_capture.py --start --session <id>` | Every session |
| 6 | Start Pi | `pi` (in project root) | Every session |
| 7 | Give Pi a task | e.g. `Send "Hello" to Jan Kowalski` | Per task |

***

## 11. Future Extension: Agent-to-Agent Presence

If coordination between two agent instances running on separate machines becomes necessary, a lightweight presence layer can be added on top of the current design without changing any existing components:

- Add a Redis pub/sub channel (`teams-agent-presence`) as a side-channel[^27][^28]
- Each agent publishes heartbeats (`available`, `busy`, `in_call`, `offline`) to the channel
- A new `presence` skill and `tools/presence.py` tool encapsulate all pub/sub logic
- `AGENTS.md` gets one new row in the skill routing table
- No existing skills or tools need modification

---

## References

1. [Pi Coding Agent](https://pi.dev) - Pi is a minimal terminal coding harness. Adapt Pi to your workflows, not the other way around. Custo...

2. [Pi Documentation · Docs - Pi Coding Agent](https://pi.dev/docs/latest) - It is designed to stay small at the core while being extended through TypeScript extensions, skills,...

3. [Pi Coding Agent: Minimalist Terminal Workflows Training Course](https://www.nobleprog.pl/en/cc/pi1) - Pi is a minimal, extensible terminal coding agent that prioritizes control and transparency. It runs...

4. [Installing Microsoft Teams Progressive Web App (PWA) for Linux ...](https://www.aalto.fi/en/services/installing-microsoft-teams-progressive-web-app-pwa-for-linux-computers) - On this page you can find instructions for installing PWA. Microsoft Teams PWA can be installed on C...

5. [Microsoft Teams progressive web app now available on Linux](https://techcommunity.microsoft.com/blog/microsoftteamsblog/microsoft-teams-progressive-web-app-now-available-on-linux/3669846) - The PWA experience is available for both Edge and Chrome browsers running on Linux. The PWA offers a...

6. [How to Isolate a Process in a Network Namespace - OneUptime](https://oneuptime.com/blog/post/2026-03-20-isolate-process-network-namespace/view) - Run a process in its own network namespace to isolate its network access, using unshare for new proc...

7. [Network Namespaces: Isolating VM Networking - DEV Community](https://dev.to/krjakbrjak/network-namespaces-isolating-vm-networking-44o5) - This Linux kernel feature allows you to create isolated network ... Linux network namespace. Creatin...

8. [Create a Linux Network Namespace | Challenge - iximiuz Labs](https://labs.iximiuz.com/challenges/linux-network-namespace) - Learn how to create fully isolated virtual network environment using Linux network namespaces.

9. [Interfaces - Tshark](https://tshark.dev/capture/sources/) - How you get the packets

10. [tshark - Dump and analyze network traffic](https://manpages.ubuntu.com/manpages/questing/man1/tshark.1.html) - Dump and analyze network traffic

11. [structlog: Structured Logging for Python](https://www.structlog.org/en/21.1.0/examples.html) - structlog makes logging in Python faster, less painful, and more powerful by adding structure to you...

12. [Logging Best Practices - structlog 23.2.0 documentation](https://www.structlog.org/en/23.2.0/logging-best-practices.html)

13. [v4l2loopback - ArchWiki](https://wiki.archlinux.org/title/V4l2loopback) - This module allows you to create "virtual video devices". Normal (v4l2) applications will read these...

14. [Stream a mp4 video file to V4l2loopback device.01 - CK.D.Lee](https://jiafei427.wordpress.com/2019/04/15/v4l2loopback/) - Read the mp4 file and stream it to Virtual Video device using v4l2loopback, ffmpeg, gst-launch. Load...

15. [Python MSS](https://pypi.org/project/mss/) - An ultra fast cross-platform multiple screenshots module in pure python using ctypes.

16. [pynput - PyPI](https://pypi.org/project/pynput/) - Monitor and control user input devices

17. [PulseAudio Create Virtual Mic and use it in Python - Stack Overflow](https://stackoverflow.com/questions/77927819/pulseaudio-create-virtual-mic-and-use-it-in-python) - I am working on creating a virtual mic that mirrors speakers, a loopback to the mic pretty much. I w...

18. [Quick and easy Virtual Microphone for Linux. | OBS Forums](https://obsproject.com/forum/threads/quick-and-easy-virtual-microphone-for-linux.158340/) - I figured out a easy method to make a virtual microphone on Linux for use with the virtual camera in...

19. [Creating a virtual microphone on PipeWire : r/linux_gaming - Reddit](https://www.reddit.com/r/linux_gaming/comments/rfnmq1/creating_a_virtual_microphone_on_pipewire/) - One thing I used to do on PulseAudio was create a virtual microphone. In case you don't know, usuall...

20. [Network isolation using linux network namespace and connecting ...](https://riajul.hashnode.dev/network-isolation-using-linux-network-namespace-and-connecting-using-virtual-ethernet-and-bridge) - It isolates network resources like IP addresses, routes, and firewall rules from the main system. Fo...

21. [Quickstart · Docs - Pi Coding Agent](https://pi.dev/docs/latest/quickstart) - Pi Packages - install shared extensions, skills, prompts, and themes. Platform notes: Windows, Termu...

22. [Pi Coding Agent Setup Guide](https://gist.github.com/schpet/85531b6a05a5d8119e859bdec6b0e0b8) - Pi Coding Agent Setup Guide. GitHub Gist: instantly share code, notes, and snippets.

23. [[PDF] OmniParser for Pure Vision-Based GUI Agent | Microsoft Research](https://www.microsoft.com/en-us/research/wp-content/uploads/2025/01/WEF-2025_Leave-Behind_OmniParser-for-Pure-Vision-Based-GUI-Agent.pdf) - Meet OmniParser, a compact screen parsing module that converts UI screenshots into structured elemen...

24. [OmniParser for pure vision-based GUI agent - Microsoft Research](https://www.microsoft.com/en-us/research/articles/omniparser-for-pure-vision-based-gui-agent/) - Meet OmniParser, a compact screen parsing module that can convert UI screenshots into structured ele...

25. [pynput Package Documentation](https://pynput.readthedocs.io)

26. [pi/packages/coding-agent/README.md at main - GitHub](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/README.md) - Put your extensions, skills, prompt templates, and themes in Pi Packages and share them with others ...

27. [How to use Redis Pub/Sub in your Python Application | by Pavle Djuric](https://blog.devgenius.io/how-to-use-redis-pub-sub-in-your-python-application-b6d5e11fc8de) - How to implement Pub/Sub with Redis and Python. Now let's finally look at some code. In this relativ...

28. [A simple repository that implements a redis-style pub/sub ... - GitHub](https://github.com/xhluca/simple-pubsub) - A pure Python implementation of a pub/sub system that allows you to listen for messages on a channel...

