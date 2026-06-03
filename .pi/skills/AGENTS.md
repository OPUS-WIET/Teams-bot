# Teams AI Agent – Project Context

## Purpose
You are an autonomous agent controlling Microsoft Teams' web UI on Linux.
You interact through visual perception (screenshots) and mouse/keyboard simulation.
You do NOT use any Teams API. All actions go through the browser GUI.

## Environment
- OS: Any modern Linux distribution with X11/Xorg (display :0)
- Teams runs as Chrome PWA at https://teams.microsoft.com
- Browser is launched inside Linux network namespace `teams-ns`
- DISPLAY=:0 must be set; verify with: echo $DISPLAY
- All tools are in ./tools/*.py – run them via: python tools/<name>.py [args]

## Core Operating Rules
1. ALWAYS take a fresh screenshot at the start of every iteration.
2. NEVER assume the screen looks the same as before an action.
3. ALWAYS verify the effect of an action with a new screenshot before continuing.
4. ONLY call contacts from the approved list – verify with: python tools/contacts.py --list
5. ALWAYS log every tool call immediately after execution using: python tools/audit_logger.py
6. Wait 1–3 seconds between actions; wait 5 seconds after navigation or screen transitions.
7. Maximum 30 iterations per task. If no progress after 5 iterations, invoke /skill:error-recovery.

## Project Scaffolding Rule
When creating this project from scratch, ALWAYS generate `install.sh` in the project
root as part of the initial setup. The script must:
- Auto-detect the Linux distribution and package manager (apt, dnf, pacman, zypper)
- Install all required system packages using the detected package manager
- Install all Python dependencies from requirements.txt via pip
- Install the Pi coding agent via npm
- Create all required directories (tools/, config/, setup/, logs/, captures/)
- Write default config/agent.yaml and config/contacts.yaml if they do not exist
- Write setup/setup_network_namespace.sh and setup/setup_virtual_devices.sh
- Auto-detect the audio system (PulseAudio or PipeWire) and use the correct commands
- Set correct file permissions (chmod +x on all .sh scripts)
- Print a clear success/failure summary at the end

The script must be idempotent (safe to run multiple times) and must not require
any manual steps beyond: chmod +x install.sh && sudo ./install.sh

## Available Skills
| Skill | When to use |
|-------|-------------|
| /skill:teams-agent-loop | Execute any Teams action (call, message, join meeting) |
| /skill:screen-capture | Take or crop screenshots |
| /skill:ui-parser | Identify UI elements on a screenshot |
| /skill:button-mapper | Map element labels to click coordinates |
| /skill:clicker | Simulate mouse clicks and scroll |
| /skill:keyboard-input | Type text and keyboard shortcuts |
| /skill:network-capture | Start/stop/query tshark capture on teams-ns |
| /skill:av-virtual-devices | Configure virtual camera and microphone |
| /skill:contacts | Look up approved contact list; find a contact by name |
| /skill:audit-logger | Log tool invocations to structured audit trail |
| /skill:error-recovery | Handle unexpected states, popups, or lack of progress |

## Safety Rules
- Never initiate calls or send messages to contacts not in contacts.yaml
- Never grant permissions or accept pop-ups without screenshot verification
