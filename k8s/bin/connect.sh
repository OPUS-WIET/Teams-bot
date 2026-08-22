#!/bin/bash
#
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

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly DEFAULT_NS="${TEAMS_NS:-teams-agent}"
readonly CDP_BASE="${CDP_BASE:-30200}"
readonly VNC_BASE="${VNC_BASE:-30500}"
readonly NOVNC_BASE="${NOVNC_BASE:-30800}"
readonly RELEASE_NAME="${TEAMS_RELEASE_NAME:-teams-agent}"

# --- Globals ---
NS="${DEFAULT_NS}"
cmd="${1:-ls}"

#######################################
# Detect the node IP for NodePort access.
# Outputs:
#   Node IP address
#######################################
detect_node_ip() {
    local node_count provider node_ip

    node_count=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
    provider=$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null || true)

    # kind: single-node kind maps NodePorts to host loopback via extraPortMappings
    if [[ "${node_count}" -eq 1 && "${provider}" == kind://* ]]; then
        echo "127.0.0.1"
        return 0
    fi

    # minikube: try the tunnel endpoint
    if command -v minikube >/dev/null 2>&1 && minikube status >/dev/null 2>&1; then
        local tunnel_ip
        tunnel_ip=$(minikube ip 2>/dev/null || true)
        if [[ -n "${tunnel_ip}" ]]; then
            echo "${tunnel_ip}"
            return 0
        fi
    fi

    # Multi-node or cloud cluster: use node's primary IP
    node_ip=$(kubectl get nodes --no-headers \
        -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
    if [[ -z "${node_ip}" || "${node_ip}" == "<none>" ]]; then
        node_ip=$(kubectl get nodes --no-headers \
            -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}' 2>/dev/null || true)
    fi
    echo "${node_ip:-127.0.0.1}"
}

#######################################
# Check if running on a local single-node cluster.
# Returns:
#   0 if local, 1 otherwise
#######################################
is_local_cluster() {
    local provider node_count

    provider=$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null || true)
    node_count=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)

    if [[ "${provider}" == kind://* ]] || \
       kubectl get nodes -o jsonpath='{.items[0].metadata.labels}' 2>/dev/null \
            | grep -q "node-role.kubernetes.io/control-plane"; then
        if [[ "${node_count}" -eq 1 ]]; then
            return 0
        fi
    fi
    return 1
}

#######################################
# Print usage and exit.
#######################################
print_usage() {
    sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

#######################################
# List all pairs and their status.
#######################################
list_pairs() {
    echo "=== Pairs in namespace '${NS}' ==="
    kubectl -n "${NS}" get pods -l app=teams-agent -o wide 2>&1 \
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
    kubectl -n "${NS}" get svc --field-selector spec.type=NodePort \
        -o custom-columns="NAME:.metadata.name,NODEPORT:.spec.ports[0].nodePort" 2>&1 \
        | awk 'NR==1 || /teams-agent-/'
    echo
    echo "Use 'k8s/bin/connect.sh <pair-index> [cdp|vnc|novnc] [--pf]' to get URLs."
}

#######################################
# Resolve pod name for a given pair index.
# Arguments:
#   Pair index
# Outputs:
#   Pod name
# Returns:
#   0 on success, 1 if not found
#######################################
resolve_pod_name() {
    local idx="$1"
    local pod="${RELEASE_NAME}-${idx}"

    if kubectl -n "${NS}" get pod "${pod}" >/dev/null 2>&1; then
        echo "${pod}"
        return 0
    fi

    # Detect actual release name from StatefulSet
    local actual
    actual=$(kubectl -n "${NS}" get pods -l app=teams-agent \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null \
        | sed -E "s/-[0-9]+$/-${idx}/")
    if [[ -n "${actual}" ]] && kubectl -n "${NS}" get pod "${actual}" >/dev/null 2>&1; then
        echo "${actual}"
        return 0
    fi

    return 1
}

#######################################
# Print URLs for a pair.
# Arguments:
#   Service type (cdp|vnc|novnc|all)
#   Node IP
#   CDP port
#   VNC port
#   noVNC port
#######################################
print_urls() {
    local service="$1"
    local node_ip="$2"
    local cdp_port="$3"
    local vnc_port="$4"
    local novnc_port="$5"

    # Use ;;& fallthrough for 'all' to match multiple cases
    case "${service}" in
        cdp|all)
            printf "  %-8s  http://%s:%s/json/version\n" "CDP" "${node_ip}" "${cdp_port}"
            ;;&
        vnc|all)
            printf "  %-8s  vnc://%s:%s\n" "VNC" "${node_ip}" "${vnc_port}"
            ;;&
        novnc|all)
            printf "  %-8s  http://%s:%s/vnc.html?autoconnect=1&resize=scale\n" \
                "noVNC" "${node_ip}" "${novnc_port}"
            ;;
    esac
}

#######################################
# Start kubectl port-forward.
# Arguments:
#   Pod name
#   Service type
#######################################
start_port_forward() {
    local pod="$1"
    local service="$2"
    local pf_args=()

    case "${service}" in
        cdp|all) pf_args+=(9222:9222) ;;&
        vnc|all) pf_args+=(5900:5900) ;;&
        novnc|all) pf_args+=(6080:6080) ;;
    esac

    [[ ${#pf_args[@]} -eq 0 ]] && pf_args=(9222:9222 5900:5900 6080:6080)

    echo
    echo "Starting kubectl port-forward to localhost (Ctrl-C to stop)..."
    exec kubectl -n "${NS}" port-forward "${pod}" "${pf_args[@]}"
}

#######################################
# Main entry point.
#######################################
main() {
    case "${cmd}" in
        ls|list|"")
            list_pairs
            return 0
            ;;
        help|-h|--help)
            print_usage
            return 0
            ;;
    esac

    # Pair-index subcommand
    local idx="${cmd}"
    if ! [[ "${idx}" =~ ^[0-9]+$ ]]; then
        echo "ERROR: pair index must be a non-negative integer, got '${idx}'" >&2
        return 1
    fi

    local service="${2:-all}"
    local pf=0
    if [[ "${3:-}" == "--pf" ]] || [[ "${2:-}" == "--pf" ]]; then
        pf=1
        # If --pf was second arg, service is actually "all"
        if [[ "${2:-}" == "--pf" ]]; then
            service="all"
        fi
    fi

    local pod
    pod=$(resolve_pod_name "${idx}") || {
        echo "ERROR: pod for pair ${idx} not found in namespace '${NS}'." >&2
        echo "       Use 'k8s/bin/connect.sh ls' to see available pairs." >&2
        return 1
    }

    local node_ip
    node_ip="${TEAMS_NODE_IP:-$(detect_node_ip)}"

    local cdp_port=$((CDP_BASE + idx))
    local vnc_port=$((VNC_BASE + idx))
    local novnc_port=$((NOVNC_BASE + idx))

    echo "Pair ${idx} (${pod}) on ${node_ip}:"
    print_urls "${service}" "${node_ip}" "${cdp_port}" "${vnc_port}" "${novnc_port}"

    if [[ "${pf}" -eq 1 ]]; then
        start_port_forward "${pod}" "${service}"
    fi
}

main "$@"