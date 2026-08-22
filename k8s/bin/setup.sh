#!/bin/bash
#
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

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
readonly BIN_DIR="${SCRIPT_DIR}"
readonly K8S_DIR="$(cd "${BIN_DIR}/.." && pwd)"
readonly CHART_DIR="${K8S_DIR}/chart"

# --- Globals ---
cmd="${1:-help}"

#######################################
# Print usage and exit.
#######################################
print_usage() {
    sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

#######################################
# Resolve registry from env or k8s/.env.
# Outputs:
#   Registry URL (empty if none)
#######################################
resolve_registry() {
    local registry="${REGISTRY:-}"

    if [[ -z "${registry}" && -f k8s/.env ]]; then
        registry=$(grep -E '^[[:space:]]*REGISTRY[[:space:]]*=' k8s/.env | head -1 \
            | cut -d= -f2- | tr -d '"' | tr -d "'" | xargs || true)
    fi

    echo "${registry}"
}

#######################################
# Build helm arguments common to install/upgrade.
# Arguments:
#   action (install|upgrade)
# Outputs:
#   Helm arguments array (printed, one per line)
#######################################
build_helm_args() {
    local action="$1"
    local pairs_replicas=""
    local tag="${TAG:-latest}"
    local ns="${TEAMS_NAMESPACE:-teams-agent}"
    local registry
    registry=$(resolve_registry)

    # Handle N=X argument
    if [[ "${1:-}" =~ ^N=([0-9]+)$ ]]; then
        pairs_replicas="${BASH_REMATCH[1]}"
        shift
    fi

    # Auto-detect kind cluster for pullPolicy
    local pull_policy="${PULL_POLICY:-auto}"
    if [[ "${pull_policy}" == "auto" ]]; then
        local provider
        provider=$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null || true)
        if [[ "${provider}" == kind://* ]]; then
            pull_policy=Never
        else
            pull_policy=IfNotPresent
        fi
        echo "==> Auto-detected cluster provider: ${provider:-unknown}; using pullPolicy=${pull_policy}" >&2
    fi

    local helm_args=(
        --namespace "${ns}"
        --set "pairs.image.agent=${registry:+${registry}/}teams-agent"
        --set "pairs.image.management=${registry:+${registry}/}teams-management"
        --set "pairs.image.tag=${tag}"
        --set "pairs.image.pullPolicy=${pull_policy}"
    )

    if [[ -n "${pairs_replicas}" ]]; then
        helm_args+=(--set "pairs.replicas=${pairs_replicas}")
    fi

    # Auto-include per-pair creds if k8s/.env.creds exists
    if [[ -f k8s/.env.creds ]]; then
        echo "==> Found k8s/.env.creds; including creds.perPair" >&2
        local creds_arg
        creds_arg=$(cmd_creds_seed k8s/.env.creds)
        helm_args+=("${creds_arg}")
    fi

    printf '%s\n' "${helm_args[@]}"
}

#######################################
# Label namespace for PodSecurityAdmission (privileged).
# Arguments:
#   Namespace name
#######################################
label_namespace_for_psa() {
    local ns="$1"

    echo "==> Labeling namespace '${ns}' for PodSecurityAdmission (privileged)" >&2
    local i
    for i in $(seq 1 10); do
        if kubectl get namespace "${ns}" >/dev/null 2>&1; then
            kubectl label namespace "${ns}" \
                pod-security.kubernetes.io/enforce=privileged \
                pod-security.kubernetes.io/audit=privileged \
                pod-security.kubernetes.io/warn=privileged \
                --overwrite 2>&1 && break
        fi
        sleep 1
    done
}

#######################################
# cmd_verify: Run cluster verification.
#######################################
cmd_verify() {
    "${BIN_DIR}/cluster-verify.sh" "$@"
}

#######################################
# cmd_registry: Deploy in-cluster registry.
#######################################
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

#######################################
# cmd_registry_down: Tear down in-cluster registry.
#######################################
cmd_registry_down() {
    echo "==> Deleting registry resources (PVC is preserved)"
    kubectl delete -f "${K8S_DIR}/bootstrap/registry.yaml" --ignore-not-found
    echo
    echo "The registry-data PVC was NOT deleted (it contains your images)."
    echo "To remove it:  kubectl delete pvc -n registry registry-data"
}

#######################################
# cmd_load: Build and push images.
#######################################
cmd_load() {
    "${BIN_DIR}/images-load.sh" "$@"
}

#######################################
# cmd_creds_seed: Render creds.perPair JSON from k8s/.env.creds.
# Arguments:
#   Credentials file path (default: k8s/.env.creds)
# Outputs:
#   --set-json argument for helm
#######################################
cmd_creds_seed() {
    local creds_file="${1:-k8s/.env.creds}"

    if [[ ! -f "${creds_file}" ]]; then
        echo "ERROR: ${creds_file} not found." >&2
        echo "       Copy k8s/.env.creds.example to ${creds_file} and fill it in." >&2
        return 1
    fi

    # Parse PAIR_<N>_<FIELD>=<value> lines
    declare -A pairs
    local max_idx=0
    local key value

    while IFS='=' read -r key value; do
        [[ "${key}" =~ ^#.*$ || -z "${key}" ]] && continue
        if [[ "${key}" =~ ^PAIR_([0-9]+)_(EMAIL|PASSWORD|OPENAI_API_KEY)$ ]]; then
            local idx="${BASH_REMATCH[1]}"
            local field="${BASH_REMATCH[2]}"
            pairs["${idx}:${field}"]="${value}"
            if [[ "${idx}" -gt "${max_idx}" ]]; then
                max_idx=${idx}
            fi
        fi
    done < "${creds_file}"

    if [[ ${#pairs[@]} -eq 0 ]]; then
        echo "ERROR: no PAIR_<N>_* entries found in ${creds_file}" >&2
        return 1
    fi

    local json=""
    if command -v jq >/dev/null 2>&1; then
        local entries=""
        local i
        for ((i = 0; i <= max_idx; i++)); do
            local email="${pairs[${i}:EMAIL]:-}"
            local password="${pairs[${i}:PASSWORD]:-}"
            local openai_key="${pairs[${i}:OPENAI_API_KEY]:-}"
            entries+="$(jq -nc \
                --arg email "${email}" \
                --arg password "${password}" \
                --arg openaiApiKey "${openai_key}" \
                '{email:$email,password:$password,openaiApiKey:$openaiApiKey}
                 | with_entries(select(.value != ""))')"
            [[ ${i} -lt ${max_idx} ]] && entries+=","
        done
        json="[${entries}]"
    else
        # Hand-rolled JSON
        json="["
        local i
        for ((i = 0; i <= max_idx; i++)); do
            local email="${pairs[${i}:EMAIL]:-}"
            local password="${pairs[${i}:PASSWORD]:-}"
            local openai_key="${pairs[${i}:OPENAI_API_KEY]:-}"
            [[ ${i} -gt 0 ]] && json+=","
            json+="{"
            local first=1
            if [[ -n "${email}" ]]; then
                json+="\"email\":\"$(printf '%s' "${email}" | sed 's/\\/\\\\/g; s/"/\\"/g')\""
                first=0
            fi
            if [[ -n "${password}" ]]; then
                [[ ${first} -eq 0 ]] && json+=","
                json+="\"password\":\"$(printf '%s' "${password}" | sed 's/\\/\\\\/g; s/"/\\"/g')\""
                first=0
            fi
            if [[ -n "${openai_key}" ]]; then
                [[ ${first} -eq 0 ]] && json+=","
                json+="\"openaiApiKey\":\"$(printf '%s' "${openai_key}" | sed 's/\\/\\\\/g; s/"/\\"/g')\""
                first=0
            fi
            [[ ${first} -eq 1 ]] && json+="\"\":\"\""
            json+="}"
        done
        json+="]"
    fi

    echo "--set-json creds.perPair=${json}"
}

#######################################
# cmd_helm_install: Install the Helm chart.
#######################################
cmd_helm_install() {
    shift # consume 'install'
    local helm_args
    mapfile -t helm_args < <(build_helm_args "$@")

    echo "==> helm install teams-agent ${CHART_DIR} ${helm_args[*]}" >&2
    if ! helm install teams-agent "${CHART_DIR}" "${helm_args[@]}" "$@"; then
        return 1
    fi

    local ns="${TEAMS_NAMESPACE:-teams-agent}"
    label_namespace_for_psa "${ns}"
}

#######################################
# cmd_helm_upgrade: Upgrade the Helm chart.
#######################################
cmd_helm_upgrade() {
    shift # consume 'upgrade'
    local helm_args
    mapfile -t helm_args < <(build_helm_args "$@")

    echo "==> helm upgrade teams-agent ${CHART_DIR} ${helm_args[*]}" >&2
    helm upgrade teams-agent "${CHART_DIR}" "${helm_args[@]}" "$@"
}

#######################################
# cmd_helm_uninstall: Uninstall the Helm chart.
#######################################
cmd_helm_uninstall() {
    local ns="${TEAMS_NAMESPACE:-teams-agent}"
    echo "==> helm uninstall teams-agent -n ${ns}" >&2
    helm uninstall teams-agent -n "${ns}" "$@"
}

#######################################
# cmd_helm_template: Template the Helm chart.
#######################################
cmd_helm_template() {
    shift # consume 'template'
    local helm_args
    mapfile -t helm_args < <(build_helm_args "$@")

    helm template teams-agent "${CHART_DIR}" "${helm_args[@]}" "$@"
}

#######################################
# cmd_helm_lint: Lint the Helm chart.
#######################################
cmd_helm_lint() {
    shift # consume 'lint'
    helm lint "${CHART_DIR}" "$@"
}

#######################################
# cmd_all: Run verify + load.
#######################################
cmd_all() {
    cmd_verify "${QUIET:+--quiet}"
    echo
    cmd_load "$@"
}

#######################################
# cmd_status: Print deployment status.
#######################################
cmd_status() {
    local kc="kubectl --request-timeout=2s"

    echo "=== Cluster context ==="
    ${kc} config current-context 2>/dev/null || echo "  (no context configured; run 'kubectl config use-context <name>')"
    if ${kc} cluster-info >/dev/null 2>&1; then
        ${kc} cluster-info 2>&1 | head -3 | sed 's/^/  /'
    else
        echo "  (cluster unreachable)"
    fi
    echo

    echo "=== Nodes ==="
    if ${kc} get nodes >/dev/null 2>&1; then
        ${kc} get nodes --no-headers 2>/dev/null \
            | awk '{printf "  %-40s %-7s %s\n", $1, $2, $NF}'
    else
        echo "  (no nodes reachable)"
    fi
    echo

    echo "=== StorageClasses ==="
    if ${kc} get storageclass >/dev/null 2>&1; then
        local sc
        sc=$(${kc} get storageclass --no-headers 2>/dev/null \
            | awk '{
                is_default="";
                for (i=1;i<=NF;i++) if ($i ~ /true/) is_default=" (default)";
                printf "  %-30s%s\n", $1, is_default;
            }')
        if [[ -z "${sc}" ]]; then
            echo "  (none installed)"
        else
            echo "${sc}"
        fi
    else
        echo "  (no StorageClasses reachable)"
    fi
    echo

    echo "=== In-cluster registry (if Strategy B is in use) ==="
    if ${kc} get ns registry >/dev/null 2>&1; then
        ${kc} -n registry get deploy,svc,pod --no-headers 2>/dev/null \
            | awk '{printf "  %-30s %-20s %s\n", $1, $2, $4}'
    else
        echo "  (not deployed; run 'k8s/bin/setup.sh registry' to deploy)"
    fi
    echo

    echo "=== Registry config (k8s/.env or project .env) ==="
    local r
    r=$(resolve_registry)
    if [[ -n "${r}" ]]; then
        echo "  REGISTRY=${r}"
    else
        echo "  REGISTRY not set (no external registry; using bare image tags via kind load)"
    fi
}

#######################################
# Main entry point.
#######################################
main() {
    cd "${REPO_ROOT}"

    shift || true # consume subcommand

    case "${cmd}" in
        create)        "${BIN_DIR}/cluster-create.sh" "$@" ;;
        delete)        "${BIN_DIR}/cluster-delete.sh" "$@" ;;
        verify)        cmd_verify "$@" ;;
        registry)      cmd_registry "$@" ;;
        registry-down) cmd_registry_down "$@" ;;
        load)          cmd_load "$@" ;;
        rebuild)       "${BIN_DIR}/rebuild-images.sh" "$@" ;;
        install)       cmd_helm_install "$@" ;;
        upgrade)       cmd_helm_upgrade "$@" ;;
        uninstall)     cmd_helm_uninstall "$@" ;;
        template)      cmd_helm_template "$@" ;;
        lint)          cmd_helm_lint "$@" ;;
        connect)       "${BIN_DIR}/connect.sh" "$@" ;;
        creds-seed)    cmd_creds_seed "$@" ;;
        test)          "${BIN_DIR}/../tests/smoke.sh" "$@"
                       echo
                       "${BIN_DIR}/../tests/pcap-check.sh" "$@" ;;
        all)           cmd_all "$@" ;;
        status)        cmd_status "$@" ;;
        help|--help|-h|"") print_usage ;;
        *)
            echo "Unknown subcommand: ${cmd}" >&2
            print_usage >&2
            return 1
            ;;
    esac
}

main "$@"