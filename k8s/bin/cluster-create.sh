#!/usr/bin/env bash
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
cd "$(dirname "$0")/../.."   # repo root

CLUSTER_NAME="${1:-${CLUSTER_NAME:-teams-test}}"
CLUSTER_TOOL="${CLUSTER_TOOL:-kind}"

case "$CLUSTER_TOOL" in
    kind)
        if ! command -v kind >/dev/null 2>&1; then
            echo "FATAL: 'kind' not on PATH. Install with:" >&2
            echo "  webi kind                  # user-local, no sudo" >&2
            echo "  curl ... /usr/local/bin/   # system-wide, needs sudo" >&2
            exit 1
        fi
        if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
            echo "Cluster '${CLUSTER_NAME}' already exists. Use 'cluster-delete.sh' first if you want to recreate."
            exit 0
        fi

        echo "==> Creating kind cluster '${CLUSTER_NAME}' (single-node)"
        # Port mappings cover the full per-pair NodePort range from
        # Phase P3. The chart uses:
        #   CDP   : 30200 + idx  (30200..30299 for 100 pairs)
        #   VNC   : 30500 + idx  (30500..30599)
        #   noVNC : 30800 + idx  (30800..30899)
        # We map every port in the range so the chart's max replicas
        # (100) Just Works without recreating the cluster.
        kinds_yaml="kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:"
        for p in $(seq 30200 30299) $(seq 30500 30599) $(seq 30800 30899); do
            kinds_yaml+="
      - containerPort: ${p}
        hostPort: ${p}
        protocol: TCP"
        done
        echo "${kinds_yaml}" | kind create cluster --name "${CLUSTER_NAME}" --config=-
        ;;
    minikube)
        if ! command -v minikube >/dev/null 2>&1; then
            echo "FATAL: 'minikube' not on PATH." >&2
            exit 1
        fi
        echo "==> Creating minikube profile '${CLUSTER_NAME}'"
        minikube start --profile "${CLUSTER_NAME}" --ports=30200-30299,30500-30599,30800-30899
        ;;
    *)
        echo "FATAL: CLUSTER_TOOL='${CLUSTER_TOOL}' not supported in this script (try 'kind' or 'minikube')." >&2
        exit 1
        ;;
esac

echo
echo "==> Cluster '${CLUSTER_NAME}' created."
kubectl config current-context
kubectl get nodes --no-headers
echo
echo "Next steps:"
echo "  k8s/bin/setup.sh verify"
echo "  k8s/bin/setup.sh registry"