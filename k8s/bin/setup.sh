#!/usr/bin/env bash
# k8s/bin/setup.sh — Phase P0 orchestrator.
#
# One entry point that wraps everything Phase P0 of the K8s
# implementation plan calls for:
#   - cluster prerequisites check
#   - in-cluster registry deployment (Strategy B)
#   - image build & push
#
# Subcommands:
#   create        Create a local test cluster (kind by default)
#   delete        Tear down the local test cluster
#   verify        Run the cluster prerequisite checks (P0.1)
#   registry      Deploy the in-cluster registry:2 (P0.2 Strategy B)
#   registry-down Tear down the in-cluster registry (data PVC preserved)
#   load          Build and push both images (P0.3)
#   rebuild       Rebuild Docker images locally without pushing (P1 helper)
#   install       helm install the chart (Phase P2)
#   upgrade       helm upgrade (Phase P2; pairs.replicas etc.)
#   uninstall     helm uninstall (Phase P2)
#   template      helm template (render the chart without installing)
#   lint          helm lint (validate the chart)
#   connect       Print per-pair URLs / port-forward (Phase P3)
#   creds-seed    Render --set creds.perPair=... from k8s/.env.creds (P6)
#   test          Run smoke + pcap-check against the deployed cluster (P7)
#   all           verify + load (no registry required by default)
#   status        Print what's currently deployed
#   help          This message
#
# Usage examples (no external registry required):
#   k8s/bin/setup.sh create                    # create a kind cluster named teams-test
#   k8s/bin/setup.sh verify
#   k8s/bin/setup.sh load                      # build + kind load (no registry needed)
#   k8s/bin/setup.sh install N=3               # deploy 3 pairs (no registry needed)
#   k8s/bin/setup.sh upgrade N=5               # scale to 5 pairs
#   k8s/bin/setup.sh status
#   k8s/bin/setup.sh delete                    # tear down the test cluster
#
# With an external registry (optional):
#   k8s/bin/setup.sh registry                  # deploy in-cluster registry:2
#   kubectl -n registry port-forward svc/registry 5000:5000 &
#   REGISTRY=localhost:5000 k8s/bin/setup.sh load
#   REGISTRY=localhost:5000 k8s/bin/setup.sh install N=5
#   REGISTRY=ghcr.io/myorg k8s/bin/setup.sh install N=5      # any external registry
#
# Conventions:
#   * No sudo is needed for any subcommand.
#   * Idempotent: re-running `verify` or `registry` is safe.

set -euo pipefail
cd "$(dirname "$0")/../.."   # repo root

cmd="${1:-help}"
shift || true

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
K8S_DIR="$(cd "${BIN_DIR}/.." && pwd)"
CHART_DIR="${K8S_DIR}/chart"

# Subcommand implementations --------------------------------------------------

cmd_verify() {
    "${BIN_DIR}/cluster-verify.sh" "$@"
}

cmd_registry() {
    echo "==> Applying k8s/bootstrap/registry.yaml"
    kubectl apply -f "${K8S_DIR}/bootstrap/registry.yaml"

    echo "==> Waiting for registry Deployment to be Available (timeout 120s)"
    if kubectl -n registry wait --for=condition=Available \
            deploy/registry --timeout=120s; then
        echo "==> registry is up."
    else
        echo "ERROR: registry Deployment did not become Available in 120s." >&2
        echo "       Run: kubectl -n registry describe deploy/registry" >&2
        echo "            kubectl -n registry get events --sort-by=.lastTimestamp" >&2
        return 1
    fi

    cat <<'EOF'

Next:
  # Port-forward the registry to localhost:5000 so you can `docker push` to it:
  kubectl -n registry port-forward svc/registry 5000:5000 &

  # Then build & push with this registry:
  REGISTRY=localhost:5000 k8s/bin/setup.sh load

  # Inside the cluster, the registry is reachable as
  #   registry.registry.svc.cluster.local:5000
  # (used automatically when pods reference images as
  #   <REGISTRY>/teams-agent:<tag> with REGISTRY=registry.registry.svc:5000)
EOF
}

cmd_registry_down() {
    echo "==> Deleting registry resources (PVC is preserved)"
    kubectl delete -f "${K8S_DIR}/bootstrap/registry.yaml" --ignore-not-found
    echo
    echo "The registry-data PVC was NOT deleted (it contains your images)."
    echo "To remove it:  kubectl delete pvc -n registry registry-data"
}

cmd_load() {
    "${BIN_DIR}/images-load.sh" "$@"
}

cmd_creds_seed() {
    # Read k8s/.env.creds and emit a `--set creds.perPair=[...]` flag
    # that the chart understands. Print (don't apply) so the caller
    # can pipe it into helm install / upgrade.
    local creds_file="${1:-k8s/.env.creds}"
    if [[ ! -f "$creds_file" ]]; then
        echo "ERROR: $creds_file not found." >&2
        echo "       Copy k8s/.env.creds.example to $creds_file and fill it in." >&2
        return 1
    fi

    # Parse PAIR_<N>_<FIELD>=<value> lines.
    local -A pairs
    local max_idx=0
    while IFS='=' read -r key value; do
        # Strip comments and blanks.
        [[ "$key" =~ ^#.*$ || -z "$key" ]] && continue
        if [[ "$key" =~ ^PAIR_([0-9]+)_(EMAIL|PASSWORD|OPENAI_API_KEY)$ ]]; then
            local idx="${BASH_REMATCH[1]}"
            local field="${BASH_REMATCH[2]}"
            pairs["${idx}:${field}"]="$value"
            if [[ "$idx" -gt "$max_idx" ]]; then
                max_idx=$idx
            fi
        fi
    done < "$creds_file"

    if [[ "${#pairs[@]}" -eq 0 ]]; then
        echo "ERROR: no PAIR_<N>_* entries found in $creds_file" >&2
        return 1
    fi

    # Build the perPair array as proper JSON. Use jq if available;
    # otherwise build it by hand. We emit --set-json because helm's
    # --set parser can't handle JSON commas in values.
    local json=""
    if command -v jq >/dev/null 2>&1; then
        # Build a JSON array via jq for safety.
        local entries=""
        for ((i=0; i<=max_idx; i++)); do
            local email="${pairs[${i}:EMAIL]:-}"
            local password="${pairs[${i}:PASSWORD]:-}"
            local openai_key="${pairs[${i}:OPENAI_API_KEY]:-}"
            entries+="$(jq -nc \
                --arg email "$email" \
                --arg password "$password" \
                --arg openaiApiKey "$openai_key" \
                '{email:$email,password:$password,openaiApiKey:$openaiApiKey}
                 | with_entries(select(.value != ""))')"
            [[ $i -lt $max_idx ]] && entries+=","
        done
        json="[$entries]"
    else
        # Hand-rolled JSON. Handles embedded double quotes by escaping.
        json="["
        for ((i=0; i<=max_idx; i++)); do
            local email="${pairs[${i}:EMAIL]:-}"
            local password="${pairs[${i}:PASSWORD]:-}"
            local openai_key="${pairs[${i}:OPENAI_API_KEY]:-}"
            [[ $i -gt 0 ]] && json+=","
            json+="{"
            local first=1
            if [[ -n "$email" ]]; then
                json+="\"email\":\"$(printf '%s' "$email" | sed 's/\\/\\\\/g; s/"/\\"/g')\""
                first=0
            fi
            if [[ -n "$password" ]]; then
                [[ $first -eq 0 ]] && json+=","
                json+="\"password\":\"$(printf '%s' "$password" | sed 's/\\/\\\\/g; s/"/\\"/g')\""
                first=0
            fi
            if [[ -n "$openai_key" ]]; then
                [[ $first -eq 0 ]] && json+=","
                json+="\"openaiApiKey\":\"$(printf '%s' "$openai_key" | sed 's/\\/\\\\/g; s/"/\\"/g')\""
                first=0
            fi
            [[ $first -eq 1 ]] && json+="\"\":\"\""
            json+="}"
        done
        json+="]"
    fi

    echo "--set-json creds.perPair=${json}"
}

cmd_helm() {
    local action="$1"; shift || true

    # N=5 → --set pairs.replicas=5 (matches Makefile convention)
    local pairs_replicas=""
    if [[ "${1:-}" =~ ^N=([0-9]+)$ ]]; then
        pairs_replicas="${BASH_REMATCH[1]}"
        shift
    fi

    # Determine image refs from REGISTRY env / k8s/.env.
    local registry="${REGISTRY:-}"
    if [[ -z "$registry" && -f k8s/.env ]]; then
        registry=$(grep -E '^[[:space:]]*REGISTRY[[:space:]]*=' k8s/.env | head -1 \
            | cut -d= -f2- | tr -d '"' | tr -d "'" | xargs || true)
    fi
    if [[ -z "$registry" ]]; then
        # Empty registry is fine for kind-based local testing where the
        # chart uses bare image names (e.g. teams-agent:latest) and the
        # kind node has them loaded via `kind load docker-image`.
        # Render with no registry prefix.
        registry=""
    fi

    # Auto-detect kind clusters (providerID starts with "kind://")
    # and default pullPolicy to Never. The kind kubelet can't reach
    # the in-cluster registry (it uses the host's Docker resolver,
    # not CoreDNS). Workaround: 'kind load docker-image' puts images
    # in the kind-node's containerd; Never tells the kubelet to skip
    # the registry HEAD that would otherwise fail.
    # Users can still pass PULL_POLICY=IfNotPresent to opt out.
    if [[ "${PULL_POLICY:-auto}" == "auto" ]]; then
        local provider
        provider=$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null || true)
        if [[ "$provider" == kind://* ]]; then
            PULL_POLICY=Never
        else
            PULL_POLICY=IfNotPresent
        fi
        helm_args+=(--set "pairs.image.pullPolicy=${PULL_POLICY}")
        echo "==> Auto-detected cluster provider: ${provider:-unknown}; using pullPolicy=${PULL_POLICY}" >&2
    fi

    # Default to "latest" so the chart's image reference matches what
    # `images-load.sh` pushes to the registry (and what `kind load
    # docker-image` puts in the kind node's containerd). Override
    # with TAG=v0.2.0 etc. for release-tagged deployments.
    local tag="${TAG:-latest}"
    local ns="${TEAMS_NAMESPACE:-teams-agent}"

    local helm_args=(
        --namespace "$ns"
        --set "pairs.image.agent=${registry:+${registry}/}teams-agent"
        --set "pairs.image.management=${registry:+${registry}/}teams-management"
        --set "pairs.image.tag=${tag}"
    )
    if [[ -n "$pairs_replicas" ]]; then
        helm_args+=(--set "pairs.replicas=${pairs_replicas}")
    fi

    case "$action" in
        install)
            helm_args+=(--create-namespace)
            # Auto-include per-pair creds if k8s/.env.creds exists
            if [[ -f k8s/.env.creds ]]; then
                echo "==> Found k8s/.env.creds; including creds.perPair"
                helm_args+=($(cmd_creds_seed k8s/.env.creds))
            fi
            echo "==> helm install teams-agent ${CHART_DIR} ${helm_args[*]}"
            if ! helm install teams-agent "${CHART_DIR}" "${helm_args[@]}" "$@"; then
                return 1
            fi

            # Label the namespace so the agent container's NET_ADMIN
            # capability is admitted by PodSecurityAdmission. The chart
            # doesn't create the Namespace object itself (to avoid
            # racing with --create-namespace), so we apply the labels
            # post-install. helm --create-namespace is async, so we may
            # need to wait for the namespace to actually appear.
            echo "==> Labeling namespace '$ns' for PodSecurityAdmission (privileged)"
            for _ in $(seq 1 10); do
                if kubectl get namespace "$ns" >/dev/null 2>&1; then
                    kubectl label namespace "$ns" \
                        pod-security.kubernetes.io/enforce=privileged \
                        pod-security.kubernetes.io/audit=privileged \
                        pod-security.kubernetes.io/warn=privileged \
                        --overwrite 2>&1 && break
                fi
                sleep 1
            done
            ;;
        upgrade)
            # Auto-include per-pair creds if k8s/.env.creds exists
            if [[ -f k8s/.env.creds ]]; then
                echo "==> Found k8s/.env.creds; including creds.perPair"
                helm_args+=($(cmd_creds_seed k8s/.env.creds))
            fi
            echo "==> helm upgrade teams-agent ${CHART_DIR} ${helm_args[*]}"
            helm upgrade teams-agent "${CHART_DIR}" "${helm_args[@]}" "$@"
            ;;
        uninstall)
            echo "==> helm uninstall teams-agent -n $ns"
            helm uninstall teams-agent -n "$ns" "$@"
            ;;
        template)
            helm template teams-agent "${CHART_DIR}" "${helm_args[@]}" "$@"
            ;;
        lint)
            helm lint "${CHART_DIR}" "$@"
            ;;
    esac
}

cmd_all() {
    cmd_verify "${QUIET:+--quiet}"
    echo
    cmd_load "$@"
}

cmd_status() {
    # Suppress kubectl's connection-refused noise when no cluster is set up.
    local kc="kubectl --request-timeout=2s"
    echo "=== Cluster context ==="
    $kc config current-context 2>/dev/null || echo "  (no context configured; run 'kubectl config use-context <name>')"
    if $kc cluster-info >/dev/null 2>&1; then
        $kc cluster-info 2>&1 | head -3 | sed 's/^/  /'
    else
        echo "  (cluster unreachable)"
    fi
    echo

    echo "=== Nodes ==="
    if $kc get nodes >/dev/null 2>&1; then
        $kc get nodes --no-headers 2>/dev/null \
            | awk '{printf "  %-40s %-7s %s\n", $1, $2, $NF}'
    else
        echo "  (no nodes reachable)"
    fi
    echo

    echo "=== StorageClasses ==="
    if $kc get storageclass >/dev/null 2>&1; then
        local sc
        sc=$($kc get storageclass --no-headers 2>/dev/null \
            | awk '{
                is_default="";
                for (i=1;i<=NF;i++) if ($i ~ /true/) is_default=" (default)";
                printf "  %-30s%s\n", $1, is_default;
            }')
        if [[ -z "$sc" ]]; then
            echo "  (none installed)"
        else
            echo "$sc"
        fi
    else
        echo "  (no StorageClasses reachable)"
    fi
    echo

    echo "=== In-cluster registry (if Strategy B is in use) ==="
    if $kc get ns registry >/dev/null 2>&1; then
        $kc -n registry get deploy,svc,pod --no-headers 2>/dev/null \
            | awk '{printf "  %-30s %-20s %s\n", $1, $2, $4}'
    else
        echo "  (not deployed; run 'k8s/bin/setup.sh registry' to deploy)"
    fi
    echo

    echo "=== Registry config (k8s/.env or project .env) ==="
    local r=""
    if [[ -n "${REGISTRY:-}" ]]; then
        r="$REGISTRY"
    elif [[ -f k8s/.env ]]; then
        r=$(grep -E '^[[:space:]]*REGISTRY[[:space:]]*=' k8s/.env | head -1 \
            | cut -d= -f2- | tr -d '"' | tr -d "'" | xargs || true)
    fi
    if [[ -n "$r" ]]; then
        echo "  REGISTRY=$r"
    else
        echo "  REGISTRY not set (no external registry; using bare image tags via kind load)"
    fi
}

cmd_help() {
    sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

case "$cmd" in
    create)        "${BIN_DIR}/cluster-create.sh" "$@" ;;
    delete)        "${BIN_DIR}/cluster-delete.sh" "$@" ;;
    verify)        cmd_verify "$@" ;;
    registry)      cmd_registry "$@" ;;
    registry-down) cmd_registry_down "$@" ;;
    load)          cmd_load "$@" ;;
    rebuild)       "${BIN_DIR}/rebuild-images.sh" "$@" ;;
    install|upgrade|uninstall|template|lint)
                  cmd_helm "$cmd" "$@" ;;
    connect)       "${BIN_DIR}/connect.sh" "$@" ;;
    creds-seed)    cmd_creds_seed "$@" ;;
    test)          "${BIN_DIR}/../tests/smoke.sh" "$@"
                  echo
                  "${BIN_DIR}/../tests/pcap-check.sh" "$@"
                  ;;
    all)           cmd_all "$@" ;;
    status)        cmd_status "$@" ;;
    help|--help|-h|"") cmd_help ;;
    *)
        echo "Unknown subcommand: $cmd" >&2
        cmd_help >&2
        exit 1
        ;;
esac