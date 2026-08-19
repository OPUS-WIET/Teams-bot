#!/usr/bin/env bash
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

set -uo pipefail

NS="${TEAMS_NS:-teams-agent}"

# ---------- discover N (the number of replicas) ----------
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
    r=$(kubectl -n "$NS" get statefulset teams-agent -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
    if [[ -n "$r" ]] && [[ "$r" =~ ^[0-9]+$ ]]; then
        echo "$r"
        return 0
    fi
    # 4. From the number of pods
    kubectl -n "$NS" get pods -l app=teams-agent -o jsonpath='{.items}' 2>/dev/null \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d))' 2>/dev/null \
        || echo "0"
}

N=$(discover_replicas "$@")
if [[ ! "$N" =~ ^[0-9]+$ ]] || [[ "$N" -eq 0 ]]; then
    echo "FATAL: could not determine replica count (N=$N)." >&2
    echo "       Pass it explicitly:  k8s/tests/smoke.sh 3" >&2
    exit 2
fi

# ---------- counters ----------
ok=0
fail=0
report=()

pass() { ok=$((ok+1)); report+=("OK   $1: $2"); }
warn() { report+=("WARN $1: $2"); }   # does not increment fail
fail() { fail=$((fail+1)); report+=("FAIL $1: $2"); }

# ---------- header ----------
echo "smoke test: namespace=$NS  replicas=$N"
echo

# ---------- per-pair checks ----------
for ((i=0; i<N; i++)); do
    POD="teams-agent-$i"
    CDP_PORT=$((30200 + i))
    VNC_PORT=$((30500 + i))
    NOVNC_PORT=$((30800 + i))

    # 1. Pod Ready
    if ! kubectl -n "$NS" get pod "$POD" >/dev/null 2>&1; then
        fail "$POD" "pod not found"
        continue
    fi
    READY=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
    if [[ "$READY" != "True" ]]; then
        fail "$POD" "pod not Ready (status=$READY)"
        continue
    fi
    pass "$POD" "Ready"

    # 2. CDP responds inside the pod
    if ! kubectl -n "$NS" exec "$POD" -c agent -- \
        curl -sf --max-time 3 http://localhost:9222/json/version 2>/dev/null | grep -q "Chrome"; then
        fail "$POD" "CDP not reachable inside pod (localhost:9222)"
    else
        BROWSER=$(kubectl -n "$NS" exec "$POD" -c agent -- \
            curl -sf http://localhost:9222/json/version 2>/dev/null \
            | python3 -c 'import json,sys; print(json.load(sys.stdin).get("Browser", "?"))' 2>/dev/null)
        pass "$POD" "CDP responds ($BROWSER)"
    fi

    # 3. chromium process has TEAMS_EMAIL in its env (Phase P6)
    TEAMS_EMAIL=$(kubectl -n "$NS" exec "$POD" -c agent -- \
        /bin/sh -c "tr '\0' '\n' < /proc/\$(pgrep -f chromium 2>/dev/null | head -1)/environ 2>/dev/null | grep '^TEAMS_EMAIL=' | head -1 | cut -d= -f2-" 2>/dev/null || true)
    if [[ -z "$TEAMS_EMAIL" ]]; then
        warn "$POD" "chromium has no TEAMS_EMAIL in env (single-account mode?)"
    else
        pass "$POD" "TEAMS_EMAIL=$TEAMS_EMAIL"
    fi

    # 4. Host-side NodePort responds with Chromium
    if curl -sf --max-time 3 "http://localhost:${CDP_PORT}/json/version" 2>/dev/null | grep -q "Chrome"; then
        pass "$POD" "NodePort :${CDP_PORT} responds"
    else
        # Allow load-balancer-style external IP via connect.sh logic
        NODE_IP=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
        if [[ -n "$NODE_IP" ]] && curl -sf --max-time 3 "http://${NODE_IP}:${CDP_PORT}/json/version" 2>/dev/null | grep -q "Chrome"; then
            pass "$POD" "NodePort ${NODE_IP}:${CDP_PORT} responds"
        else
            fail "$POD" "NodePort :${CDP_PORT} not reachable from host"
        fi
    fi

    # 5. Per-pair PVCs are Bound
    for vol in data logs captures; do
        PVC="${vol}-${POD}"
        PHASE=$(kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Missing")
        if [[ "$PHASE" == "Bound" ]]; then
            pass "$POD" "PVC ${vol} Bound"
        else
            fail "$POD" "PVC ${vol} status=$PHASE (expected Bound)"
        fi
    done

    # 6. Per-pair Secret email matches (if creds.perPair is populated)
    SECRET="teams-agent-${i}-creds"
    if kubectl -n "$NS" get secret "$SECRET" >/dev/null 2>&1; then
        SECRET_EMAIL=$(kubectl -n "$NS" get secret "$SECRET" -o jsonpath='{.data.TEAMS_EMAIL}' 2>/dev/null \
            | base64 -d 2>/dev/null || true)
        if [[ -n "$TEAMS_EMAIL" && -n "$SECRET_EMAIL" && "$TEAMS_EMAIL" != "$SECRET_EMAIL" ]]; then
            fail "$POD" "chromium TEAMS_EMAIL ($TEAMS_EMAIL) != secret TEAMS_EMAIL ($SECRET_EMAIL)"
        else
            pass "$POD" "per-pair secret matches chromium env"
        fi
    fi
    echo
done

# ---------- summary ----------
echo "=== Results ==="
for r in "${report[@]}"; do
    echo "  $r"
done
echo
echo "Total: $ok passed, $fail failed, $((N*7 - ok - fail)) skipped (or n/a)"

if [[ "$fail" -gt 0 ]]; then
    echo
    echo "FAILED: $fail check(s) failed."
    exit 1
fi
echo "All checks passed."
exit 0