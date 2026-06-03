#!/usr/bin/env python3
"""Network capture tool for Teams traffic analysis."""

import argparse
import json
import os
import subprocess
import sys
import signal
from datetime import datetime
from pathlib import Path


NETNS = os.environ.get("TEAMS_NETNS", "teams-ns")
IFACE = os.environ.get("TEAMS_IFACE", "veth0-teams")
CAPTURES_DIR = Path("captures")
LOG_DIR = Path("logs")


def get_tshark_path():
    """Find tshark binary."""
    for path in ["/usr/bin/tshark", "/usr/local/bin/tshark"]:
        if os.path.exists(path):
            return path
    return "tshark"


def check_privileges():
    """Check if user has packet capture privileges."""
    try:
        # Try running tshark to check privileges
        result = subprocess.run(
            ["sudo", "-n", "tshark", "-D"],
            capture_output=True, timeout=5
        )
        if result.returncode == 0:
            return "sudo"
    except:
        pass
    
    # Check if in wireshark group
    result = subprocess.run(["groups"], capture_output=True, text=True)
    if "wireshark" in result.stdout:
        return "group"
    
    # Check if we can capture directly
    try:
        result = subprocess.run(
            [get_tshark_path(), "-D"],
            capture_output=True, timeout=5
        )
        if result.returncode == 0:
            return "direct"
    except:
        pass
    
    return "sudo"  # Default to sudo


def start_capture(session_id, interface=IFACE, netns=NETNS):
    """Start tshark capture on the Teams network namespace interface."""
    CAPTURES_DIR.mkdir(parents=True, exist_ok=True)
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    
    pcap_file = CAPTURES_DIR / f"{session_id}.pcap"
    jsonl_file = CAPTURES_DIR / f"{session_id}.jsonl"
    pid_file = CAPTURES_DIR / f"{session_id}.pid"
    
    # Check if capture already running
    if pid_file.exists():
        old_pid = pid_file.read_text().strip()
        if check_process(old_pid):
            return {"status": "error", "error": "Capture already running", "pid": old_pid}
    
    tshark_path = get_tshark_path()
    priv_method = check_privileges()
    
    # Build tshark command
    capture_filter = "not arp and not icmp"
    
    cmd = []
    if priv_method == "sudo":
        cmd.extend(["sudo", "-n"])
    
    cmd.extend([
        tshark_path,
        "-i", interface,
        "-f", capture_filter,
        "-w", str(pcap_file),
        "-f", "jsonl",  # Not valid tshark flag, use -T JSON instead
    ])
    
    # For JSONL output, we need to use tshark with JSON output
    # Actually, let's use mergecap approach or just write pcap
    # Simplified: just write pcap and provide a way to decode it
    
    cmd = []
    if priv_method == "sudo":
        cmd.extend(["sudo", "-n"])
    
    cmd.extend([
        tshark_path,
        "-i", interface,
        "-f", "not arp and not icmp",
        "-w", str(pcap_file),
        "-F", "pcap"
    ])
    
    # Start tshark in network namespace
    netns_cmd = ["ip", "netns", "exec", netns] + cmd
    
    try:
        proc = subprocess.Popen(
            netns_cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE
        )
        
        # Give it a moment to start
        time.sleep(1)
        
        if proc.poll() is not None:
            _, stderr = proc.communicate()
            return {"status": "error", "error": f"tshark failed: {stderr.decode()}"}
        
        pid = str(proc.pid)
        pid_file.write_text(pid)
        
        return {
            "status": "ok",
            "action": "start",
            "session": session_id,
            "interface": interface,
            "pcap_file": str(pcap_file),
            "pid": pid
        }
    except Exception as e:
        return {"status": "error", "error": str(e)}


def stop_capture(session_id):
    """Stop a running capture."""
    pid_file = CAPTURES_DIR / f"{session_id}.pid"
    
    if not pid_file.exists():
        return {"status": "error", "error": "No capture session found"}
    
    pid = pid_file.read_text().strip()
    
    try:
        os.kill(int(pid), signal.SIGTERM)
        time.sleep(0.5)
        pid_file.unlink()
        
        return {"status": "ok", "action": "stop", "session": session_id}
    except ProcessLookupError:
        pid_file.unlink()
        return {"status": "ok", "action": "stop", "note": "Process already dead"}
    except Exception as e:
        return {"status": "error", "error": str(e)}


def check_process(pid):
    """Check if a process is running."""
    try:
        os.kill(int(pid), 0)
        return True
    except ProcessLookupError:
        return False
    except:
        return False


def status_capture(session_id=None):
    """Check capture status."""
    pid_files = list(CAPTURES_DIR.glob("*.pid"))
    
    if session_id:
        pid_file = CAPTURES_DIR / f"{session_id}.pid"
        if not pid_file.exists():
            return {"status": "stopped", "session": session_id}
        
        pid = pid_file.read_text().strip()
        running = check_process(pid)
        
        return {
            "status": "running" if running else "stopped",
            "session": session_id,
            "pid": pid if running else None,
            "pcap_file": str(CAPTURES_DIR / f"{session_id}.pcap"),
            "jsonl_file": str(CAPTURES_DIR / f"{session_id}.jsonl")
        }
    else:
        captures = []
        for pf in pid_files:
            session = pf.stem
            pid = pf.read_text().strip()
            running = check_process(pid)
            captures.append({
                "session": session,
                "status": "running" if running else "stopped",
                "pid": pid if running else None
            })
        
        return {"captures": captures}


def tail_capture(session_id, lines=20):
    """Get recent captured packets from JSONL."""
    jsonl_file = CAPTURES_DIR / f"{session_id}.jsonl"
    
    if not jsonl_file.exists():
        return {"status": "error", "error": "No JSONL file found"}
    
    try:
        with open(jsonl_file) as f:
            all_lines = f.readlines()
        
        recent = all_lines[-lines:]
        packets = [json.loads(line) for line in recent]
        
        return {"status": "ok", "packets": packets}
    except Exception as e:
        return {"status": "error", "error": str(e)}


def main():
    parser = argparse.ArgumentParser(description="Network capture for Teams traffic")
    parser.add_argument("--start", action="store_true", help="Start capture")
    parser.add_argument("--stop", action="store_true", help="Stop capture")
    parser.add_argument("--status", action="store_true", help="Check capture status")
    parser.add_argument("--tail", type=int, help="Show last N packets")
    parser.add_argument("--session", help="Session ID")
    parser.add_argument("--interface", default=IFACE, help="Network interface")
    parser.add_argument("--netns", default=NETNS, help="Network namespace")
    
    args = parser.parse_args()
    
    import time  # Import here for delay functions
    
    if args.start:
        if not args.session:
            args.session = datetime.now().strftime("%Y%m%d_%H%M%S")
        result = start_capture(args.session, args.interface, args.netns)
    elif args.stop:
        if not args.session:
            print("ERROR: --session required for stop", file=sys.stderr)
            sys.exit(1)
        result = stop_capture(args.session)
    elif args.status:
        result = status_capture(args.session)
    elif args.tail is not None:
        if not args.session:
            print("ERROR: --session required for tail", file=sys.stderr)
            sys.exit(1)
        result = tail_capture(args.session, args.tail)
    else:
        result = {"status": "error", "error": "No action specified"}
    
    print(json.dumps(result, indent=2))
    sys.exit(0 if result.get("status") == "ok" else 1)


if __name__ == "__main__":
    main()