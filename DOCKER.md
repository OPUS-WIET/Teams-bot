# Docker Deployment Guide for Teams AI Agent

## Overview

The Teams AI Agent can run inside Docker containers for consistent, reproducible environments. However, running GUI automation in Docker requires careful configuration for X11, audio, and device access.

## Prerequisites

- Docker 20.10+
- Docker Compose v2+
- X11 server on host (for screenshots)
- Optional: PulseAudio/PipeWire (for audio)

## Quick Start

```bash
# 1. Setup Docker
bash setup_docker.sh

# 2. Start the container
docker compose up -d

# 3. Grant X11 permissions (on host)
xhost +local:docker

# 4. Run the Pi agent
docker compose exec agent pi
```

## Configuration

### Environment Variables

Create a `.env` file with your settings:

```env
OPENAI_API_KEY=sk-your-key-here
DISPLAY=:0
UID=1000
```

### Required Permissions

The container needs:

1. **Network admin** - For Linux network namespaces
2. **X11 access** - For screenshots and mouse control
3. **Video devices** - For v4l2loopback virtual camera
4. **Audio** - For virtual microphone (PulseAudio/PipeWire)

### Privileged vs Capabilities

Two options for granting permissions:

**Option A: Privileged mode (simpler)**
```yaml
privileged: true
```

**Option B: Specific capabilities (more secure)**
```yaml
cap_add:
  - NET_ADMIN    # For network namespaces
  - SYS_ADMIN    # For mounting devices
ipc: host        # For shared memory
pid: host        # For process management
```

## Volume Mounts

| Host Path | Container Path | Purpose |
|-----------|---------------|---------|
| `/tmp/.X11-unix` | `/tmp/.X11-unix` | X11 socket |
| `/run/user/UID/pulse` | `/run/pulse` | PulseAudio |
| `/dev/video10` | `/dev/video10` | Virtual camera |
| `./tools` | `/app/tools` | Python tools |
| `./logs` | `/app/logs` | Audit logs |
| `./captures` | `/app/captures` | Network captures |

## Network Namespace in Docker

The agent uses Linux network namespaces for Teams traffic isolation. In Docker, this requires:

```yaml
network_mode: host
```

This means the container shares the host's network stack, enabling network namespace creation.

## X11 Forwarding Setup

### On the Host

```bash
# Allow local Docker container to connect to X11
xhost +local:docker

# Or for more restrictive access:
xhost +local:agent
```

### Verify X11 works

```bash
docker compose exec agent xdpyinfo | head
```

Should show display dimensions.

## Audio Setup

### PulseAudio (most common)

On host, ensure PulseAudio is running:
```bash
pulseaudio --check || pulseaudio --start
```

The compose file mounts: `/run/user/{UID}/pulse:/run/pulse:ro`

### PipeWire

Replace PulseAudio mount with:
```yaml
- /run/user/{UID:-1000}/pipewire-0:/run/pipewire-0:ro
```

## Virtual Camera (v4l2loopback)

The host must have v4l2loopback loaded:

```bash
# On host
sudo modprobe v4l2loopback exclusive_caps=1 video_nr=10
```

Then mount `/dev/video10` into the container.

## Running without Docker Build

For faster iteration, mount source files:

```yaml
volumes:
  - ./tools:/app/tools:rw  # Mount instead of COPY
  - ./config:/app/config:ro
```

Then run without rebuilding:
```bash
docker compose up -d
docker compose exec agent pi
```

## Development Workflow

```bash
# 1. Edit tools/*.py on host
# 2. Changes immediately available in container (mounted volumes)
# 3. Test with:
docker compose exec agent python tools/capture.py

# 4. Run full agent:
docker compose exec agent pi
```

## Debugging

### VNC Viewer

Enable the debug profile to access a VNC view of the screen:

```bash
docker compose --profile debug up -d vnc
# Open http://localhost:6080
```

### Check X11

```bash
docker compose exec agent xdpyinfo | grep dimensions
```

### Check permissions

```bash
docker compose exec agent id
docker compose exec agent ls -la /tmp/.X11-unix
```

### View logs

```bash
docker compose logs -f agent
docker compose exec agent cat logs/audit.jsonl | tail -20
```

## Container Cleanup

```bash
# Stop and remove
docker compose down

# Remove volumes (careful!)
docker compose down -v

# Rebuild from scratch
docker compose build --no-cache
```

## Headless Option (No X11)

For pure headless operation without screenshots:

```yaml
agent:
  # ...
  environment:
    - DISPLAY=  # Empty DISPLAY
  # Use API-based UI parsing only (GPT-4o Vision)
```

This disables local screen capture and relies on cloud vision processing.

## Troubleshooting

### "Cannot open display"

```bash
# On host
echo $DISPLAY
# Usually :0 or :1

# Grant permissions
xhost +local:docker

# Restart container
docker compose restart agent
```

### "Permission denied" for devices

```bash
# Check device permissions on host
ls -la /dev/video10

# May need to run:
sudo chmod 666 /dev/video10
```

### Network namespace errors

```bash
# Check if host supports namespaces
grep -i namespace /boot/config-$(uname -r)
```

If not supported (common in some VMs), you may need to run without namespace isolation.

## Security Considerations

- The container runs with significant host access
- Only use in trusted environments
- Consider using seccomp and AppArmor profiles
- Review volume mounts before deployment

## Alternative: Playwright-based Docker

For pure Playwright testing without X11:

```dockerfile
FROM mcr.microsoft.com/playwright:v1.40.0-jammy
# Install remaining dependencies and run
```

See the `skills/playwright/` directory for Playwright skill documentation.