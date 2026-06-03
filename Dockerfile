# syntax=docker/dockerfile:1
FROM python:3.11-slim-bookworm

LABEL maintainer="Teams AI Agent"
LABEL description="Autonomous Teams UI control agent on Linux"

# Prevent Python from writing pyc files
ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONUNBUFFERED=1

# Install system dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    iproute2 \
    iptables \
    tshark \
    wireshark-common \
    ffmpeg \
    wmctrl \
    sox \
    x11-utils \
    xvfb \
    libx11-dev \
    libxext-dev \
    libxfixes-dev \
    libxi-dev \
    libgl1-mesa-dev \
    pulseaudio \
    dbus-x11 \
    gcc \
    g++ \
    portaudio19-dev \
    python3-dev \
    linux-libc-dev \
    && rm -rf /var/lib/apt/lists/*

# Install Python dependencies
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt

# Create non-root user for development
RUN useradd -m -s /bin/bash agent && \
    gpasswd -a agent wireshark || true

# Setup directories
RUN mkdir -p /app/tools /app/config /app/setup /app/logs /app/captures && \
    chown -R agent:agent /app

WORKDIR /app

# Copy project files
COPY --chown=agent:agent . .

# Fix permissions
RUN chmod +x install.sh setup/*.sh tools/*.py 2>/dev/null || true

# Create X11 and video device directories
RUN mkdir -p /tmp/.X11-unix /tmp/.mutter-X11

# Environment defaults
ENV DISPLAY=:0
ENV XDG_RUNTIME_DIR=/tmp/runtime-agent
ENV TEAMS_NETNS=teams-ns
ENV TEAMS_IFACE=veth0-teams
ENV VIRTUAL_CAM_DEVICE=/dev/video10
ENV VIRTUAL_MIC_NAME=teams_virtual_mic

# For local development with X11 forwarding
EXPOSE 3000

# Default command - start Xvfb and keep container running
CMD ["bash", "-c", "Xvfb :0 -screen 0 1920x1080x24 & sleep 2 && tail -f /dev/null"]