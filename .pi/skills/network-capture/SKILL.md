---
name: network-capture
description: "Starts, stops, and queries tshark packet capture on the Teams network namespace interface (veth0-teams). Captures all Teams traffic to pcap files. Standard workflow: setup namespace → start capture → launch browser."
---

# Network Capture

## Setup (one-time)

Create the network namespace on the host:

    sudo ./setup/setup_isolated_namespaces.sh create

This creates:
- Namespace: `teams-ns`
- Host interface: `veth0-host` (capture here)
- Namespace interface: `veth0-teams` (browser runs here)

## Start capture

Start tshark on the host interface:

    sudo ./setup/setup_isolated_namespaces.sh capture

Or manually:

    sudo tshark -i veth0-host -w captures/teams.pcap

## Start container and browser

    ./setup/setup_isolated_namespaces.sh start
    docker exec -it teams-agent bash
    source env.bash
    netns tool browser --url https://teams.microsoft.com

## Tool commands (inside container)

Start capture (requires sudo):

    tool net --start --session <session_id>

Stop capture:

    tool net --stop --session <session_id>

Check status:

    tool net --status

Query recent packets:

    tool net --tail 20 --session <session_id>

## Architecture

```
┌─────────────────────────────────────────────────────┐
│ HOST                                                │
│   veth0-host (10.0.1.1)  ◄── tshark capture here   │
│         │                                          │
│         │ (veth pair)                              │
│         ▼                                          │
│   teams-ns namespace                               │
│         │                                          │
│         ├── veth0-teams (10.0.1.2)                 │
│         │                                          │
│         └── Browser (Teams)                         │
│                                                     │
└─────────────────────────────────────────────────────┘
```

## Capture filter

Default filter: `not arp and not icmp`
Captures: TCP/UDP/QUIC traffic (Teams uses QUIC for calls, HTTPS for chat).

## Tshark permissions

tshark requires packet capture privileges. Methods:

- Add user to wireshark group:
    sudo usermod -aG wireshark $USER

- Or set capabilities:
    sudo setcap cap_net_raw,cap_net_admin+eip $(which tshark)

## View captured traffic

    wireshark captures/teams.pcap
    tshark -r captures/teams.pcap | less

## Audit Log

    tool audit --tool net --params '{"action": "start", "session": "<id>"}'
