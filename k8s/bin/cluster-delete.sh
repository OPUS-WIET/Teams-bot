#!/bin/bash
#
# k8s/bin/cluster-delete.sh
#
# Tear down the local test cluster created by cluster-create.sh.
#
# Usage:
#   k8s/bin/cluster-delete.sh                  # name defaults to "teams-test"
#   k8s/bin/cluster-delete.sh my-cluster       # custom name
#   CLUSTER_TOOL=minikube k8s/bin/cluster-delete.sh

set -euo pipefail

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# --- Globals ---
CLUSTER_NAME="${CLUSTER_NAME:-teams-test}"
CLUSTER_TOOL="${CLUSTER_TOOL:-kind}"

#######################################
# Parse command line arguments.
#######################################
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
                exit 0
                ;;
            *)
                CLUSTER_NAME="$1"
                shift
                ;;
        esac
    done
}

#######################################
# Delete a kind cluster.
# Arguments:
#   Cluster name
# Returns:
#   0 on success, non-zero on error
#######################################
delete_kind_cluster() {
    local name="$1"

    if ! command -v kind >/dev/null 2>&1; then
        echo "FATAL: 'kind' not on PATH." >&2
        return 1
    fi

    if ! kind get clusters 2>/dev/null | grep -qx "${name}"; then
        echo "Cluster '${name}' does not exist. Nothing to do."
        return 0
    fi

    echo "==> Deleting kind cluster '${name}'"
    kind delete cluster --name "${name}"
}

#######################################
# Delete a minikube profile.
# Arguments:
#   Profile name
# Returns:
#   0 on success, non-zero on error
#######################################
delete_minikube_cluster() {
    local name="$1"

    if ! command -v minikube >/dev/null 2>&1; then
        echo "FATAL: 'minikube' not on PATH." >&2
        return 1
    fi

    echo "==> Deleting minikube profile '${name}'"
    minikube delete --profile "${name}"
}

#######################################
# Main entry point.
#######################################
main() {
    parse_args "$@"
    cd "${REPO_ROOT}"

    case "${CLUSTER_TOOL}" in
        kind)
            delete_kind_cluster "${CLUSTER_NAME}"
            ;;
        minikube)
            delete_minikube_cluster "${CLUSTER_NAME}"
            ;;
        *)
            echo "FATAL: CLUSTER_TOOL='${CLUSTER_TOOL}' not supported." >&2
            return 1
            ;;
    esac

    echo "==> Done."
}

main "$@"