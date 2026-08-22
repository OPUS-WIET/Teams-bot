#!/bin/bash
#
# k8s/bin/cluster-create.sh
#
# Create a local single-node Kubernetes cluster for development and
# end-to-end testing of the teams-agent chart.
#
# Currently uses `kind` (Kubernetes IN Docker). Override the runtime
# via $CLUSTER_TOOL (e.g. `minikube`, `k3d`) to switch.
#
# Side effects:
#   - Creates a Docker container named after the cluster
#   - Writes a kubeconfig to ~/.kube/config (or merges into it)
#   - The cluster's Control-Plane node IP is reachable on 127.0.0.1
#     via kind's port mappings (we expose 30200..30299 for CDP, 30500..
#     30599 for VNC, 30800..30899 for noVNC).
#
# Usage:
#   k8s/bin/cluster-create.sh                     # name defaults to "teams-test"
#   k8s/bin/cluster-create.sh my-cluster          # custom name
#   CLUSTER_TOOL=minikube k8s/bin/cluster-create.sh
#
# No sudo is required. The cluster runs entirely as a Docker container.

set -euo pipefail

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# Port ranges for per-pair NodePort services (Phase P3)
readonly CDP_PORT_START=30200
readonly CDP_PORT_END=30299
readonly VNC_PORT_START=30500
readonly VNC_PORT_END=30599
readonly NOVNC_PORT_START=30800
readonly NOVNC_PORT_END=30899

# --- Globals ---
CLUSTER_NAME="${1:-${CLUSTER_NAME:-teams-test}}"
CLUSTER_TOOL="${CLUSTER_TOOL:-kind}"

#######################################
# Generate kind cluster config with port mappings.
# Outputs:
#   YAML config to stdout
#######################################
generate_kind_config() {
    cat <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
EOF
    local p
    for p in $(seq "${CDP_PORT_START}" "${CDP_PORT_END}") \
               $(seq "${VNC_PORT_START}" "${VNC_PORT_END}") \
               $(seq "${NOVNC_PORT_START}" "${NOVNC_PORT_END}"); do
        cat <<EOP
      - containerPort: ${p}
        hostPort: ${p}
        protocol: TCP
EOP
    done
}

#######################################
# Create a kind cluster.
# Arguments:
#   Cluster name
# Returns:
#   0 on success, non-zero on error
#######################################
create_kind_cluster() {
    local name="$1"

    if ! command -v kind >/dev/null 2>&1; then
        echo "FATAL: 'kind' not on PATH. Install with:" >&2
        echo "  webi kind                  # user-local, no sudo" >&2
        echo "  curl ... /usr/local/bin/   # system-wide, needs sudo" >&2
        return 1
    fi

    if kind get clusters 2>/dev/null | grep -qx "${name}"; then
        echo "Cluster '${name}' already exists. Use 'cluster-delete.sh' first to recreate."
        return 0
    fi

    echo "==> Creating kind cluster '${name}' (single-node)"
    generate_kind_config | kind create cluster --name "${name}" --config=-
}

#######################################
# Create a minikube profile.
# Arguments:
#   Profile name
# Returns:
#   0 on success, non-zero on error
#######################################
create_minikube_cluster() {
    local name="$1"

    if ! command -v minikube >/dev/null 2>&1; then
        echo "FATAL: 'minikube' not on PATH." >&2
        return 1
    fi

    echo "==> Creating minikube profile '${name}'"
    minikube start --profile "${name}" \
        --ports="${CDP_PORT_START}-${CDP_PORT_END},${VNC_PORT_START}-${VNC_PORT_END},${NOVNC_PORT_START}-${NOVNC_PORT_END}"
}

#######################################
# Print post-creation next steps.
#######################################
print_next_steps() {
    local name="$1"
    echo
    echo "==> Cluster '${name}' created."
    kubectl config current-context
    kubectl get nodes --no-headers
    echo
    echo "Next steps:"
    echo "  k8s/bin/setup.sh verify"
    echo "  k8s/bin/setup.sh registry"
}

#######################################
# Main entry point.
#######################################
main() {
    cd "${REPO_ROOT}"

    case "${CLUSTER_TOOL}" in
        kind)
            create_kind_cluster "${CLUSTER_NAME}"
            ;;
        minikube)
            create_minikube_cluster "${CLUSTER_NAME}"
            ;;
        *)
            echo "FATAL: CLUSTER_TOOL='${CLUSTER_TOOL}' not supported (try 'kind' or 'minikube')." >&2
            return 1
            ;;
    esac

    print_next_steps "${CLUSTER_NAME}"
}

main "$@"