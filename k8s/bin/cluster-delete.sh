#!/usr/bin/env bash
# k8s/bin/cluster-delete.sh
#
# Tear down the local test cluster created by cluster-create.sh.
#
# Usage:
#   k8s/bin/cluster-delete.sh                  # name defaults to "teams-test"
#   k8s/bin/cluster-delete.sh my-cluster       # custom name
#   CLUSTER_TOOL=minikube k8s/bin/cluster-delete.sh

set -euo pipefail
cd "$(dirname "$0")/../.."

CLUSTER_NAME="${1:-${CLUSTER_NAME:-teams-test}}"
CLUSTER_TOOL="${CLUSTER_TOOL:-kind}"

case "$CLUSTER_TOOL" in
    kind)
        if ! command -v kind >/dev/null 2>&1; then
            echo "FATAL: 'kind' not on PATH." >&2
            exit 1
        fi
        if ! kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
            echo "Cluster '${CLUSTER_NAME}' does not exist. Nothing to do."
            exit 0
        fi
        echo "==> Deleting kind cluster '${CLUSTER_NAME}'"
        kind delete cluster --name "${CLUSTER_NAME}"
        ;;
    minikube)
        if ! command -v minikube >/dev/null 2>&1; then
            echo "FATAL: 'minikube' not on PATH." >&2
            exit 1
        fi
        echo "==> Deleting minikube profile '${CLUSTER_NAME}'"
        minikube delete --profile "${CLUSTER_NAME}"
        ;;
    *)
        echo "FATAL: CLUSTER_TOOL='${CLUSTER_TOOL}' not supported in this script." >&2
        exit 1
        ;;
esac

echo "==> Done."