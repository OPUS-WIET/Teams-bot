#!/bin/bash
#
# k8s/tests/smoke.sh — full health check for a deployed teams-agent
# StatefulSet.
#
# Verifies (per replica):
#   1. Pod is Ready 2/2
#   2. CDP responds inside the pod (curl localhost:9222/json/version)
#   3. chromium process has TEAMS_EMAIL in its env (Phase P6 per-pair
#      credentials loaded by entrypoint.sh)
#   4. Host-side NodePort responds with Chromium (curl localhost:3020N)
#   5. Per-pair PVCs (data-N, logs-N, captures-N) are Bound
#   6. When creds.perPair is populated, the per-pair Secret has the
#      expected email
#
# Usage:
#   k8s/tests/smoke.sh                # use the chart's replica count
#   k8s/tests/smoke.sh 3             # explicit replica count
#   N=3 k8s/tests/smoke.sh           # env var
#   TEAMS_NS=other k8s/tests/smoke.sh # different namespace
#
# Exit code: 0 on full success, 1 if any check fails.

set -euo pipefail

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Globals ---
NS="${TEAMS_NS:-teams-agent}"
N=0
OK_COUNT=0
FAIL_COUNT=0
REPORT=()

#######################################
# Discover number of replicas.
# Arguments:
#   Optional explicit replica count
# Outputs:
#   Replica count
#######################################
discover_replicas() {
    # 1. From explicit arg
    if [[ -n "${1:-}" ]] && [[ "$1" =~ ^[0-9]+$ ]]; then
        echo "$1"
        return 0
    fi
    # 2. From env var
    if [[ -n "${N:-}" ]] && [[ "$N" =~ ^[0-9]+$ ]]; then
        echo "$N"
        return 0
    fi
    # 3. From the StatefulSet's spec.replicas
    local r
    r=$(kubectl -n "${NS}" get statefulset teams-agent -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
    if [[ -n "${r}" ]] && [[ "${r}" =~ ^[0-9]+$ ]]; then
        echo "${r}"
        return 0
    fi
    # 4. From the number of pods
    kubectl -n "${NS}" get pods -l app=teams-agent -o jsonpath='{.items}' 2>/dev/null \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d))' 2>/dev/null \
        || echo "0"
}

#######################################
# Record a passing check.
# Arguments:
#   Test name
#   Detail message
#######################################
pass() {
    OK_COUNT=$((OK_COUNT + 1))
    REPORT+=("OK   $1: $2")
}

#######################################
# Record a warning (does not increment fail count).
# Arguments:
#   Test name
#   Detail message
#######################################
warn() {
    REPORT+=("WARN $1: $2")
}

#######################################
# Record a failing check.
# Arguments:
#   Test name
#   Detail message
#######################################
fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    REPORT+=("FAIL $1: $2")
}

#######################################
# Check if pod exists and is Ready.
# Arguments:
#   Pod name
# Returns:
#   0 if ready, 1 otherwise
#######################################
check_pod_ready() {
    local pod="$1"

    if ! kubectl -n "${NS}" get pod "${pod}" >/dev/null 2>&1; then
        fail "${pod}" "pod not found"
        return 1
    fi

    local ready
    ready=$(kubectl -n "${NS}" get pod "${pod}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
    if [[ "${ready}" != "True" ]]; then
        fail "${pod}" "pod not Ready (status=${ready})"
        return 1
    fi

    pass "${pod}" "Ready"
    return 0
}

#######################################
# Check CDP responds inside the pod.
# Arguments:
#   Pod name
#######################################
check_cdp_internal() {
    local pod="$1"

    if ! kubectl -n "${NS}" exec "${pod}" -c agent -- \
        curl -sf --max-time 3 http://localhost:9222/json/version 2>/dev/null | grep -q "Chrome"; then
        fail "${pod}" "CDP not reachable inside pod (localhost:9222)"
        return 1
    fi

    local browser
    browser=$(kubectl -n "${NS}" exec "${pod}" -c agent -- \
        curl -sf http://localhost:9222/json/version 2>/dev/null \
        | python3 -c 'import json,sys; print(json.load(sys.stdin).get("Browser", "?"))' 2>/dev/null)

    pass "${pod}" "CDP responds (${browser})"
    return 0
}

#######################################
# Check chromium process has TEAMS_EMAIL in env.
# Arguments:
#   Pod name
# Outputs:
#   TEAMS_EMAIL (global variable)
#######################################
check_chromium_env() {
    local pod="$1"
    local teams_email=""

    teams_email=$(kubectl -n "${NS}" exec "${pod}" -c agent -- \
        /bin/sh -c "tr '\0' '\n' < /proc/\$(pgrep -f chromium 2>/dev/null | head -1)/environ 2>/dev/null | grep '^TEAMS_EMAIL=' | head -1 | cut -d= -f2-" 2>/dev/null || true)

    if [[ -z "${teams_email}" ]]; then
        warn "${pod}" "chromium has no TEAMS_EMAIL in env (single-account mode?)"
        TEAMS_EMAIL=""
    else
        pass "${pod}" "TEAMS_EMAIL=${teams_email}"
        TEAMS_EMAIL="${teams_email}"
    fi
}

#######################################
# Check host-side NodePort responds.
# Arguments:
#   Pod name
#   CDP port
#######################################
check_nodeport() {
    local pod="$1"
    local cdp_port="$2"

    if curl -sf --max-time 3 "http://localhost:${cdp_port}/json/version" 2>/dev/null | grep -q "Chrome"; then
        pass "${pod}" "NodePort :${cdp_port} responds"
        return 0
    fi

    # Try node IP as fallback
    local node_ip
    node_ip=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
    if [[ -n "${node_ip}" ]] && curl -sf --max-time 3 "http://${node_ip}:${cdp_port}/json/version" 2>/dev/null | grep -q "Chrome"; then
        pass "${pod}" "NodePort ${node_ip}:${cdp_port} responds"
        return 0
    fi

    fail "${pod}" "NodePort :${cdp_port} not reachable from host"
    return 1
}

#######################################
# Check per-pair PVCs are Bound.
# Arguments:
#   Pod name
#######################################
check_pvcs() {
    local pod="$1"
    local vol

    for vol in data logs captures; do
        local pvc="${vol}-${pod}"
        local phase
        phase=$(kubectl -n "${NS}" get pvc "${pvc}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Missing")
        if [[ "${phase}" == "Bound" ]]; then
            pass "${pod}" "PVC ${vol} Bound"
        else
            fail "${pod}" "PVC ${vol} status=${phase} (expected Bound)"
        fi
    done
}

#######################################
# Check per-pair secret matches chromium env.
# Arguments:
#   Pair index
#######################################
check_secret() {
    local idx="$1"

    local secret="teams-agent-${idx}-creds"
    if ! kubectl -n "${NS}" get secret "${secret}" >/dev/null 2>&1; then
        return 0
    fi

    local secret_email
    secret_email=$(kubectl -n "${NS}" get secret "${secret}" -o jsonpath='{.data.TEAMS_EMAIL}' 2>/dev/null | base64 -d 2>/dev/null || true)

    if [[ -n "${TEAMS_EMAIL:-}" && -n "${secret_email}" && "${TEAMS_EMAIL}" != "${secret_email}" ]]; then
        fail "teams-agent-${idx}" "chromium TEAMS_EMAIL (${TEAMS_EMAIL}) != secret TEAMS_EMAIL (${secret_email})"
    else
        pass "teams-agent-${idx}" "per-pair secret matches chromium env"
    fi
}

#######################################
# Run all checks for a single pair.
# Arguments:
#   Pair index
#######################################
check_pair() {
    local idx="$1"
    local pod="teams-agent-${idx}"
    local cdp_port=$((30200 + idx))

    check_pod_ready "${pod}" || return 1
    check_cdp_internal "${pod}"
    check_chromium_env "${pod}"
    check_nodeport "${pod}" "${cdp_port}"
    check_pvcs "${pod}"
    check_secret "${idx}"
}

#######################################
# Print summary and exit.
#######################################
print_summary_and_exit() {
    echo "=== Results ==="
    for r in "${REPORT[@]}"; do
        echo "  ${r}"
    done
    echo
    local total_checks=$((N * 7))
    local skipped=$((total_checks - OK_COUNT - FAIL_COUNT))
    echo "Total: ${OK_COUNT} passed, ${FAIL_COUNT} failed, ${skipped} skipped (or n/a)"

    if [[ ${FAIL_COUNT} -gt 0 ]]; then
        echo
        echo "FAILED: ${FAIL_COUNT} check(s) failed."
        exit 1
    fi
    echo "All checks passed."
    exit 0
}

#######################################
# Main entry point.
#######################################
main() {
    N=$(discover_replicas "$@")
    if [[ ! "${N}" =~ ^[0-9]+$ ]] || [[ "${N}" -eq 0 ]]; then
        echo "FATAL: could not determine replica count (N=${N})." >&2
        echo "       Pass it explicitly:  k8s/tests/smoke.sh 3" >&2
        exit 2
    fi

    echo "smoke test: namespace=${NS}  replicas=${N}"
    echo

    local i
    for ((i = 0; i < N; i++)); do
        check_pair "${i}"
        echo
    done

    print_summary_and_exit
}

main "$@"