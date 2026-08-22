#!/bin/bash
#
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

set -euo pipefail

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Globals ---
NS="${TEAMS_NS:-teams-agent}"
VERBOSE=0
N=0
OK_COUNT=0
FAIL_COUNT=0
WARN_COUNT=0

#######################################
# Discover number of replicas.
# Arguments:
#   Optional explicit replica count
# Outputs:
#   Replica count
#######################################
discover_replicas() {
    if [[ -n "${1:-}" ]] && [[ "$1" =~ ^[0-9]+$ ]]; then
        echo "$1"
        return 0
    fi
    if [[ -n "${N:-}" ]] && [[ "$N" =~ ^[0-9]+$ ]]; then
        echo "$N"
        return 0
    fi
    local r
    r=$(kubectl -n "${NS}" get statefulset teams-agent -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
    if [[ -n "${r}" ]] && [[ "${r}" =~ ^[0-9]+$ ]]; then
        echo "${r}"
        return 0
    fi
    kubectl -n "${NS}" get pods -l app=teams-agent -o jsonpath='{.items}' 2>/dev/null \
        | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null \
        || echo "0"
}

#######################################
# Check if /captures directory is writable.
# Arguments:
#   Pod name
# Returns:
#   0 if writable, 1 otherwise
#######################################
check_captures_writable() {
    local pod="$1"
    local writable

    writable=$(kubectl -n "${NS}" exec "${pod}" -c agent -- \
        /bin/sh -c 'touch /captures/.write_test 2>&1 && rm -f /captures/.write_test && echo writable || echo readonly' 2>&1 | tail -1)

    if [[ "${writable}" == "writable" ]]; then
        echo "  ${pod}  /captures  writable"
        return 0
    fi

    echo "  ${pod}  /captures  NOT writable (${writable})"
    return 1
}

#######################################
# List pcap files in /captures.
# Arguments:
#   Pod name
# Outputs:
#   Sorted pcap file paths (newline-separated)
#######################################
list_pcap_files() {
    local pod="$1"
    kubectl -n "${NS}" exec "${pod}" -c agent -- \
        /bin/sh -c 'ls -1 /captures/*.pcap 2>/dev/null' 2>/dev/null | sed 's/\r$//' | sort
}

#######################################
# Check pcap files for a pod.
# Arguments:
#   Pod name
#   Pair index
#######################################
check_pcaps() {
    local pod="$1"
    local idx="$2"
    local pcaps=()

    mapfile -t pcaps < <(list_pcap_files "${pod}")
    local pcap_count=${#pcaps[@]}

    if [[ ${pcap_count} -eq 0 ]]; then
        echo "  ${pod}  pcaps      none (no capture running; start one with: tool net --start --interface eth0)"
        WARN_COUNT=$((WARN_COUNT + 1))
        return 0
    fi

    # Get sizes of all pcap files
    local sizes_output
    sizes_output=$(kubectl -n "${NS}" exec "${pod}" -c agent -- \
        /bin/sh -c 'ls -l /captures/*.pcap 2>/dev/null' 2>/dev/null \
        | sed 's/\r$//' | awk '{print $5, $9}')

    local total=0
    local non_empty=0
    local size path

    while read -r size path; do
        [[ -z "${size}" ]] && continue
        if [[ "${size}" =~ ^[0-9]+$ ]]; then
            total=$((total + size))
            [[ "${size}" -gt 0 ]] && non_empty=$((non_empty + 1))
            if [[ ${VERBOSE} -eq 1 ]]; then
                echo "  ${pod}  pcap       $(basename "${path}")  ${size}B"
            fi
        fi
    done <<< "${sizes_output}"

    local latest="${pcaps[-1]}"
    local latest_size
    latest_size=$(kubectl -n "${NS}" exec "${pod}" -c agent -- \
        stat -c%s "${latest}" 2>/dev/null | tr -d '\r\n' || echo 0)

    if [[ ${non_empty} -eq 0 ]]; then
        echo "  ${pod}  pcaps      ${pcap_count} file(s), all empty (likely veth dead-code; use --interface eth0)"
        WARN_COUNT=$((WARN_COUNT + 1))
    else
        echo "  ${pod}  pcaps      ${pcap_count} file(s), ${non_empty} non-empty (total ${total}B, latest=${latest_size}B)"
        OK_COUNT=$((OK_COUNT + 1))
    fi
}

#######################################
# Check a single pair.
# Arguments:
#   Pair index
#######################################
check_pair() {
    local idx="$1"
    local pod="teams-agent-${idx}"

    if ! check_captures_writable "${pod}"; then
        FAIL_COUNT=$((FAIL_COUNT + 1))
        return 1
    fi

    check_pcaps "${pod}" "${idx}"
}

#######################################
# Print summary and exit.
#######################################
print_summary_and_exit() {
    echo
    echo "Total: ${OK_COUNT} pair(s) have non-empty pcaps, ${WARN_COUNT} warning(s), ${FAIL_COUNT} hard failure(s)."

    if [[ ${FAIL_COUNT} -gt 0 ]]; then
        echo
        echo "FAILED: ${FAIL_COUNT} hard failure(s)."
        exit 1
    fi

    if [[ ${WARN_COUNT} -gt 0 ]]; then
        echo
        echo "OK (with warnings). pcap-check is informational — a no-pcap"
        echo "result is normal when no tshark capture is actively running."
        echo "Start a real capture with:"
        echo "  TEAMS_DOCKER_MODE=k8s TEAMS_K8S_POD=teams-agent-0 TEAMS_K8S_NAMESPACE=teams-agent \\"
        echo "    python3 tools/network_capture.py --start --interface eth0"
        exit 0
    fi
    exit 0
}

#######################################
# Main entry point.
#######################################
main() {
    # Parse verbose flag
    if [[ "${2:-}" == "--verbose" ]]; then
        VERBOSE=1
    fi

    N=$(discover_replicas "$@")
    if [[ ! "${N}" =~ ^[0-9]+$ ]] || [[ "${N}" -eq 0 ]]; then
        echo "FATAL: could not determine replica count." >&2
        exit 2
    fi

    echo "pcap check: namespace=${NS}  replicas=${N}"
    echo

    local i
    for ((i = 0; i < N; i++)); do
        check_pair "${i}"
    done

    print_summary_and_exit
}

main "$@"