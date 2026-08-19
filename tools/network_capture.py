#!/usr/bin/env python3
"""Network capture on the host-side veth (no sudo, no host netns).

The entrypoint inside the container already created `veth0-host` and
attached the other end to `teams-ns` where the browser runs. We just run
tshark against `veth0-host` and dump to a pcap file.

In dev mode (no Docker), TEAMS_IFACE is whatever the user sets — typically
the main interface like `wlan0` — and tshark needs capture privileges.
The tool tries to detect this and surface a clear error.
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

CAPTURES_DIR: Path = Path(os.environ.get("TEAMS_CAPTURES_DIR",
                                         str(Path(__file__).resolve().parent.parent / "captures")))
# Inside the container, the captures dir is always /captures (the volume
# mount point declared in docker-compose.yml).
CONTAINER_CAPTURES_DIR: Path = Path("/captures")
LOGS_DIR: Path = Path(os.environ.get("TEAMS_LOGS_DIR",
                                     str(Path(__file__).resolve().parent.parent / "logs")))
IFACE: str = os.environ.get("TEAMS_IFACE", "veth0-host")
CAPTURE_FILTER: str = os.environ.get("TEAMS_CAPTURE_FILTER", "not arp and not icmp")

# When running on the host (no veth0-host visible), transparently run
# tshark inside the container via `docker exec`. Set DOCKER_EXEC=0 to
# disable and assume you're inside the container.
DOCKER_CONTAINER: str = os.environ.get("TEAMS_DOCKER_CONTAINER", "teams-agent")
DOCKER_EXEC: bool = os.environ.get("DOCKER_EXEC", "1") not in ("0", "false", "no")

# ---------------------------------------------------------------------------
# K8s / docker-compose mode.
#
# TEAMS_DOCKER_MODE=k8s means the tool layer is running against a Helm-
# deployed StatefulSet on a Kubernetes cluster. In that case:
#   * on the host:    drive the agent container via `kubectl exec`
#   * inside a pod:   the agent container is on localhost (intra-pod)
#
# TEAMS_DOCKER_MODE=compose (default) means the legacy docker-compose
# deployment, with the agent reachable via `docker exec` or directly
# if the veth0-host interface is visible on the host.
# ---------------------------------------------------------------------------
DOCKER_MODE:    str = os.environ.get("TEAMS_DOCKER_MODE", "compose")
K8S_NAMESPACE:  str = os.environ.get("TEAMS_K8S_NAMESPACE", "teams-agent")
K8S_POD:        str = os.environ.get("TEAMS_K8S_POD", "teams-agent-0")


def _in_k8s_pod() -> bool:
    """Return True when this process is running inside a Kubernetes pod."""
    return bool(os.environ.get("KUBERNETES_SERVICE_HOST"))


def _has_iface(iface: str) -> bool:
    import socket
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE,
                     iface.encode() + b"\x00")
        s.close()
        return True
    except OSError:
        return False


def _container_path(host_path: Path) -> Path:
    """Map a host captures-dir path to the corresponding path inside the
    container. Falls back to /captures/<basename>."""
    try:
        rel = host_path.resolve().relative_to(CAPTURES_DIR.resolve())
        return CONTAINER_CAPTURES_DIR / rel
    except (ValueError, OSError):
        return CONTAINER_CAPTURES_DIR / host_path.name


def _needs_docker() -> bool:
    """Return True if we're NOT inside the agent container and need to
    drive it remotely.
    
    Three cases:
      * Inside any container (compose or k8s): run commands directly.
      * On host, compose mode, veth visible: run directly.
      * On host, compose mode, veth hidden: docker-exec the container.
      * On host, k8s mode: kubectl-exec the pod's agent container.
    """
    if _in_k8s_pod():
        return False
    if _has_iface(IFACE):
        return False
    return DOCKER_EXEC


def _container_iface(host_iface: str) -> str:
    """If we're running on the host, the veth name doesn't exist in the
    container. Translate veth0-host -> eth0 (the container's main iface).
    Override with $TEAMS_CONTAINER_IFACE if your topology differs.
    """
    if not _needs_docker():
        return host_iface
    return os.environ.get("TEAMS_CONTAINER_IFACE", "eth0")


def _exec_prefix() -> list[str]:
    """Return the cmd prefix for foreground commands that should run
    inside the agent container. Used for read-only queries (status, ls, cat).
    """
    if DOCKER_MODE == "k8s":
        return ["kubectl", "exec", "-n", K8S_NAMESPACE, K8S_POD, "-c", "agent", "--"]
    return ["docker", "exec", "-i", DOCKER_CONTAINER]


def _exec_prefix_detached() -> list[str]:
    """Return the cmd prefix for background commands that should run
    inside the agent container. The launching subprocess can return;
    the agent-side process keeps running in the container/pod.
    """
    if DOCKER_MODE == "k8s":
        # No -d flag in kubectl exec. We launch in a Popen subprocess
        # and the bash process inside the pod stays alive because
        # bash waits for the backgrounded tshark. After a few seconds
        # we disconnect (kill the local kubectl) and the agent-side
        # process keeps running.
        return ["kubectl", "exec", "-n", K8S_NAMESPACE, K8S_POD, "-c", "agent", "--"]
    return ["docker", "exec", "-d", DOCKER_CONTAINER]


def _maybe_docker_exec(cmd: list[str]) -> list[str]:
    """If we should run via remote exec, wrap cmd; else return as-is.
    
    Kept for backwards compatibility with code paths that just want
    a synchronous exec. New code should use _exec_prefix() directly.
    """
    if not _needs_docker():
        return cmd
    return _exec_prefix() + cmd


def _tshark() -> str:
    for p in ("tshark", "/usr/bin/tshark", "/usr/local/bin/tshark"):
        if shutil.which(p) or os.path.exists(p):
            return p
    return "tshark"


def _session_id(name: str | None) -> str:
    return name or datetime.now().strftime("teams_%Y%m%d_%H%M%S")


def _pid_file(session: str) -> Path:
    return CAPTURES_DIR / f"{session}.pid"


def _pcap_file(session: str) -> Path:
    return CAPTURES_DIR / f"{session}.pcap"


def _is_running(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except (ProcessLookupError, PermissionError):
        return True  # exists from our POV
    except OSError:
        return False


def start(args: argparse.Namespace) -> dict:
    CAPTURES_DIR.mkdir(parents=True, exist_ok=True)
    session = _session_id(args.session)
    pid_path = _pid_file(session)
    pcap_path = _pcap_file(session)

    if pid_path.exists():
        try:
            old = int(pid_path.read_text().strip())
            if _is_running(old):
                return {"status": "error",
                        "error": f"capture '{session}' already running (pid {old})"}
        except ValueError:
            pass
        pid_path.unlink(missing_ok=True)

    iface = args.interface or IFACE
    cap_filter = args.filter or CAPTURE_FILTER
    tshark = _tshark()

    write_path = _container_path(pcap_path) if _needs_docker() else pcap_path
    cap_iface = _container_iface(iface)

    if _needs_docker():
        # We have to launch inside the container; do it as a single
        # bash invocation so the pid file is written there too. We
        # pre-create the pcap with 0666 and re-chmod after tshark
        # opens it, so the host user (who owns the bind mount point)
        # can actually read the result.
        bpf = f"-Y {args.bpf}" if args.bpf else ""
        bash_cmd = (
            f": > {shlex.quote(str(write_path))} && "
            f"chmod 666 {shlex.quote(str(write_path))} && "
            f"tshark -i {shlex.quote(cap_iface)} -f {shlex.quote(cap_filter)} "
            f"-w {shlex.quote(str(write_path))} -F pcap {bpf} "
            f">/dev/null 2>/tmp/tshark_stderr & "
            f"TSHARK_PID=$!; "
            f"( sleep 2; chmod 666 {shlex.quote(str(write_path))} ) & "
            f"echo $TSHARK_PID > {shlex.quote(str(_container_path(pid_path)))}; "
            f"wait"
        )
        try:
            proc = subprocess.Popen(
                _exec_prefix_detached() + ["bash", "-c", bash_cmd],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
        except FileNotFoundError as e:
            cmd_name = "kubectl" if DOCKER_MODE == "k8s" else "docker"
            return {"status": "error", "error": f"{cmd_name} not found ({e})"}
        except OSError as e:
            return {"status": "error", "error": f"failed to start tshark: {e}"}

        # Wait for the agent-side process to write the pid file. For
        # docker exec -d this is sub-second; for kubectl exec it can
        # take a couple of seconds because kubectl exec stays
        # connected until the bash process exits (and bash waits for
        # the backgrounded tshark).
        container_pid_path = _container_path(pid_path)
        for _ in range(30):
            time.sleep(0.5)
            rc = subprocess.run(
                _exec_prefix() + ["test", "-f", str(container_pid_path)],
                capture_output=True, timeout=10,
            )
            if rc.returncode == 0:
                break
        else:
            # Pid file never appeared — kill the launcher if it's
            # still around and bail.
            try:
                proc.kill()
            except OSError:
                pass
            return {"status": "error",
                    "error": "tshark did not start inside the container"}

        # Read the pid that was written.
        rc = subprocess.run(
            _exec_prefix() + ["cat", str(container_pid_path)],
            capture_output=True, text=True, timeout=10,
        )
        try:
            real_pid = int(rc.stdout.strip())
        except ValueError:
            return {"status": "error",
                    "error": "could not read tshark pid from container"}

        return {
            "status": "ok",
            "action": "start",
            "session": session,
            "interface": cap_iface,
            "filter": cap_filter,
            "pcap_file": str(pcap_path),
            "pid": real_pid,
        }

    # Local (inside-container) start.
    cmd = [
        tshark,
        "-i", cap_iface,
        "-f", cap_filter,
        "-w", str(write_path),
        "-F", "pcap",
    ]
    if args.bpf:
        cmd += ["-Y", args.bpf]

    try:
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
    except FileNotFoundError as e:
        return {"status": "error", "error": f"tshark not found ({e})"}
    except OSError as e:
        return {"status": "error", "error": f"failed to start tshark: {e}"}

    time.sleep(0.5)
    if proc.poll() is not None:
        _, stderr = proc.communicate(timeout=2)
        return {"status": "error",
                "error": f"tshark exited immediately: {stderr.decode(errors='ignore').strip()}"}

    pid_path.write_text(str(proc.pid))
    return {
        "status": "ok",
        "action": "start",
        "session": session,
        "interface": cap_iface,
        "filter": cap_filter,
        "pcap_file": str(pcap_path),
        "pid": proc.pid,
    }


def stop(args: argparse.Namespace) -> dict:
    session = args.session
    if not session:
        return {"status": "error", "error": "--session required"}
    pid_path = _pid_file(session)
    if not pid_path.exists():
        return {"status": "error", "error": f"no capture session '{session}'"}
    try:
        pid = int(pid_path.read_text().strip())
        os.kill(pid, signal.SIGTERM)
    except (ProcessLookupError, ValueError):
        pid_path.unlink(missing_ok=True)
        return {"status": "ok", "action": "stop",
                "note": "process already gone", "session": session}
    time.sleep(0.3)
    if _is_running(pid):
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    pid_path.unlink(missing_ok=True)
    return {"status": "ok", "action": "stop", "session": session,
            "pcap_file": str(_pcap_file(session))}


def stop_via_docker(session: str) -> dict:
    """When running on the host, ask the container to stop the capture."""
    if not _needs_docker():
        return stop(argparse.Namespace(session=session))
    # Find the pid file inside the container.
    rc = subprocess.run(
        _exec_prefix() + ["bash", "-c",
                           f"test -f /captures/{session}.pid && cat /captures/{session}.pid"],
        capture_output=True, text=True,
    )
    if rc.returncode != 0 or not rc.stdout.strip():
        return {"status": "error", "error": f"no capture session '{session}' in container"}
    try:
        pid = int(rc.stdout.strip())
    except ValueError:
        return {"status": "error", "error": "could not parse pid in container"}
    # Send SIGTERM via nsenter-less approach: docker/kubectl exec kill.
    subprocess.run(
        _exec_prefix() + ["kill", str(pid)],
        capture_output=True,
    )
    subprocess.run(
        _exec_prefix() + ["rm", "-f", f"/captures/{session}.pid"],
        capture_output=True,
    )
    return {"status": "ok", "action": "stop", "session": session,
            "pcap_file": str(_pcap_file(session))}


def status(args: argparse.Namespace) -> dict:
    pid_files = sorted(CAPTURES_DIR.glob("*.pid"))
    if not pid_files:
        return {"status": "ok", "captures": [], "interface": IFACE}
    out = []
    for pf in pid_files:
        session = pf.stem
        try:
            pid = int(pf.read_text().strip())
            running = _is_running(pid)
        except ValueError:
            running = False
            pid = None
        pcap = _pcap_file(session)
        out.append({
            "session": session,
            "running": running,
            "pid": pid if running else None,
            "pcap_file": str(pcap),
            "pcap_size": pcap.stat().st_size if pcap.exists() else 0,
        })
    return {"status": "ok", "interface": IFACE, "captures": out}


def status_via_docker() -> dict:
    """List active captures in the container when running on the host."""
    rc = subprocess.run(
        _exec_prefix() + ["bash", "-c",
                           "ls /captures/*.pid 2>/dev/null || true"],
        capture_output=True, text=True,
    )
    pid_files = [line.strip() for line in rc.stdout.splitlines() if line.strip()]
    if not pid_files:
        return {"status": "ok", "captures": [], "interface": IFACE,
                "note": f"queried via {('kubectl' if DOCKER_MODE == 'k8s' else 'docker')} exec"}
    out = []
    for p in pid_files:
        session = Path(p).stem
        rc2 = subprocess.run(
            _exec_prefix() + ["cat", p],
            capture_output=True, text=True,
        )
        try:
            pid = int(rc2.stdout.strip())
            running = True
        except ValueError:
            pid = None
            running = False
        rc3 = subprocess.run(
            _exec_prefix() + ["stat", "-c", "%s", f"/captures/{session}.pcap"],
            capture_output=True, text=True,
        )
        size = int(rc3.stdout.strip()) if rc3.returncode == 0 else 0
        out.append({
            "session": session,
            "running": running,
            "pid": pid,
            "pcap_file": str(_pcap_file(session)),
            "pcap_size": size,
        })
    return {"status": "ok", "interface": IFACE, "captures": out}


def main() -> None:
    p = argparse.ArgumentParser(description="Network capture on the host-side veth")
    p.add_argument("--start", action="store_true")
    p.add_argument("--stop", action="store_true")
    p.add_argument("--status", action="store_true")
    p.add_argument("--session", help="Session name (default: timestamp)")
    p.add_argument("--interface", help=f"Override interface (default: {IFACE})")
    p.add_argument("--filter", help=f"Override capture filter (default: {CAPTURE_FILTER!r})")
    p.add_argument("--bpf", help="Display filter (tshark -Y) applied to saved packets")
    args = p.parse_args()

    if args.start:
        result = start(args)
    elif args.stop:
        # Choose between direct stop and docker-exec stop.
        if _needs_docker():
            result = stop_via_docker(args.session)
        else:
            result = stop(args)
    elif args.status:
        if _needs_docker():
            result = status_via_docker()
        else:
            result = status(args)
    else:
        if _needs_docker():
            result = status_via_docker()
        else:
            result = status(args)
    print(json.dumps(result, indent=2))
    sys.exit(0 if result.get("status") == "ok" else 1)


if __name__ == "__main__":
    main()
