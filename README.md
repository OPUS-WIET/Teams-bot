# Teams AI Agent

An autonomous AI agent that controls Microsoft Teams' web UI on Linux via visual perception and mouse/keyboard simulation.

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                 DECISION LAYER                              │
│                 Pi Agent (LLM)                              │
│  Loads skills → calls Python tools → iterates on screenshot│
└──────────────────────┬──────────────────────────────────────┘
                       │
┌──────────────────────▼──────────────────────────────────────┐
│                 TOOLS LAYER (Python)                       │
│  capture │ parse_ui │ map_buttons │ click │ type_text      │
│  network_capture │ contacts │ audit_logger                │
└────────────────────────────────────────────────────────────┘
                       │
┌──────────────────────▼──────────────────────────────────────┐
│            OS / INFRASTRUCTURE LAYER                        │
│  X11/Xorg │ PulseAudio/PipeWire │ v4l2loopback             │
│  Linux network namespace for Teams traffic isolation       │
└────────────────────────────────────────────────────────────┘
```

## Prerequisites

- Linux with X11/Xorg or Xwayland (Pure Wayland not supported)
- Python 3.9+
- Node.js 18+
- Google Chrome or Microsoft Edge

## Quick Start

```bash
# 1. Install dependencies
chmod +x install.sh && sudo ./install.sh

# 2. Edit .env with your OPENAI_API_KEY
nano .env

# 3. Setup network namespace (once per boot)
sudo bash setup/setup_network_namespace.sh

# 4. Setup virtual devices (once per boot)
sudo bash setup/setup_virtual_devices.sh

# 5. Launch Teams in network namespace
ip netns exec teams-ns google-chrome \
  --app=https://teams.microsoft.com \
  --ozone-platform=x11

# 6. Start network capture
python tools/network_capture.py --start --session my_session

# 7. Start Pi agent
pi
```

## Project Structure

```
├── install.sh              # Auto-generated distro-agnostic installer
├── AGENTS.md               # Pi project context
├── .pi/skills/             # Skill definitions for Pi
│   ├── teams-agent-loop/   # Main agent loop
│   ├── screen-capture/     # Screenshot tool
│   ├── ui-parser/          # UI element detection
│   ├── button-mapper/      # Label to coordinate mapping
│   ├── clicker/            # Mouse simulation
│   ├── keyboard-input/     # Keyboard simulation
│   ├── network-capture/    # tshark traffic capture
│   ├── av-virtual-devices/ # Virtual camera/mic
│   ├── contacts/           # Contact list management
│   ├── audit-logger/       # Structured logging
│   └── error-recovery/     # Recovery from errors
├── tools/                  # Python tools
│   ├── capture.py          # Screen capture (mss)
│   ├── parse_ui.py         # UI parsing (CV2/GPT-4o)
│   ├── map_buttons.py      # Fuzzy label matching
│   ├── click.py            # Mouse clicks (pynput)
│   ├── type_text.py        # Keyboard input (pynput)
│   ├── scroll.py           # Scrolling
│   ├── network_capture.py  # tshark wrapper
│   ├── contacts.py         # Contact validation
│   ├── audit_logger.py     # JSONL structured logs
│   └── stream.py           # AV streaming
├── config/
│   ├── agent.yaml          # Agent configuration
│   └── contacts.yaml       # Approved contacts
├── setup/
│   ├── setup_network_namespace.sh
│   ├── setup_virtual_devices.sh
│   └── ...
├── logs/                   # Audit logs
└── captures/              # Network captures
```

## Tools

| Tool | Purpose |
|------|---------|
| `capture.py` | Take screenshots (mss, X11/Xwayland) |
| `parse_ui.py` | Detect UI elements (OmniParser or GPT-4o) |
| `map_buttons.py` | Map labels to coordinates (rapidfuzz) |
| `click.py` | Simulate clicks (pynput, X11) |
| `type_text.py` | Type text and shortcuts |
| `network_capture.py` | tshark on veth0-teams |
| `contacts.py` | Validate against contacts.yaml |
| `audit_logger.py` | JSONL audit trail (structlog) |

## Supported Distributions

| Family | Package Manager | Tested Distros |
|--------|-----------------|----------------|
| Debian/Ubuntu | apt | Ubuntu, Debian, Mint, Pop!_OS |
| Fedora/RHEL | dnf | Fedora, RHEL, Rocky |
| Arch | pacman | Arch, Manjaro |
| openSUSE | zypper | Leap, Tumbleweed |

## First-Run Checklist

| Step | Command | Frequency |
|------|---------|-----------|
| 1 | `sudo ./install.sh` | Once |
| 2 | `sudo bash setup/setup_network_namespace.sh` | Every boot |
| 3 | `sudo bash setup/setup_virtual_devices.sh` | Every boot |
| 4 | Launch Teams browser in netns | Every session |
| 5 | `python tools/network_capture.py --start` | Every session |
| 6 | `pi` | Every session |

## Skills

Load these in Pi as needed:

- `/skill:teams-agent-loop` - Main loop for Teams tasks
- `/skill:screen-capture` - Screenshots
- `/skill:ui-parser` - UI element detection
- `/skill:button-mapper` - Coordinate mapping
- `/skill:clicker` - Mouse clicks
- `/skill:keyboard-input` - Keyboard simulation
- `/skill:network-capture` - Traffic capture
- `/skill:av-virtual-devices` - Virtual camera/mic
- `/skill:contacts` - Contact validation
- `/skill:audit-logger` - Logging
- `/skill:error-recovery` - Error handling

## Configuration

### `config/contacts.yaml`

Only contacts listed here can be called or messaged:

```yaml
contacts:
  - name: Jan Kowalski
    teams_display_name: Jan Kowalski
    allowed_actions: [call, message]
```

### `config/agent.yaml`

Agent settings including network namespace and logging config.

### `.env`

```
DISPLAY=:0
OPENAI_API_KEY=sk-...
AGENT_ID=agent_laptop_01
```

## License

MIT