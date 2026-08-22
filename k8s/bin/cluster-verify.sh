#!/bin/bash
#
# k8s/bin/cluster-verify.sh
#
# Verify that the Kubernetes cluster we plan to deploy onto satisfies
# the prerequisites documented in docs/plans/k8s-implementation.md §P0.1.
#
# Checks (in order):
#   1. kubectl is installed and can reach the cluster
#   2. At least one node is Ready
#   3. A default StorageClass exists (or we know which class to use)
#   4. RBAC: we can create namespaces, statefulsets, services, secrets
#   5. The cluster admits pods with the NET_ADMIN capability
#      (required for the entrypoint's veth-pair trick)
#
# Usage:
#   k8s/bin/cluster-verify.sh                 # run all checks
#   k8s/bin/cluster-verify.sh --json          # emit a JSON report
#   k8s/bin/cluster-verify.sh --quiet         # only print failures
#
# Exit code:
#   0  all checks passed
#   1  one or more checks failed
#
# Notes:
#   * No sudo is needed for any check.
#   * The NET_ADMIN probe creates an ephemeral pod (kubectl run --rm -it
#     --restart=Never); it is torn down automatically within seconds.

set -uo pipefail

# --- Constants ---
readonly JSON="${1:-}" # Will be parsed below
readonly QUIET="${1:-}"

# Color codes (only when stdout is a TTY and not --json)
if [[ -t 1 && "${JSON}" != "--json" ]]; then
    readonly C_OK=$'\033[32m'
    readonly C_BAD=$'\033[31m'
    readonly C_DIM=$'\033[2m'
    readonly C_RST=$'\033[0m'
else
    readonly C_OK=''
    readonly C_BAD=''
    readonly C_DIM=''
    readonly C_RST=''
fi

# --- Globals ---
JSON_FLAG=0
QUIET_FLAG=0
RESULTS=()

#######################################
# Print message if not quiet and not JSON.
# Arguments:
#   Message
#######################################
say() {
    [[ ${QUIET_FLAG} -eq 0 && ${JSON_FLAG} -eq 0 ]] && echo "$*"
}

#######################################
# Print pass message.
# Arguments:
#   Message
#######################################
pass() {
    say "${C_OK}✓${C_RST} $*"
}

#######################################
# Print fail message.
# Arguments:
#   Message
#######################################
fail() {
    say "${C_BAD}✗${C_RST} $*"
}

#######################################
# Record check result.
# Arguments:
#   Check name
#   Status (PASS/FAIL)
#   Detail message
#######################################
record() {
    RESULTS+=("$1|$2|$3")
}

#######################################
# Parse command line arguments.
#######################################
parse_args() {
    case "${1:-}" in
        --json)  JSON_FLAG=1 ;;
        --quiet) QUIET_FLAG=1 ;;
    esac
}

#######################################
# Emit JSON report.
#######################################
emit_json_report() {
    local i=0
    echo "["
    for result in "${RESULTS[@]}"; do
        IFS='|' read -r name status detail <<< "${result}"
        # Escape double quotes in detail
        detail="${detail//\"/\\\"}"
        if [[ ${i} -gt 0 ]]; then
            echo ","
        fi
        printf '  {"name":"%s","status":"%s","detail":"%s"}' "${name}" "${status}" "${detail}"
        ((i++))
    done
    echo
    echo "]"
}

#######################################
# Print summary and exit.
#######################################
print_summary_and_exit() {
    if [[ ${JSON_FLAG} -eq 0 ]]; then
        local failed=0
        local total=${#RESULTS[@]}
        for result in "${RESULTS[@]}"; do
            IFS='|' read -r _ status _ <<< "${result}"
            [[ "${status}" == "FAIL" ]] && ((failed++))
        done

        if [[ ${failed} -eq 0 ]]; then
            echo "${C_OK}All ${total} checks passed.${C_RST}"
        else
            echo "${C_BAD}${failed}/${total} checks failed.${C_RST}"
        fi
    else
        emit_json_report
    fi

    # Exit non-zero if anything failed
    for result in "${RESULTS[@]}"; do
        IFS='|' read -r _ status _ <<< "${result}"
        if [[ "${status}" == "FAIL" ]]; then
            exit 1
        fi
    done
    exit 0
}

#######################################
# Check 1: kubectl installed and reachable.
#######################################
check_kubectl() {
    if ! command -v kubectl >/dev/null 2>&1; then
        fail "kubectl not installed"
        record "kubectl" "FAIL" "kubectl not on PATH"
        return 1
    fi

    if ! kubectl version --client >/dev/null 2>&1; then
        fail "kubectl installed but 'kubectl version' failed"
        record "kubectl" "FAIL" "kubectl version failed"
        return 1
    fi

    local ctx
    ctx=$(kubectl config current-context 2>/dev/null || echo "")
    if [[ -z "${ctx}" || "${ctx}" == "<no-context>" ]]; then
        fail "kubectl has no current-context (set one with 'kubectl config use-context <name>' or 'kubectl config set-context')"
        record "kubectl_context" "FAIL" "no current-context"
        return 1
    fi

    if ! kubectl cluster-info >/dev/null 2>&1; then
        fail "kubectl configured but cluster unreachable (context='${ctx}')"
        record "kubectl" "FAIL" "context='${ctx}' not reachable"
        return 1
    fi

    local server
    server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || echo "?")
    pass "kubectl reachable: ctx='${ctx}' server='${server}'"
    record "kubectl" "PASS" "ctx=${ctx} server=${server}"
    return 0
}

#######################################
# Check 2: At least one Ready node.
#######################################
check_nodes() {
    local not_ready total_nodes

    not_ready=$(kubectl get nodes --no-headers 2>/dev/null \
        | awk '$2 != "Ready" {c++} END {print c+0}')
    total_nodes=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)

    if [[ "${total_nodes}" -eq 0 ]]; then
        fail "no nodes found in cluster"
        record "nodes" "FAIL" "0 nodes"
        return 1
    fi

    if [[ "${not_ready}" -gt 0 ]]; then
        fail "${not_ready}/${total_nodes} nodes NOT Ready"
        record "nodes" "FAIL" "${not_ready}/${total_nodes} not Ready"
        return 1
    fi

    pass "${total_nodes} node(s) Ready"
    record "nodes" "PASS" "${total_nodes} Ready"
    return 0
}

#######################################
# Check 3: Default StorageClass exists.
#######################################
check_storageclass() {
    local default_sc all_sc

    default_sc=$(kubectl get storageclass \
        -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{end}' 2>/dev/null)
    all_sc=$(kubectl get storageclass --no-headers 2>/dev/null | awk '{print $1}' | tr '\n' ',' | sed 's/,$//')

    if [[ -n "${default_sc}" ]]; then
        pass "default StorageClass: ${default_sc}"
        record "storageclass" "PASS" "default=${default_sc}"
        return 0
    fi

    if [[ -n "${all_sc}" ]]; then
        fail "no default StorageClass, but classes exist: ${all_sc}"
        say "${C_DIM}  fix: pass --set storage.className=<name>  on helm install,${C_RST}"
        say "${C_DIM}       or label one default:${C_RST}"
        say "${C_DIM}         kubectl patch storageclass <name> -p '{\"metadata\":{\"annotations\":{\"storageclass.kubernetes.io/is-default-class\":\"true\"}}}'${C_RST}"
        record "storageclass" "FAIL" "no default; available=${all_sc}"
        return 1
    fi

    fail "no StorageClasses installed at all"
    say "${C_DIM}  fix: install a provisioner (local-path, EBS CSI, etc.) before continuing${C_RST}"
    record "storageclass" "FAIL" "none installed"
    return 1
}

#######################################
# Check 4: RBAC permissions.
#######################################
check_rbac() {
    local rbac_fail=0
    local verb resource

    for verb in create get list watch patch delete; do
        for resource in namespaces pods statefulsets services secrets configmaps; do
            if ! kubectl auth can-i "${verb}" "${resource}" >/dev/null 2>&1; then
                rbac_fail=1
                fail "RBAC: cannot ${verb} ${resource}"
            fi
        done
    done

    if [[ ${rbac_fail} -eq 0 ]]; then
        pass "RBAC: can create/get/list/patch/delete all required resources"
        record "rbac" "PASS" "all verbs allowed"
        return 0
    fi

    record "rbac" "FAIL" "missing permissions (see above)"
    return 1
}

#######################################
# Check 5: NET_ADMIN capability admission.
#######################################
check_net_admin() {
    say
    say "${C_DIM}Probing NET_ADMIN admission (creating an ephemeral pod; ~5-15s)...${C_RST}"

    local probe_pod="net-admin-probe-$$"

    # Use heredoc for the overrides JSON to avoid quoting issues
    kubectl run "${probe_pod}" \
        --restart=Never --image=busybox --wait=false \
        --labels="app=teams-agent-verify,purpose=net-admin-probe" \
        --overrides='{
          "spec": {
            "containers": [{
              "name": "probe",
              "image": "busybox",
              "securityContext": { "capabilities": { "add": ["NET_ADMIN"] } },
              "command": ["sh", "-c", "ip link add dummy0 type dummy && ip link set dummy0 up && echo OK_PROBE_NET_ADMIN"]
            }],
            "restartPolicy": "Never"
          }
        }' >/dev/null 2>&1 || true

    local probe_ok=0
    local probe_reason=""

    for _ in $(seq 1 30); do
        local phase
        phase=$(kubectl get pod "${probe_pod}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")

        case "${phase}" in
            Succeeded)
                local logs
                logs=$(kubectl logs "${probe_pod}" 2>/dev/null || true)
                if echo "${logs}" | grep -q "OK_PROBE_NET_ADMIN"; then
                    probe_ok=1
                else
                    probe_reason="pod ran but no OK marker in logs: $(echo "${logs}" | head -c 200)"
                fi
                break
                ;;
            Failed)
                local logs
                logs=$(kubectl logs "${probe_pod}" 2>/dev/null || true)
                probe_reason="pod FAILED. logs: $(echo "${logs}" | head -c 200)"
                break
                ;;
            Pending)
                local evt
                evt=$(kubectl get events --field-selector involvedObject.kind=Pod \
                    --field-selector involvedObject.name="${probe_pod}" \
                    -o jsonpath='{.items[-1:].message}' 2>/dev/null || true)
                if echo "${evt}" | grep -qiE "forbidden|restricted|psa|podsecurity"; then
                    probe_reason="admission denied: ${evt}"
                    break
                fi
                ;;
            "")
                # Pod not found yet
                ;;
        esac
        sleep 1
    done

    # Clean up probe pod
    kubectl delete pod "${probe_pod}" --ignore-not-found --wait=false >/dev/null 2>&1 || true

    if [[ ${probe_ok} -eq 1 ]]; then
        pass "NET_ADMIN: cluster admits pods with add:NET_ADMIN"
        record "net_admin" "PASS" "ephemeral pod succeeded"
        return 0
    fi

    fail "NET_ADMIN: cluster does NOT admit pods with add:NET_ADMIN"
    if [[ -n "${probe_reason}" ]]; then
        say "${C_DIM}  reason: ${probe_reason}${C_RST}"
    else
        say "${C_DIM}  reason: probe pod did not reach a terminal phase in 30s${C_RST}"
    fi
    say "${C_DIM}  fix: label the namespace${C_RST}"
    say "${C_DIM}    kubectl label ns <your-ns> pod-security.kubernetes.io/enforce=privileged${C_RST}"
    say "${C_DIM}  or relax the cluster's PodSecurityAdmission for this namespace.${C_RST}"
    record "net_admin" "FAIL" "${probe_reason:-no terminal phase in 30s}"
    return 1
}

#######################################
# Main entry point.
#######################################
main() {
    parse_args "$@"

    # Bail out early if kubectl doesn't work
    if ! check_kubectl; then
        print_summary_and_exit
    fi

    check_nodes
    check_storageclass
    check_rbac
    check_net_admin

    print_summary_and_exit
}

main "$@"