#!/bin/bash
# Auto-generated installer for Teams AI Agent
# Detects package manager and audio system automatically

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

echo "================================================"
echo "  Teams AI Agent Installer"
echo "================================================"
echo ""

# Detect package manager
detect_pkg_manager() {
    if command -v apt-get &> /dev/null; then
        echo "apt"
    elif command -v dnf &> /dev/null; then
        echo "dnf"
    elif command -v pacman &> /dev/null; then
        echo "pacman"
    elif command -v zypper &> /dev/null; then
        echo "zypper"
    else
        echo ""
    fi
}

# Detect distribution
detect_distro() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        echo "$ID"
    else
        echo "unknown"
    fi
}

PKG_MANAGER=$(detect_pkg_manager)
DISTRO=$(detect_distro)

echo "Detected: $DISTRO ($PKG_MANAGER)"
echo ""

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    echo -e "${YELLOW}Warning: Not running as root. Some operations may fail.${NC}"
    echo "To install system packages, run: sudo $0"
    echo ""
fi

# System packages mapping
declare -A PACKAGES

# Debian/Ubuntu
PACKAGES["apt"]="iproute2 iptables tshark v4l2loopback-dkms ffmpeg wmctrl sox"

# Fedora/RHEL
PACKAGES["dnf"]="iproute iptables wireshark-cli v4l2loopback ffmpeg wmctrl sox"

# Arch
PACKAGES["arch"]="iproute2 iptables wireshark-cli v4l2loopback-dkms ffmpeg wmctrl sox"

# openSUSE
PACKAGES["zypper"]="iproute2 iptables wireshark v4l2loopback-kmp ffmpeg wmctrl sox"

install_system_packages() {
    if [ -z "$PKG_MANAGER" ]; then
        echo -e "${RED}Error: Could not detect package manager${NC}"
        exit 1
    fi
    
    pkgs="${PACKAGES[$PKG_MANAGER]}"
    
    if [ -z "$pkgs" ]; then
        echo "No packages defined for $PKG_MANAGER"
        return
    fi
    
    echo "Installing system packages: $pkgs"
    
    case "$PKG_MANAGER" in
        apt)
            sudo apt-get update
            sudo apt-get install -y $pkgs
            ;;
        dnf)
            sudo dnf install -y $pkgs
            ;;
        pacman)
            sudo pacman -Sy --noconfirm $pkgs
            ;;
        zypper)
            sudo zypper install -y $pkgs
            ;;
    esac
}

install_python_packages() {
    echo ""
    echo "Installing Python packages..."
    
    if [ ! -f requirements.txt ]; then
        echo -e "${YELLOW}Warning: requirements.txt not found${NC}"
    else
        pip install -r requirements.txt
    fi
}

install_node() {
    echo ""
    echo "Checking Node.js..."
    
    if command -v node &> /dev/null && command -v npm &> /dev/null; then
        echo "Node.js $(node --version) and npm $(npm --version) already installed"
    else
        echo "Installing Node.js..."
        case "$PKG_MANAGER" in
            apt)
                curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
                sudo apt-get install -y nodejs
                ;;
            dnf)
                curl -fsSL https://rpm.nodesource.com/setup_20.x | sudo bash -
                sudo dnf install -y nodejs
                ;;
            pacman)
                sudo pacman -Sy --noconfirm nodejs npm
                ;;
            zypper)
                sudo zypper install -y nodejs20 npm
                ;;
        esac
    fi
}

install_pi_agent() {
    echo ""
    echo "Installing Pi coding agent..."
    
    if command -v pi &> /dev/null; then
        echo "Pi already installed: $(pi --version 2>/dev/null || echo 'unknown version')"
    else
        npm install -g --ignore-scripts @earendil-works/pi-coding-agent
    fi
}

setup_permissions() {
    echo ""
    echo "Setting up permissions..."
    
    # tshark permissions
    if [ "$EUID" -eq 0 ]; then
        if command -v tshark &> /dev/null; then
            # Try wireshark group method first
            if groups | grep -q wireshark; then
                echo "User is in wireshark group"
            else
                # Try setcap method
                DUMPCAP=$(which dumpcap 2>/dev/null || which tshark)
                if [ -n "$DUMPCAP" ]; then
                    setcap cap_net_raw,cap_net_admin+eip "$DUMPCAP" 2>/dev/null || \
                    echo "Note: Could not set capabilities. Run tshark with sudo or add user to wireshark group."
                fi
            fi
        fi
        
        # Make setup scripts executable
        chmod +x setup/*.sh 2>/dev/null || true
    else
        echo "Note: Run with sudo to set tshark capabilities"
        echo "  sudo usermod -aG wireshark $USER"
        echo "  or"
        echo "  sudo setcap cap_net_raw,cap_net_admin+eip \$(which tshark)"
    fi
}

create_directories() {
    echo ""
    echo "Creating directories..."
    
    mkdir -p tools config setup logs captures
    echo "  Created: tools/, config/, setup/, logs/, captures/"
}

create_config_files() {
    echo ""
    echo "Checking config files..."
    
    if [ ! -f config/agent.yaml ]; then
        cat > config/agent.yaml << 'EOF'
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
EOF
        echo "  Created: config/agent.yaml"
    else
        echo "  config/agent.yaml already exists"
    fi
    
    if [ ! -f config/contacts.yaml ]; then
        cat > config/contacts.yaml << 'EOF'
contacts:
  - name: Jan Kowalski
    teams_display_name: Jan Kowalski
    notes: test contact
    allowed_actions:
      - call
      - message
EOF
        echo "  Created: config/contacts.yaml"
    else
        echo "  config/contacts.yaml already exists"
    fi
}

create_env_file() {
    echo ""
    echo "Checking .env file..."
    
    if [ ! -f .env ]; then
        cat > .env << 'EOF'
DISPLAY=:0
OPENAI_API_KEY=sk-your-key-here
AGENT_ID=agent_laptop_01
VIRTUAL_CAM_DEVICE=/dev/video10
VIRTUAL_MIC_NAME=teams_virtual_mic
TEAMS_NETNS=teams-ns
TEAMS_IFACE=veth0-teams
EOF
        echo "  Created: .env (edit to add your OPENAI_API_KEY)"
    else
        echo "  .env already exists"
    fi
}

# Run installation steps
echo "Step 1: Creating directories and config files"
create_directories
create_config_files
create_env_file

echo ""
echo "Step 2: Installing system packages (requires sudo)"
if [ "$EUID" -eq 0 ]; then
    install_system_packages
else
    echo -e "${YELLOW}Skipping (run with sudo to install)${NC}"
fi

echo ""
echo "Step 3: Installing Python packages"
install_python_packages

echo ""
echo "Step 4: Installing Node.js"
install_node

echo ""
echo "Step 5: Installing Pi coding agent"
install_pi_agent

echo ""
echo "Step 6: Setting up permissions"
setup_permissions

echo ""
echo "================================================"
echo -e "${GREEN}Installation complete!${NC}"
echo "================================================"
echo ""
echo "Next steps:"
echo "  1. Edit .env and add your OPENAI_API_KEY"
echo "  2. Run: sudo bash setup/setup_network_namespace.sh"
echo "  3. Run: sudo bash setup/setup_virtual_devices.sh"
echo "  4. Launch Teams: ip netns exec teams-ns google-chrome --app=https://teams.microsoft.com"
echo "  5. Start network capture: python tools/network_capture.py --start --session test"
echo "  6. Start Pi: pi"
echo ""
echo "See README.md for full documentation."