#!/bin/bash
#
# k8s/bin/images-load.sh
#
# Build the two Teams-agent images and push them to a registry the
# Kubernetes cluster can pull from.
#
# Registry selection (in order of precedence):
#   1. $REGISTRY env var
#   2. First non-empty line of .env (key=value form: REGISTRY=...)
#   3. .env in the project root
#   4. Default: empty (bare image names — kind-only flow)
#
# Local-cluster shortcuts (auto-detected):
#   * `kind get clusters` finds a cluster -> kind load docker-image
#   * `minikube status` reports healthy       -> minikube image load
# These run AFTER `docker push` so the registry is also populated.
# They are NOT a substitute for `docker push` — clusters that pull via
# the registry (e.g. EKS) still need the push.
#
# Usage:
#   REGISTRY=ghcr.io/me k8s/bin/images-load.sh                # tag = git rev
#   REGISTRY=ghcr.io/me k8s/bin/images-load.sh v0.2.0         # explicit tag
#   REGISTRY=localhost:5000 k8s/bin/images-load.sh latest    # in-cluster registry
#
# No sudo is required — docker commands run as the current user (member
# of the docker group).

set -euo pipefail

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# --- Globals ---
TAG=""
REGISTRY=""
AGENT_IMAGE=""
MGMT_IMAGE=""

#######################################
# Resolve registry from env or .env files.
# Outputs:
#   Registry URL (empty if none)
#######################################
resolve_registry() {
    if [[ -n "${REGISTRY:-}" ]]; then
        echo "${REGISTRY}"
        return 0
    fi

    local f
    for f in k8s/.env .env; do
        if [[ -f "${f}" ]]; then
            local v
            v=$(grep -E '^[[:space:]]*REGISTRY[[:space:]]*=' "${f}" \
                | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'" | xargs || true)
            if [[ -n "${v}" ]]; then
                echo "${v}"
                return 0
            fi
        fi
    done

    # No registry default. Empty = bare image names (works for kind load).
    echo ""
}

#######################################
# Build Docker images.
#######################################
build_images() {
    echo "==> Building ${AGENT_IMAGE}"
    docker build -f Dockerfile -t "${AGENT_IMAGE}" .

    echo "==> Building ${MGMT_IMAGE}"
    docker build -f Dockerfile.management -t "${MGMT_IMAGE}" .

    # Also tag with 'latest' when the requested tag is something else
    if [[ "${TAG}" != "latest" ]]; then
        echo "==> Tagging :latest aliases"
        if [[ -n "${REGISTRY}" ]]; then
            docker tag "${AGENT_IMAGE}" "${REGISTRY}/teams-agent:latest"
            docker tag "${MGMT_IMAGE}" "${REGISTRY}/teams-management:latest"
        else
            docker tag "${AGENT_IMAGE}" "teams-agent:latest"
            docker tag "${MGMT_IMAGE}" "teams-management:latest"
        fi
    fi
}

#######################################
# Push images to registry (if REGISTRY is set).
#######################################
push_images() {
    if [[ -z "${REGISTRY}" ]]; then
        echo "==> REGISTRY not set; skipping docker push (using kind load / minikube image load only)"
        return 0
    fi

    echo "==> Pushing to ${REGISTRY}"
    docker push "${AGENT_IMAGE}"
    docker push "${MGMT_IMAGE}"

    if [[ "${TAG}" != "latest" ]]; then
        docker push "${REGISTRY}/teams-agent:latest"
        docker push "${REGISTRY}/teams-management:latest"
    fi
}

#######################################
# Load images into kind cluster.
#######################################
load_into_kind() {
    if ! command -v kind >/dev/null 2>&1; then
        return 0
    fi

    local kind_cluster
    kind_cluster=$(kind get clusters 2>/dev/null | head -1 || true)
    if [[ -z "${kind_cluster}" ]]; then
        return 0
    fi

    echo "==> Detected kind cluster '${kind_cluster}'; running 'kind load docker-image'"
    kind load docker-image --name "${kind_cluster}" "${AGENT_IMAGE}"
    kind load docker-image --name "${kind_cluster}" "${MGMT_IMAGE}"

    if [[ "${TAG}" != "latest" ]]; then
        if [[ -n "${REGISTRY}" ]]; then
            kind load docker-image --name "${kind_cluster}" "${REGISTRY}/teams-agent:latest"
            kind load docker-image --name "${kind_cluster}" "${REGISTRY}/teams-management:latest"
        else
            kind load docker-image --name "${kind_cluster}" "teams-agent:latest"
            kind load docker-image --name "${kind_cluster}" "teams-management:latest"
        fi
    fi
}

#######################################
# Load images into minikube.
#######################################
load_into_minikube() {
    if ! command -v minikube >/dev/null 2>&1; then
        return 0
    fi

    if ! minikube status >/dev/null 2>&1; then
        return 0
    fi

    echo "==> Detected minikube; running 'minikube image load'"
    minikube image load "${AGENT_IMAGE}"
    minikube image load "${MGMT_IMAGE}"

    if [[ "${TAG}" != "latest" ]]; then
        if [[ -n "${REGISTRY}" ]]; then
            minikube image load "${REGISTRY}/teams-agent:latest"
            minikube image load "${REGISTRY}/teams-management:latest"
        else
            minikube image load "teams-agent:latest"
            minikube image load "teams-management:latest"
        fi
    fi
}

#######################################
# Print completion message.
#######################################
print_completion() {
    cat <<EOF

==> Done.

Images:
  ${AGENT_IMAGE}
  ${MGMT_IMAGE}

Next steps:
  # Default flow (no external registry):
  #   The chart's default image refs are bare 'teams-agent' / 'teams-management',
  #   so you can deploy immediately:
  #     make deploy N=3
  #
  # If you set REGISTRY, pass them on the command line:
  #     helm upgrade --install teams-agent k8s/chart/ \\
  #       --set pairs.image.agent=${REGISTRY}/teams-agent \\
  #       --set pairs.image.management=${REGISTRY}/teams-management \\
  #       --set pairs.image.tag=${TAG}

EOF
}

#######################################
# Main entry point.
#######################################
main() {
    cd "${REPO_ROOT}"

    TAG="${1:-$(git rev-parse --short HEAD 2>/dev/null || echo latest)}"
    REGISTRY=$(resolve_registry)

    if [[ -z "${REGISTRY}" ]]; then
        AGENT_IMAGE="teams-agent:${TAG}"
        MGMT_IMAGE="teams-management:${TAG}"
    else
        AGENT_IMAGE="${REGISTRY}/teams-agent:${TAG}"
        MGMT_IMAGE="${REGISTRY}/teams-management:${TAG}"
    fi

    command -v docker >/dev/null \
        || { echo "FATAL: docker not installed" >&2; return 1; }

    if [[ ! -f Dockerfile ]]; then
        echo "FATAL: Dockerfile not found in $(pwd)" >&2
        return 1
    fi
    if [[ ! -f Dockerfile.management ]]; then
        echo "FATAL: Dockerfile.management not found in $(pwd)" >&2
        return 1
    fi

    build_images
    push_images
    load_into_kind
    load_into_minikube
    print_completion
}

main "$@"