#!/usr/bin/env bash
# k8s/bin/connect.sh — pair-index → URL helper.
#
# Prints the URLs (and optionally kubectl port-forwards) for one
# specific pair, or lists all pairs with their status.
#
# Usage:
#   k8s/bin/connect.sh                  # default: list all pairs
#   k8s/bin/connect.sh ls               # same as above
#   k8s/bin/connect.sh 0                # print all URLs for pair 0
#   k8s/bin/connect.sh 0 cdp            # print just the CDP URL for pair 0
#   k8s/bin/connect.sh 0 cdp --pf       # also kubectl port-forward to localhost
#   k8s/bin/connect.sh 0 all --pf       # port-forward CDP+VNC+noVNC for pair 0
#
# Environment:
#   TEAMS_NS               namespace (default: teams-agent)
#   TEAMS_NODE_IP          override the auto-detected node IP
#
# How the node IP is chosen:
#   * If the cluster looks like kind/minikube (single-node local cluster
#     with ports already mapped to 127.0.0.1), we use 127.0.0.1.
#   * Otherwise we use the node's InternalIP (ExternalIP as fallback).
#
# No sudo is required. All kubectl commands run as the current user.

set -euo pipefail

NS="${TEAMS_NS:-teams-agent}"
CDP_BASE="${CDP_BASE:-30200}"
VNC_BASE="${VNC_BASE:-30500}"
NOVNC_BASE="${NOVNC_BASE:-30800}"

# ---------- helpers ----------
detect_node_ip() {
    # Auto-detect: prefer 127.0.0.1 if the cluster is local (kind /
    # minikube / single-node k3s-in-docker), where NodePort services
    # are reachable on the host's loopback thanks to container port
    # mappings. Otherwise, use the node's primary IP.
    local nodes node_ip provider node_count
    node_count=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
    provider=$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null || true)

    # kind uses providerID "kind://..." — single-node kind always maps
    # NodePorts to the host's loopback via extraPortMappings.
    if [[ "$node_count" -eq 1 && "$provider" == kind://* ]]; then
        echo "127.0.0.1"
        return 0
    fi
    # minikube: try the tunnel endpoint (the IP that 'minikube service'
    # uses). Fall back to the node IP if that's missing.
    if command -v minikube >/dev/null 2>&1 && minikube status >/dev/null 2>&1; then
        local tunnel_ip
        tunnel_ip=$(minikube ip 2>/dev/null || true)
        if [[ -n "$tunnel_ip" ]]; then
            echo "$tunnel_ip"
            return 0
        fi
    fi

    # Multi-node or cloud cluster: use the node's primary IP.
    node_ip=$(kubectl get nodes --no-headers -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
    if [[ -z "$node_ip" || "$node_ip" == "<none>" ]]; then
        node_ip=$(kubectl get nodes --no-headers -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}' 2>/dev/null || true)
    fi
    echo "${node_ip:-127.0.0.1}"
}

# Pad to 4 digits for readability (don't affect TCP semantics).
fmt_port() {
    printf "%d\n" "$1"
}

# ---------- subcommand dispatch ----------
cmd="${1:-ls}"

case "$cmd" in
    ls|list|"")
        echo "=== Pairs in namespace '$NS' ==="
        kubectl -n "$NS" get pods -l app=teams-agent -o wide 2>&1 \
            | awk 'NR==1 || /teams-agent-/ \
                { \
                    if (NR==1) { \
                        print "  PAIR                  READY   STATUS     RESTARTS   AGE            IP             NODE"; \
                        print "  ----                  -----   ------     --------   ---            --             ----"; \
                    } else { \
                        printf "  %-22s %-7s %-10s %-9s %-13s %-14s %s\n", $1, $2, $3, $4, $5, $6, $7 \
                    } \
                }'
        echo
        echo "=== Per-pair NodePort Services ==="
        kubectl -n "$NS" get svc --field-selector spec.type=NodePort \
            -o custom-columns="NAME:.metadata.name,NODEPORT:.spec.ports[0].nodePort" 2>&1 \
            | awk 'NR==1 || /teams-agent-/'
        echo
        echo "Use 'k8s/bin/connect.sh <pair-index> [cdp|vnc|novnc] [--pf]' to get URLs."
        exit 0
        ;;
    help|-h|--help)
        sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
esac

# Pair-index subcommand
IDX="$cmd"
if ! [[ "$IDX" =~ ^[0-9]+$ ]]; then
    echo "ERROR: pair index must be a non-negative integer, got '$IDX'" >&2
    exit 1
fi
SERVICE="${2:-all}"
PF=0
[[ "${3:-}" == "--pf" || "${2:-}" == "--pf" ]] && PF=1
shift 2 2>/dev/null || true
POD="${TEAMS_RELEASE_NAME:-teams-agent}-${IDX}"
# Detect the actual release name from the StatefulSet
if ! kubectl -n "$NS" get pod "$POD" >/dev/null 2>&1; then
    actual=$(kubectl -n "$NS" get pods -l app=teams-agent \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null \
        | sed -E "s/-[0-9]+\$/-${IDX}/")
    if [[ -n "$actual" ]] && kubectl -n "$NS" get pod "$actual" >/dev/null 2>&1; then
        POD="$actual"
    else
        echo "ERROR: pod '$POD' not found in namespace '$NS'." >&2
        echo "       Use 'k8s/bin/connect.sh ls' to see available pairs." >&2
        exit 1
    fi
fi

# Resolve node IP
NODE_IP="${TEAMS_NODE_IP:-$(detect_node_ip)}"

CDP_PORT=$(fmt_port $((CDP_BASE + IDX)))
VNC_PORT=$(fmt_port $((VNC_BASE + IDX)))
NOVNC_PORT=$(fmt_port $((NOVNC_BASE + IDX)))

# Detect kind/minikube by examining the container runtime rather than
# the node name prefix (which differs by kind version).
is_local_cluster() {
    local provider
    provider=$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null || true)
    # kind sets providerID to "kind://docker/<cluster>/<node>"
    # minikube sets it to something like "kvm2://..." or "docker://..."
    if [[ "$provider" == kind://* ]] || \
       kubectl get nodes -o jsonpath='{.items[0].metadata.labels}' 2>/dev/null | grep -q "node-role.kubernetes.io/control-plane"; then
        # Single-node kind always has the port-mapped to host loopback.
        # For other single-node local clusters (minikube with default tunnel,
        # k3s in docker, etc.) the same applies.
        if [[ "$(kubectl get nodes --no-headers 2>/dev/null | wc -l)" -eq 1 ]]; then
            return 0
        fi
    fi
    return 1
}

print_urls() {
    # SERVICE values:
    #   cdp    → just CDP
    #   vnc    → just native VNC (the vnc:// protocol URL)
    #   novnc  → just noVNC web URL
    #   all    → CDP + native VNC + noVNC
    #
    # Use ;;& (not ;;) so that when SERVICE=all we match BOTH the
    # vnc|all and novnc|all branches. ;; would exit the case after the
    # first match.
    case "$SERVICE" in
        cdp|all)
            printf "  %-8s  http://%s:%s/json/version\n" "CDP" "$NODE_IP" "$CDP_PORT"
            ;;&
        vnc|all)
            printf "  %-8s  vnc://%s:%s\n" "VNC" "$NODE_IP" "$VNC_PORT"
            ;;&
        novnc|all)
            printf "  %-8s  http://%s:%s/vnc.html?autoconnect=1&resize=scale\n" "noVNC" "$NODE_IP" "$NOVNC_PORT"
            ;;
    esac
}

echo "Pair ${IDX} (${POD}) on ${NODE_IP}:"
print_urls

if [[ "$PF" -eq 1 ]]; then
    echo
    echo "Starting kubectl port-forward to localhost (Ctrl-C to stop)..."
    local_pf_args=()
    case "$SERVICE" in
        cdp|all)
            local_pf_args+=(9222:9222) ;;&
        vnc|all)
            local_pf_args+=(5900:5900) ;;&
        novnc|all)
            local_pf_args+=(6080:6080) ;;
    esac
    [[ ${#local_pf_args[@]} -eq 0 ]] && local_pf_args=(9222:9222 5900:5900 6080:6080)
    exec kubectl -n "$NS" port-forward "$POD" "${local_pf_args[@]}"
fi