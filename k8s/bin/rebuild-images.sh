#!/bin/bash
#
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

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# --- Globals ---
TAG=""
AGENT_ONLY=0
MGMT_ONLY=0

#######################################
# Parse command line arguments.
# Arguments:
#   Command line args
# Sets:
#   TAG, AGENT_ONLY, MGMT_ONLY
#######################################
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --agent-only)
                AGENT_ONLY=1
                shift
                ;;
            --mgmt-only)
                MGMT_ONLY=1
                shift
                ;;
            -h|--help)
                sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
                exit 0
                ;;
            *)
                TAG="$1"
                shift
                ;;
        esac
    done
    TAG="${TAG:-$(git rev-parse --short HEAD 2>/dev/null || echo latest)}"
}

#######################################
# Build the teams-agent image.
# Arguments:
#   Image tag
# Returns:
#   0 on success, non-zero on error
#######################################
build_agent() {
    local tag="$1"

    echo "==> Building teams-agent:${tag}"
    docker build -f Dockerfile -t "teams-agent:${tag}" .
    docker tag "teams-agent:${tag}" "teams-agent:latest"
}

#######################################
# Build the teams-management image.
# Arguments:
#   Image tag
# Returns:
#   0 on success, non-zero on error
#######################################
build_mgmt() {
    local tag="$1"

    if [[ ! -f Dockerfile.management ]]; then
        echo "SKIP: Dockerfile.management not found; skipping teams-management" >&2
        return 0
    fi

    echo "==> Building teams-management:${tag}"
    docker build -f Dockerfile.management -t "teams-management:${tag}" .
    docker tag "teams-management:${tag}" "teams-management:latest"
}

#######################################
# Print completion message.
# Arguments:
#   Image tag
#######################################
print_completion() {
    local tag="$1"
    cat <<EOF

==> Done.

Images refreshed:
  teams-agent:latest        (= teams-agent:${tag})
  teams-management:latest   (= teams-management:${tag})

If you use Strategy B (in-cluster registry), re-push next:
  k8s/bin/setup.sh load     # build + push + kind-load
Or just re-push:
  REGISTRY=localhost:5000 k8s/bin/setup.sh load

If you use docker-compose, the new :latest tag is already picked up:
  docker compose up -d --force-recreate
EOF
}

#######################################
# Main entry point.
#######################################
main() {
    parse_args "$@"
    cd "${REPO_ROOT}"

    command -v docker >/dev/null \
        || { echo "FATAL: docker not installed" >&2; return 1; }

    if [[ ! -f Dockerfile ]]; then
        echo "FATAL: Dockerfile not found in $(pwd)" >&2
        return 1
    fi

    if [[ $AGENT_ONLY -eq 1 ]]; then
        build_agent "${TAG}"
    elif [[ $MGMT_ONLY -eq 1 ]]; then
        build_mgmt "${TAG}"
    else
        build_agent "${TAG}"
        build_mgmt "${TAG}"
    fi

    print_completion "${TAG}"
}

main "$@"