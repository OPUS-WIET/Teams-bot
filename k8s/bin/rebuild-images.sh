#!/usr/bin/env bash
# k8s/bin/rebuild-images.sh
#
# Rebuild the two Teams-agent Docker images after source changes
# (Dockerfile, entrypoint.sh, tools/, etc.).
#
# This is faster than `images-load.sh` because it:
#   * does NOT re-push to the registry (the caller does that with
#     `setup.sh load` if needed)
#   * does NOT auto-load into kind/minikube (the caller does that)
#
# It DOES:
#   * `docker build` both images with the requested tag
#   * `docker tag` the new images as :latest (the default for both
#     docker-compose and the Helm chart's image.tag)
#
# Usage:
#   k8s/bin/rebuild-images.sh                # tag = git rev or 'latest'
#   k8s/bin/rebuild-images.sh v0.2.0         # explicit tag
#   k8s/bin/rebuild-images.sh --agent-only   # skip management image
#   k8s/bin/rebuild-images.sh --mgmt-only    # skip agent image
#
# No sudo is required.

set -euo pipefail
cd "$(dirname "$0")/../.."

TAG=""
AGENT_ONLY=0
MGMT_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --agent-only) AGENT_ONLY=1 ;;
        --mgmt-only)  MGMT_ONLY=1 ;;
        -h|--help)
            sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            TAG="$arg"
            ;;
    esac
done
TAG="${TAG:-$(git rev-parse --short HEAD 2>/dev/null || echo latest)}"

command -v docker >/dev/null \
    || { echo "FATAL: docker not installed" >&2; exit 1; }

if [[ ! -f Dockerfile ]]; then
    echo "FATAL: Dockerfile not found in $(pwd)" >&2
    exit 1
fi

build_agent() {
    echo "==> Building teams-agent:${TAG}"
    docker build -f Dockerfile -t "teams-agent:${TAG}" .
    docker tag "teams-agent:${TAG}" "teams-agent:latest"
}

build_mgmt() {
    if [[ ! -f Dockerfile.management ]]; then
        echo "SKIP: Dockerfile.management not found; skipping teams-management" >&2
        return 0
    fi
    echo "==> Building teams-management:${TAG}"
    docker build -f Dockerfile.management -t "teams-management:${TAG}" .
    docker tag "teams-management:${TAG}" "teams-management:latest"
}

if [[ $AGENT_ONLY -eq 1 ]]; then
    build_agent
elif [[ $MGMT_ONLY -eq 1 ]]; then
    build_mgmt
else
    build_agent
    build_mgmt
fi

cat <<EOF

==> Done.

Images refreshed:
  teams-agent:latest        (= teams-agent:${TAG})
  teams-management:latest   (= teams-management:${TAG})

If you use Strategy B (in-cluster registry), re-push next:
  k8s/bin/setup.sh load     # build + push + kind-load
Or just re-push:
  REGISTRY=localhost:5000 k8s/bin/setup.sh load

If you use docker-compose, the new :latest tag is already picked up:
  docker compose up -d --force-recreate
EOF