# k8s/ — Kubernetes deployment of the Teams-agent stack

This directory holds the Kubernetes deployment for the multi-pair Teams
agent, as described in `docs/plans/k8s-implementation.md`.

**👉 New here? Start with [`docs/k8s-runbook.md`](../docs/k8s-runbook.md)**
— it has the quickstart, architecture, workflows, and troubleshooting
recipes. This README is a concise reference for the `k8s/` directory.

The project's `docker-compose.yml` keeps working for single-instance
local dev. The `k8s/` path is additive — it deploys **N independent
(agent + management) pairs** as a Helm-managed StatefulSet.

## Layout

```
k8s/
├── README.md                ← this file
├── .env.example             ← copy to k8s/.env; registry config + creds
├── bin/
│   ├── setup.sh             ← orchestrator (entry point)
│   ├── cluster-create.sh    ← create a local kind cluster
│   ├── cluster-delete.sh    ← tear it down
│   ├── cluster-verify.sh    ← P0.1 — check kubectl / StorageClass / RBAC / NET_ADMIN
│   ├── images-load.sh       ← P0.3 — build & push both images
│   ├── rebuild-images.sh    ← P1   — rebuild images locally without pushing
│   ├── connect.sh           ← P3   — pair-index → URL helper (CDP / VNC / noVNC)
│   └── (tests/)             ← P7   — moved to k8s/tests/
├── bootstrap/
│   └── registry.yaml        ← P0.2 Strategy B — in-cluster registry:2
└── chart/                   ← P2 — Helm chart
    ├── Chart.yaml
    ├── values.yaml
    ├── values.schema.json
    └── templates/
        ├── _helpers.tpl
        ├── configmap.yaml
        ├── headless-service.yaml
        ├── per-pair-secret.yaml   ← P6 — per-pair or shared creds
        ├── per-pod-services.yaml   ← P3 — 3 NodePort Services per replica
        ├── serviceaccount.yaml
        ├── statefulset.yaml
        └── NOTES.txt
└── tests/                    ← P7 — smoke + pcap-check
    ├── smoke.sh
    └── pcap-check.sh
```

Future phases will add:
- `Makefile` — operator wrappers (P4)
- `k8s/tests/` — smoke + pcap checks (P7)
- `docs/k8s-runbook.md` — operator runbook (P8)

## Quickstart (Phase P0)

```bash
# 1. Configure your registry once
cp k8s/.env.example k8s/.env
$EDITOR k8s/.env                       # set REGISTRY=ghcr.io/<you>  (or Strategy B path)

# 2. Verify cluster prerequisites (kubectl, StorageClass, RBAC, NET_ADMIN)
k8s/bin/setup.sh verify

# 3a. If using Strategy B (in-cluster registry):
k8s/bin/setup.sh registry
kubectl -n registry port-forward svc/registry 5000:5000 &
export REGISTRY=localhost:5000

# 3b. If using Strategy A (public) or C (cloud), just set REGISTRY in .env.

# 4. Build & push both images
k8s/bin/setup.sh load

# 5. Inspect what you've got so far
k8s/bin/setup.sh status
```

## Conventions

- **No sudo is required** for any subcommand of `setup.sh` (kubectl
  and docker run as the current user; the user is in the `docker`
  group and has access to a working kubeconfig).
- **Distribution-agnostic.** The cluster may be kubeadm, EKS, GKE,
  AKS, kind, minikube, or k3d. The verify script checks what the
  cluster provides; the chart (in Phase P2) only assumes a default
  `StorageClass` and admission of pods with `add: [NET_ADMIN]`.
- **`docker-compose.yml` is untouched.** Single-instance dev keeps
  working as it does today.

## Current state — Phases P0 + P1 + P2 + P3 + P4 + P5 + P6 + P7 done

✅ **P0** — cluster lifecycle, prerequisite check, image load (no external registry required by default)
✅ **P1** — image hardening: PulseAudio config baked into image
✅ **P2** — Helm chart (`k8s/chart/`)
✅ **P3** — per-pod NodePort Services + `bin/connect.sh`
✅ **P4** — **`Makefile`** with the canonical operator UX
✅ **P5** — **Tool-layer K8s mode** — `env.bash` auto-detects pods via
   `KUBERNETES_SERVICE_HOST`; `tools/network_capture.py` uses `kubectl exec`
   when `TEAMS_DOCKER_MODE=k8s`
✅ **P6** — **Per-pair Secrets (multi-account support)**
✅ **P7** — **Smoke tests** — `k8s/tests/smoke.sh` (8 checks per pair)
   and `k8s/tests/pcap-check.sh` (informational); run via `make test`

**`make test` (Phase P7) end-to-end:**
```
$ make test N=2
smoke test: namespace=teams-agent  replicas=2
  OK   teams-agent-0: Ready
  OK   teams-agent-0: CDP responds (Chrome/131.0.6778.33)
  OK   teams-agent-0: TEAMS_EMAIL=alice@example.com
  OK   teams-agent-0: NodePort :30200 responds
  OK   teams-agent-0: PVC data Bound
  OK   teams-agent-0: PVC logs Bound
  OK   teams-agent-0: PVC captures Bound
  OK   teams-agent-0: per-pair secret matches chromium env
  OK   teams-agent-1: Ready
  ...  (16/16 OK)
All checks passed.

pcap check: namespace=teams-agent  replicas=2
  teams-agent-0  /captures  writable
  teams-agent-0  pcaps      2 file(s), 2 non-empty (total 1621B, latest=24B)
Total: 2 pair(s) have non-empty pcaps, 0 warning(s), 0 hard failure(s).
```

**Smoke test checks (per pair, 8 total):**
1. Pod Ready 2/2
2. CDP responds inside pod (`curl localhost:9222/json/version` returns Chrome)
3. Chromium has `TEAMS_EMAIL` in env (Phase P6)
4. Host NodePort `:3020N` responds with Chromium
5/6/7. Per-pair PVCs (`data`, `logs`, `captures`) are `Bound`
8. Per-pair Secret's email matches chromium's env

The remaining phases:
* **P8** — `docs/k8s-runbook.md` operator documentation

**The full operator workflow now:**
```bash
make create                # local kind cluster
make verify                # 5 cluster checks
make registry              # in-cluster registry (Strategy B)
make load                  # build + push + kind-load
make deploy N=3            # 3 pairs (auto-includes k8s/.env.creds if present)
make status                # list pairs
make test                  # 16+ smoke checks + pcap check
make connect N=0           # URLs for pair 0
make teardown-all          # nuke everything
```

## Lessons learned from the Strategy-B end-to-end test

These are the gotchas that bit us during the first cycle — keep them
in mind for any future cluster setup.

### 1. `registry:2` config needs an explicit `version` field

Newer versions of `registry:2` (2.8+) refuse to start if the YAML
config does not declare its schema version. The minimum config looks
like:

```yaml
version: 0.1
http:
  addr: :5000
storage:
  filesystem:
    rootdirectory: /var/lib/registry
```

Without `version: 0.1`, the container logs:
`configuration error: error parsing /etc/docker/registry/config.yml: unsupported version: ""`
and CrashLoopBackOffs. The `k8s/bootstrap/registry.yaml` shipped
here already includes it.

### 2. kind: kubelet cannot reach in-cluster Service IPs for image pulls

In a single-node kind cluster, the kubelet runs in the kind-node
container's network namespace, where the DNS server is the host's
Docker resolver (172.27.0.1), **not** CoreDNS (10.96.0.10). So
`registry.registry.svc.cluster.local` does not resolve during image
pull, even though it resolves fine from inside pods.

Practical effect:

- `docker push` to the in-cluster registry works (it goes through the
  host's port-forward).
- A pod pulling `registry.registry.svc.cluster.local:5000/...`
  works (the pod's resolv.conf points to CoreDNS).
- A pod pulling `localhost:5000/...` **fails** because the kubelet
  tries to validate the cached image against `https://localhost:5000`
  in the kind-node namespace, where nothing is listening.

**Workaround:** `kind load docker-image --name <cluster>` after
`docker push`. This stages the images into the kind-node's
containerd; the kubelet then sees them as already-present and skips
the registry HEAD. The `images-load.sh` script does this
automatically when it detects a kind cluster.

For multi-node production clusters (EKS/GKE/AKS/kubeadm with multiple
nodes) this is a non-issue — the kubelet has proper network access to
the Service ClusterIP via the CNI, and image pulls work directly.

### 3. The probe pod needed `--rm` removed

The original `cluster-verify.sh` probe used `--rm`, which made the
pod self-cleaning on success. That raced the script's log-polling and
caused the OK marker to disappear before we could read it. The fixed
probe creates the pod without `--rm`, polls the pod's phase and
logs, then deletes the pod explicitly.

### 4. `kind load docker-image` defaults to cluster name `kind`

If you have a single kind cluster but it's named anything other than
`kind`, the command fails with `ERROR: no nodes found for cluster
"kind"`. Always pass `--name <your-cluster>`. The fixed
`images-load.sh` script auto-detects the cluster name from
`kind get clusters`.

### 5. Default `imagePullPolicy: IfNotPresent` is fine

For kind with `kind load docker-image`, the kubelet still does a HEAD
to the registry to validate the digest (unless we set
`imagePullPolicy: Never`). For the chart in Phase P2, we will use
`IfNotPresent` (the default) so production clusters get real
registry-based validation, and rely on the auto-load shortcut for
kind.