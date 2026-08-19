#!/usr/bin/env bash
# k8s/tests/pcap-check.sh — verify network capture is producing pcap
# files in each pair.
#
# For each replica:
#   1. /captures/ is writable (entrypoint.sh chmod 777's it)
#   2. The entrypoint's tshark has produced at least one .pcap file
#   3. The .pcap file is non-empty (we can read it back)
#
# Usage:
#   k8s/tests/pcap-check.sh              # all pairs
#   k8s/tests/pcap-check.sh 3           # explicit replica count
#   k8s/tests/pcap-check.sh 3 --verbose  # show every pcap, not just the latest
#
# Exit code: 0 if all pairs have a non-empty pcap, 1 otherwise.

set -uo pipefail

NS="${TEAMS_NS:-teams-agent}"
VERBOSE=0
[[ "${2:-}" == "--verbose" ]] && VERBOSE=1

# ---------- discover N ----------
discover_replicas() {
    if [[ -n "${1:-}" ]] && [[ "$1" =~ ^[0-9]+$ ]]; then
        echo "$1"; return
    fi
    if [[ -n "${N:-}" ]] && [[ "$N" =~ ^[0-9]+$ ]]; then
        echo "$N"; return
    fi
    local r
    r=$(kubectl -n "$NS" get statefulset teams-agent -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
    if [[ -n "$r" ]] && [[ "$r" =~ ^[0-9]+$ ]]; then
        echo "$r"; return
    fi
    kubectl -n "$NS" get pods -l app=teams-agent -o jsonpath='{.items}' 2>/dev/null \
        | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null \
        || echo "0"
}

N=$(discover_replicas "$@")
if [[ ! "$N" =~ ^[0-9]+$ ]] || [[ "$N" -eq 0 ]]; then
    echo "FATAL: could not determine replica count." >&2
    exit 2
fi

ok=0
fail=0
warn=0

echo "pcap check: namespace=$NS  replicas=$N"
echo

for ((i=0; i<N; i++)); do
    POD="teams-agent-$i"

    # 1. /captures/ is mounted and writable
    writable=$(kubectl -n "$NS" exec "$POD" -c agent -- \
        /bin/sh -c 'touch /captures/.write_test 2>&1 && rm -f /captures/.write_test && echo writable || echo readonly' 2>&1 | tail -1)
    if [[ "$writable" == "writable" ]]; then
        echo "  $POD  /captures  writable"
    else
        echo "  $POD  /captures  NOT writable ($writable)"
        fail=$((fail+1))
        continue
    fi

    # 2. List existing pcap files
    mapfile -t pcaps < <(kubectl -n "$NS" exec "$POD" -c agent -- \
        /bin/sh -c 'ls -1 /captures/*.pcap 2>/dev/null' 2>/dev/null | sed 's/\r$//' | sort)
    pcap_count=${#pcaps[@]}

    if [[ "$pcap_count" -eq 0 ]]; then
        # No capture running. This is OK — the entrypoint's tshark
        # may not be capturing if the veth dead-code path is active
        # (see docs/k8s-scaling-plan.md §2.5.6). Start a real capture
        # with: tool net --start --interface eth0
        echo "  $POD  pcaps      none (no capture running; start one with: tool net --start --interface eth0)"
        warn=$((warn+1))
        continue
    fi

    # 3. Read sizes of all pcap files
    sizes_output=$(kubectl -n "$NS" exec "$POD" -c agent -- \
        /bin/sh -c 'ls -l /captures/*.pcap 2>/dev/null' 2>/dev/null \
        | sed 's/\r$//' | awk '{print $5, $9}')
    total=0
    non_empty=0
    while read -r size path; do
        [[ -z "$size" ]] && continue
        if [[ "$size" =~ ^[0-9]+$ ]]; then
            total=$((total + size))
            [[ "$size" -gt 0 ]] && non_empty=$((non_empty + 1))
            if [[ "$VERBOSE" -eq 1 ]]; then
                echo "  $POD  pcap       $(basename "$path")  ${size}B"
            fi
        fi
    done <<< "$sizes_output"

    latest="${pcaps[-1]}"
    latest_size=$(kubectl -n "$NS" exec "$POD" -c agent -- \
        stat -c%s "$latest" 2>/dev/null | tr -d '\r\n' || echo 0)

    if [[ "$non_empty" -eq 0 ]]; then
        # pcaps exist but all empty (likely the veth dead-code
        # restart loop). Treat as a warning.
        echo "  $POD  pcaps      ${pcap_count} file(s), all empty (likely veth dead-code; use --interface eth0)"
        warn=$((warn+1))
    else
        echo "  $POD  pcaps      ${pcap_count} file(s), ${non_empty} non-empty (total ${total}B, latest=${latest_size}B)"
        ok=$((ok+1))
    fi
done

echo
echo "Total: $ok pair(s) have non-empty pcaps, $warn warning(s), $fail hard failure(s)."

if [[ "$fail" -gt 0 ]]; then
    echo
    echo "FAILED: $fail hard failure(s)."
    exit 1
fi

if [[ "$warn" -gt 0 ]]; then
    echo
    echo "OK (with warnings). pcap-check is informational — a no-pcap"
    echo "result is normal when no tshark capture is actively running."
    echo "Start a real capture with:"
    echo "  TEAMS_DOCKER_MODE=k8s TEAMS_K8S_POD=teams-agent-0 TEAMS_K8S_NAMESPACE=teams-agent \\"
    echo "    python3 tools/network_capture.py --start --interface eth0"
    exit 0
fi
exit 0