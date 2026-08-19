#!/usr/bin/env bash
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

cd "$(dirname "$0")/../.."   # repo root

# ---------- tag & registry resolution ----------
TAG="${1:-$(git rev-parse --short HEAD 2>/dev/null || echo latest)}"

# Read REGISTRY from env, then .env.example/.env (KEY=VALUE format),
# then default. We accept either project's .env (already in repo) or
# k8s/.env (created by setup.sh for K8s-only deploys).
resolve_registry() {
    if [[ -n "${REGISTRY:-}" ]]; then
        echo "$REGISTRY"
        return 0
    fi
    local f
    for f in k8s/.env .env; do
        if [[ -f "$f" ]]; then
            local v
            v=$(grep -E '^[[:space:]]*REGISTRY[[:space:]]*=' "$f" \
                | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'" | xargs || true)
            if [[ -n "$v" ]]; then
                echo "$v"
                return 0
            fi
        fi
    done
    # No registry default. Empty REGISTRY = bare image names (works for
    # kind via `kind load docker-image`).
    echo ""
}
REGISTRY=$(resolve_registry)

# Default registry variable (used for tag naming). If REGISTRY is empty,
# use bare image names so the chart's image refs work without a registry.
if [[ -z "$REGISTRY" ]]; then
    AGENT_IMAGE="teams-agent:${TAG}"
    MGMT_IMAGE="teams-management:${TAG}"
else
    AGENT_IMAGE="${REGISTRY}/teams-agent:${TAG}"
    MGMT_IMAGE="${REGISTRY}/teams-management:${TAG}"
fi

# ---------- pre-flight ----------
command -v docker >/dev/null \
    || { echo "FATAL: docker not installed" >&2; exit 1; }

if [[ ! -f Dockerfile ]]; then
    echo "FATAL: Dockerfile not found in $(pwd)" >&2
    exit 1
fi
if [[ ! -f Dockerfile.management ]]; then
    echo "FATAL: Dockerfile.management not found in $(pwd)" >&2
    exit 1
fi

# ---------- build ----------
echo "==> Building ${AGENT_IMAGE}"
docker build -f Dockerfile -t "${AGENT_IMAGE}" .

echo "==> Building ${MGMT_IMAGE}"
docker build -f Dockerfile.management -t "${MGMT_IMAGE}" .

# Also tag with 'latest' when the requested tag is something else (so
# the chart's default `tag: latest` resolves to the same content).
if [[ "$TAG" != "latest" ]]; then
    echo "==> Tagging :latest aliases"
    docker tag "${AGENT_IMAGE}" "${REGISTRY}/teams-agent:latest"
    docker tag "${MGMT_IMAGE}"   "${REGISTRY}/teams-management:latest"
fi

# ---------- push (only if REGISTRY is set) ----------
# The default flow assumes NO external registry — images are loaded
# directly into the local cluster node (kind load / minikube image
# load) below. If REGISTRY is set, we additionally push so the
# cluster can pull from it (multi-node / external-cluster flow).
if [[ -n "$REGISTRY" ]]; then
    echo "==> Pushing to ${REGISTRY}"
    docker push "${AGENT_IMAGE}"
    docker push "${MGMT_IMAGE}"
    if [[ "$TAG" != "latest" ]]; then
        docker push "${REGISTRY}/teams-agent:latest"
        docker push "${REGISTRY}/teams-management:latest"
    fi
else
    echo "==> REGISTRY not set; skipping docker push (using kind load / minikube image load only)"
fi

# ---------- local-cluster shortcuts ----------
# If the user is running kind or minikube locally, pre-load the images
# directly into the node's containerd so they don't need a registry to
# be reachable from inside the cluster. This is a complement to the
# push, not a replacement (a multi-node cluster still needs the
# registry to fetch the image on nodes that didn't already get it via
# `load`).

if command -v kind >/dev/null 2>&1; then
    # `kind load docker-image` defaults to cluster name "kind" if --name
    # is omitted. When multiple clusters exist (or the only one is named
    # something else, e.g. "kind-teams-test"), the default fails. Pick
    # the first cluster we find.
    KIND_CLUSTER=$(kind get clusters 2>/dev/null | head -1 || true)
    if [[ -n "$KIND_CLUSTER" ]]; then
        echo "==> Detected kind cluster '${KIND_CLUSTER}'; running 'kind load docker-image'"
        kind load docker-image --name "$KIND_CLUSTER" "${AGENT_IMAGE}"
        kind load docker-image --name "$KIND_CLUSTER" "${MGMT_IMAGE}"
        if [[ "$TAG" != "latest" ]]; then
            # When no registry, the 'latest' tag has the same simple name.
            if [[ -n "$REGISTRY" ]]; then
                kind load docker-image --name "$KIND_CLUSTER" "${REGISTRY}/teams-agent:latest"
                kind load docker-image --name "$KIND_CLUSTER" "${REGISTRY}/teams-management:latest"
            else
                kind load docker-image --name "$KIND_CLUSTER" "teams-agent:latest"
                kind load docker-image --name "$KIND_CLUSTER" "teams-management:latest"
            fi
        fi
    fi
fi

if command -v minikube >/dev/null 2>&1; then
    if minikube status >/dev/null 2>&1; then
        echo "==> Detected minikube; running 'minikube image load'"
        minikube image load "${AGENT_IMAGE}"
        minikube image load "${MGMT_IMAGE}"
        if [[ "$TAG" != "latest" ]]; then
            if [[ -n "$REGISTRY" ]]; then
                minikube image load "${REGISTRY}/teams-agent:latest"
                minikube image load "${REGISTRY}/teams-management:latest"
            else
                minikube image load "teams-agent:latest"
                minikube image load "teams-management:latest"
            fi
        fi
    fi
fi

# ---------- done ----------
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