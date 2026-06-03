#!/bin/bash
# Docker setup script for Teams AI Agent

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

echo "================================================"
echo "  Docker Setup for Teams AI Agent"
echo "================================================"
echo ""

# Check if Docker is installed
if ! command -v docker &> /dev/null; then
    echo "Error: Docker is not installed"
    echo "Install from: https://docs.docker.com/engine/install/"
    exit 1
fi

# Check if docker compose is available
if ! docker compose version &> /dev/null && ! docker-compose --version &> /dev/null; then
    echo "Error: Docker Compose is not installed"
    echo "Install from: https://docs.docker.com/compose/install/"
    exit 1
fi

# Get compose command
COMPOSE_CMD="docker compose"
if ! docker compose version &> /dev/null; then
    COMPOSE_CMD="docker-compose"
fi

# Build the Docker image
echo "Building Docker image..."
$COMPOSE_CMD build

# Grant permissions for X11
echo ""
echo "Setting up X11 permissions..."
xhost +local:docker 2>/dev/null || echo "Note: xhost may require host configuration"

# Create .dockerignore if not exists
if [ ! -f .dockerignore ]; then
    cat > .dockerignore << 'EOF'
.git
*.pyc
__pycache__
*.egg-info
.env
logs/
captures/
*.log
.DS_Store
EOF
    echo "Created .dockerignore"
fi

echo ""
echo "================================================"
echo -e "\033[0;32mDocker setup complete!\033[0m"
echo "================================================"
echo ""
echo "To start the container:"
echo "  $COMPOSE_CMD up -d"
echo ""
echo "To run the Pi agent:"
echo "  $COMPOSE_CMD exec agent pi"
echo ""
echo "To view logs:"
echo "  $COMPOSE_CMD logs -f"
echo ""
echo "To access shell:"
echo "  $COMPOSE_CMD exec -it agent bash"
echo ""
echo "For VNC debugging (UI viewer):"
echo "  $COMPOSE_CMD --profile debug up -d"
echo "  Then open: http://localhost:6080"
echo ""