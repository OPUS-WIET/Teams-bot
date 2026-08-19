#!/usr/bin/env bash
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

JSON=0
QUIET=0
[[ "${1:-}" == "--json"  ]] && JSON=1
[[ "${1:-}" == "--quiet" ]] && QUIET=1

# ---------- colour helpers (only when stdout is a TTY and not --json) ----------
if [[ -t 1 && $JSON -eq 0 ]]; then
    C_OK=$'\033[32m'; C_BAD=$'\033[31m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
    C_OK=''; C_BAD=''; C_DIM=''; C_RST=''
fi
say()  { [[ $QUIET -eq 0 && $JSON -eq 0 ]] && echo "$*"; }
pass() { say "${C_OK}✓${C_RST} $*"; }
fail() { say "${C_BAD}✗${C_RST} $*"; }

# ---------- result accumulator ----------
RESULTS=()   # "name|status|detail"
record() {
    RESULTS+=("$1|$2|$3")
}

# ---------- 1. kubectl installed & reachable ----------
if ! command -v kubectl >/dev/null 2>&1; then
    fail "kubectl not installed"
    record "kubectl"   "FAIL" "kubectl not on PATH"
else
    if kubectl version --client >/dev/null 2>&1; then
        CTX=$(kubectl config current-context 2>/dev/null || echo "")
        if [[ -z "$CTX" || "$CTX" == "<no-context>" ]]; then
            fail "kubectl has no current-context (set one with 'kubectl config use-context <name>' or 'kubectl config set-context')"
            record "kubectl_context" "FAIL" "no current-context"
        elif kubectl cluster-info >/dev/null 2>&1; then
            SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || echo "?")
            pass "kubectl reachable: ctx='${CTX}' server='${SERVER}'"
            record "kubectl" "PASS" "ctx=${CTX} server=${SERVER}"
        else
            fail "kubectl configured but cluster unreachable (context='${CTX}')"
            record "kubectl" "FAIL" "context='${CTX}' not reachable"
        fi
    else
        fail "kubectl installed but 'kubectl version' failed"
        record "kubectl" "FAIL" "kubectl version failed"
    fi
fi

# Bail out early if kubectl doesn't work — the rest of the checks depend on it.
if ! kubectl cluster-info >/dev/null 2>&1; then
    if [[ $JSON -eq 1 ]]; then
        printf '%s\n' "${RESULTS[@]}" | awk -F'|' 'BEGIN{j="["}{if(NR>1)j=j",";j=j"{\"name\":\""$1"\",\"status\":\""$2"\",\"detail\":\""$3"\"}"}END{print j"]"}'
    fi
    exit 1
fi

# ---------- 2. At least one Ready node ----------
NOT_READY=$(kubectl get nodes --no-headers 2>/dev/null \
    | awk '$2 != "Ready" {c++} END {print c+0}')
TOTAL_NODES=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
if [[ "$TOTAL_NODES" -eq 0 ]]; then
    fail "no nodes found in cluster"
    record "nodes" "FAIL" "0 nodes"
elif [[ "$NOT_READY" -gt 0 ]]; then
    fail "${NOT_READY}/${TOTAL_NODES} nodes NOT Ready"
    record "nodes" "FAIL" "${NOT_READY}/${TOTAL_NODES} not Ready"
else
    pass "${TOTAL_NODES} node(s) Ready"
    record "nodes" "PASS" "${TOTAL_NODES} Ready"
fi

# ---------- 3. A default StorageClass ----------
DEFAULT_SC=$(kubectl get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{end}' 2>/dev/null)
ALL_SC=$(kubectl get storageclass --no-headers 2>/dev/null | awk '{print $1}' | tr '\n' ',' | sed 's/,$//')
if [[ -n "$DEFAULT_SC" ]]; then
    pass "default StorageClass: ${DEFAULT_SC}"
    record "storageclass" "PASS" "default=${DEFAULT_SC}"
else
    if [[ -n "$ALL_SC" ]]; then
        fail "no default StorageClass, but classes exist: ${ALL_SC}"
        echo "${C_DIM}  fix: pass --set storage.className=<name>  on helm install,${C_RST}"
        echo "${C_DIM}       or label one default:${C_RST}"
        echo "${C_DIM}         kubectl patch storageclass <name> -p '{\"metadata\":{\"annotations\":{\"storageclass.kubernetes.io/is-default-class\":\"true\"}}}'${C_RST}"
        record "storageclass" "FAIL" "no default; available=${ALL_SC}"
    else
        fail "no StorageClasses installed at all"
        echo "${C_DIM}  fix: install a provisioner (local-path, EBS CSI, etc.) before continuing${C_RST}"
        record "storageclass" "FAIL" "none installed"
    fi
fi

# ---------- 4. RBAC ----------
RBAC_FAIL=0
for verb in create get list watch patch delete; do
    for resource in namespaces pods statefulsets services secrets configmaps; do
        if ! kubectl auth can-i "$verb" "$resource" >/dev/null 2>&1; then
            RBAC_FAIL=1
            fail "RBAC: cannot ${verb} ${resource}"
        fi
    done
done
if [[ $RBAC_FAIL -eq 0 ]]; then
    pass "RBAC: can create/get/list/patch/delete all required resources"
    record "rbac" "PASS" "all verbs allowed"
else
    record "rbac" "FAIL" "missing permissions (see above)"
fi

# ---------- 5. NET_ADMIN probe ----------
# Create an ephemeral pod that requests NET_ADMIN and tries to create a dummy
# interface. If the cluster's PodSecurityAdmission is restrictive, this will
# be rejected at admission time and we'll never see the pod start.
say
say "${C_DIM}Probing NET_ADMIN admission (creating an ephemeral pod; ~5-15s)...${C_RST}"

# We deliberately do NOT pass --rm: auto-cleanup races with our log
# polling and makes the OK marker disappear before we can see it. We
# delete the pod explicitly after the check.
PROBE_POD="net-admin-probe-$$"

kubectl run "${PROBE_POD}" \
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

PROBE_OK=0
PROBE_REASON=""
for _ in $(seq 1 30); do
    # Pod phase. Pending = not yet admitted or image not pulled.
    PHASE=$(kubectl get pod "${PROBE_POD}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    case "$PHASE" in
        Succeeded)
            # Container ran and exited 0. Read the log.
            LOGS=$(kubectl logs "${PROBE_POD}" 2>/dev/null || true)
            if echo "$LOGS" | grep -q "OK_PROBE_NET_ADMIN"; then
                PROBE_OK=1
            else
                PROBE_REASON="pod ran but no OK marker in logs: $(echo "$LOGS" | head -c 200)"
            fi
            break
            ;;
        Failed)
            # Container exited non-zero — NET_ADMIN was denied at runtime,
            # or `ip link` failed for some other reason.
            LOGS=$(kubectl logs "${PROBE_POD}" 2>/dev/null || true)
            PROBE_REASON="pod FAILED. logs: $(echo "$LOGS" | head -c 200)"
            break
            ;;
        Pending)
            # Could be image-pull or admission rejection. Inspect events.
            EVT=$(kubectl get events --field-selector involvedObject.kind=Pod \
                --field-selector involvedObject.name="${PROBE_POD}" \
                -o jsonpath='{.items[-1:].message}' 2>/dev/null || true)
            if echo "$EVT" | grep -qiE "forbidden|restricted|psa|podsecurity"; then
                PROBE_REASON="admission denied: $EVT"
                break
            fi
            ;;
        "")
            # Pod not found yet (very brief window after `kubectl run`).
            :
            ;;
    esac
    sleep 1
done

# Clean up the probe pod explicitly. Tolerate "already gone".
kubectl delete pod "${PROBE_POD}" --ignore-not-found --wait=false >/dev/null 2>&1 || true

if [[ $PROBE_OK -eq 1 ]]; then
    pass "NET_ADMIN: cluster admits pods with add:NET_ADMIN"
    record "net_admin" "PASS" "ephemeral pod succeeded"
else
    fail "NET_ADMIN: cluster does NOT admit pods with add:NET_ADMIN"
    if [[ -n "$PROBE_REASON" ]]; then
        echo "${C_DIM}  reason: ${PROBE_REASON}${C_RST}"
    else
        echo "${C_DIM}  reason: probe pod did not reach a terminal phase in 30s${C_RST}"
    fi
    echo "${C_DIM}  fix: label the namespace${C_RST}"
    echo "${C_DIM}    kubectl label ns <your-ns> pod-security.kubernetes.io/enforce=privileged${C_RST}"
    echo "${C_DIM}  or relax the cluster's PodSecurityAdmission for this namespace.${C_RST}"
    record "net_admin" "FAIL" "${PROBE_REASON:-no terminal phase in 30s}"
fi

# ---------- summary ----------
say
if [[ $JSON -eq 0 ]]; then
    FAILED=$(printf '%s\n' "${RESULTS[@]}" | awk -F'|' '$2=="FAIL"' | wc -l)
    TOTAL=${#RESULTS[@]}
    if [[ $FAILED -eq 0 ]]; then
        echo "${C_OK}All ${TOTAL} checks passed.${C_RST}"
    else
        echo "${C_BAD}${FAILED}/${TOTAL} checks failed.${C_RST}"
    fi
else
    # Emit a JSON array (one object per check).
    printf '%s\n' "${RESULTS[@]}" | awk -F'|' 'BEGIN{print "["; ORS=""} \
        {gsub(/"/, "\\\"", $3); \
         if (NR>1) printf ",\n"; \
         printf "  {\"name\":\"%s\",\"status\":\"%s\",\"detail\":\"%s\"}", $1, $2, $3} \
        END{print "\n]"}'
fi

# Exit non-zero if anything failed.
if printf '%s\n' "${RESULTS[@]}" | awk -F'|' '$2=="FAIL"' | grep -q .; then
    exit 1
fi
exit 0