---
name: network-capture
description: Starts, stops, and queries the tshark packet capture running on
  the Teams network namespace interface (veth0-teams). Captures all Teams
  network traffic to pcap and JSONL files. Start capture immediately after
  launching the Teams browser. Works on any Linux distribution.
---

# Network Capture

## Start capture (run immediately after browser launch)

    python tools/network_capture.py --start --session <session_id>

Starts tshark listening on `veth0-teams` (inside network namespace teams-ns).
Writes to:
- captures/<session_id>.pcap   – full packet capture
- captures/<session_id>.jsonl  – decoded records (JSON lines)

The tshark process runs in the background. Its PID is saved to
captures/<session_id>.pid.

## Stop capture

    python tools/network_capture.py --stop --session <session_id>

## Check capture status

    python tools/network_capture.py --status

Prints: running/stopped, PID, output file, packet count so far.

## Query recent traffic

    python tools/network_capture.py --tail 20 --session <session_id>

Prints last 20 decoded packets from the JSONL file.

## Tshark permissions

tshark requires packet capture privileges. The setup script handles this
using the method appropriate for the detected distribution:

- Adds the current user to the `wireshark` group (Debian/Ubuntu/Arch):
    sudo usermod -aG wireshark $USER
    sudo chmod +x /usr/bin/dumpcap

- Sets cap_net_raw capability directly if no wireshark group exists (Fedora/RHEL):
    sudo setcap cap_net_raw,cap_net_admin+eip $(which tshark)

The network_capture.py tool detects available privileges at runtime and
falls back to running tshark via sudo if neither method is configured.

## Network Namespace Setup

Before first use, verify the namespace exists:

    ip netns list | grep teams-ns

If missing, run:

    bash setup/setup_network_namespace.sh

The setup script uses standard iproute2 tools (ip, iptables) available on
all Linux distributions. NAT rules use iptables which is present on all
major distros (nftables-based distros like RHEL 9+ provide iptables-nft
compatibility shim).

## Launching Teams browser in the namespace

    ip netns exec teams-ns google-chrome \
      --app=https://teams.microsoft.com \
      --ozone-platform=x11 \
      --no-sandbox

Use --app= flag for a clean PWA-like window without browser chrome.
Substitute google-chrome with chromium, chromium-browser, or microsoft-edge
depending on what is installed.

## Capture filter

Default filter: not arp and not icmp
All TCP/UDP/QUIC traffic (Teams uses QUIC for calls, HTTPS for chat) is
captured.

## Audit Log

    python tools/audit_logger.py --tool network-capture --params '{"action": "start", "session": "<id>", "interface": "veth0-teams"}'
