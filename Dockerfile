# syntax=docker/dockerfile:1
# Teams AI Agent — self-contained image.
# Runs Chromium in an isolated netns, exposes it via CDP, and serves
# `tool` commands for the Pi agent (running on the host) to drive it.

# ---------------------------------------------------------------------------
# Stage 1: Playwright base image already has Chromium, Node.js, and all
# native deps needed for headless WebRTC. We add only the system packages
# the project needs on top of it.
# ---------------------------------------------------------------------------
FROM mcr.microsoft.com/playwright:v1.49.0-jammy AS base

LABEL maintainer="Teams AI Agent" \
      description="Self-contained Teams browser agent (CDP-driven, no host deps)"

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONDONTWRITECODESTRINGS=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

# tshark + networking + ffmpeg (ffmpeg is already in the Playwright image
# but we install explicitly for clarity). xvfb + x11vnc + X11 client
# libraries are needed so the browser can render to a virtual display
# (see docs/vnc-physical-operations.md, Phase 1+). novnc + websockify
# are needed for the in-container web VNC viewer (Phase 3).
RUN apt-get update && apt-get install -y --no-install-recommends \
        tshark \
        iproute2 \
        iptables \
        ffmpeg \
        ca-certificates \
        curl \
        sudo \
        pulseaudio \
        pulseaudio-utils \
        gcc \
        python3-dev \
        xvfb \
        x11vnc \
        novnc \
        python3-websockify \
        libxkbcommon-x11-0 \
        libxcomposite1 \
        libxdamage1 \
        libxrandr2 \
        libxfixes3 \
        libxext6 \
        libxrender1 \
        libxshmfence1 \
        libgbm1 \
        libpango-1.0-0 \
        libcairo2 \
        v4l2loopback-dkms \
        v4l2loopback-utils \
        linux-headers-generic \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /root/.cache/ms-playwright

# Build v4l2loopback module for the current kernel during image build
# This ensures the module is available at runtime regardless of kernel version
RUN dkms add -m v4l2loopback -v 0.12.7 2>/dev/null || true && \
    dkms build -m v4l2loopback -v 0.12.7 -k $(uname -r) 2>/dev/null || true && \
    dkms install -m v4l2loopback -v 0.12.7 -k $(uname -r) 2>/dev/null || true

# ---------------------------------------------------------------------------
# Stage 2: project files + Python deps.
# ---------------------------------------------------------------------------
WORKDIR /app

# The Playwright base image ships Python 3.11 but no `pip`. Bootstrap
# pip from the official get-pip.py so we can install our requirements.
RUN curl -fsSL https://bootstrap.pypa.io/get-pip.py -o /tmp/get-pip.py \
    && python3 /tmp/get-pip.py --no-cache-dir \
    && rm /tmp/get-pip.py

# Python deps first for better layer caching.
COPY requirements.txt /app/requirements.txt
# webrtcvad 2.0.x still imports the deprecated pkg_resources API, which
# was removed in setuptools 81+. Pin <81.
RUN python3 -m pip install --no-cache-dir --upgrade 'setuptools<81' && \
    python3 -m pip install --no-cache-dir -r /app/requirements.txt

# Project files.
COPY env.bash            /app/env.bash
COPY entrypoint.sh       /app/entrypoint.sh
COPY tools/              /app/tools/
COPY setup/              /app/setup/
COPY config/             /app/config/
COPY .env.example        /app/.env.example

# PulseAudio runtime config — baked into the image so the entrypoint
# doesn't need to write to /etc at startup (read-only-rootfs friendly).
# See docker/pulse/ for the source files; the daemon.conf.d file lets
# PulseAudio start as root with shared-memory disabled; the default.pa
# fragment loads the `virtual_mic` null-sink.
COPY docker/pulse/daemon.conf.d/teams.conf          /etc/pulse/daemon.conf.d/teams.conf
COPY docker/pulse/default.pa.d/teams-virtual-mic.pa /etc/pulse/default.pa.d/teams-virtual-mic.pa

RUN chmod +x /app/entrypoint.sh /app/setup/*.sh /app/env.bash \
    && chmod +x /app/tools/*.py \
    && mkdir -p /captures /logs /data

# Wireshark's dumpcap needs raw socket access; in the container we're
# root so this is fine. We could also `setcap` on tshark and run as
# non-root, but tshark is invoked by the entrypoint running as root.
# (No special setcap needed.)

# ---------------------------------------------------------------------------
# Default to a non-root user where possible, but the entrypoint needs
# NET_ADMIN so we keep root. Add a `teams` user for ad-hoc commands.
# ---------------------------------------------------------------------------
RUN useradd -m -s /bin/bash teams \
    && echo "teams ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/teams \
    && chown -R teams:teams /captures /logs /data /app

# Volume surfaces.
VOLUME ["/captures", "/logs", "/data"]

# Environment defaults — override via `docker compose` or `.env`.
ENV TEAMS_NETNS=teams-ns \
    TEAMS_IFACE=veth0-host \
    TEAMS_IFACE_INSIDE=veth0-teams \
    TEAMS_IFACE_OUTSIDE=veth0-host \
    NS_IP=10.200.200.2 \
    HOST_IP=10.200.200.1 \
    CDP_PORT=9222 \
    BROWSER_VIEWPORT_WIDTH=1920 \
    BROWSER_VIEWPORT_HEIGHT=1080 \
    TEAMS_CAPTURES_DIR=/captures \
    TEAMS_LOGS_DIR=/logs \
    TEAMS_DATA_DIR=/data \
    # VNC / X display (Phase 1). USE_X_DISPLAY=1 starts Xvfb and x11vnc
    # alongside Chromium. In Phase 1 Chromium stays --headless=new, so
    # the display is empty but the supervisor learns to manage the new
    # daemons. Phase 2 wires Chromium to USE_X_DISPLAY.
    USE_X_DISPLAY=1 \
    USE_FAKE_MEDIA=1 \
    VNC_DISPLAY=:99 \
    VNC_PORT=5900 \
    VNC_WEB_PORT=6080 \
    VNC_GEOMETRY=1920x1080x24 \
    VNC_PASSWORD=

# tini-style signal handling for the supervisor in entrypoint.sh.
# (playwright base image already has tini; if not, the kernel will
# reap zombies for us since we're root.)
ENTRYPOINT ["/app/entrypoint.sh"]
CMD []
