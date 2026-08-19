# k8s-runbook — Operator guide for the Teams-agent K8s deployment

> **Audience:** an operator who has a fresh checkout of this repo and
> wants to bring up N independent `(agent + management)` pairs on a
> Kubernetes cluster, then debug, scale, and tear them down.
>
> **See also:**
> - `docs/plans/k8s-scaling-plan.md` — *why* this design (topology,
>   workload kind, storage, networking decisions)
> - `docs/plans/k8s-implementation.md` — *what* was built (phase-by-phase
>   changes; useful when reading the code)
> - `k8s/README.md` — concise reference for the `k8s/` directory

---

## 1. Overview

The Teams-agent workload is one **Pod per pair** (1 StatefulSet
replica = 1 pair = 1 pod). Each pod has two containers:

| Container  | Image              | Role                                                     |
|------------|--------------------|----------------------------------------------------------|
| `agent`    | `teams-agent`      | Chromium + Xvfb + x11vnc + noVNC + PulseAudio + tshark  |
| `management` | `teams-management` | Pi coding agent + `tool` CLI                              |

The two containers share a network namespace (same pod → talk via
`localhost:9222` over CDP). Each pair has its own three PVCs
(`data`, `logs`, `captures`) and its own set of three NodePort
services (CDP `:30200+idx`, VNC `:30500+idx`, noVNC `:30800+idx`).

Per-pair Secrets (Phase P6) let each pod log into its own Teams
account via a projected volume at `/etc/pair-secrets/<pod-name>/`.

---

## 2. Quickstart (5 commands)

**No external registry needed.** The chart defaults to bare image
names; `make load` only does `kind load docker-image`. For a real
cluster with a registry, see §4.4.

```bash
# One-time: make sure kind + helm are on PATH
which kind helm  || { echo "install them first"; exit 1; }

cd /path/to/Teams-bot

# 1. Bring up a local kind cluster
make create

# 2. Build images + load into kind (no registry needed)
make load

# 3. Deploy N pairs (default 1)
make deploy N=3

# 4. Verify all pairs healthy
make test N=3

# 5. Reach pair 0 from the host
make connect N=0 cdp    # prints http://localhost:30200/json/version
curl http://localhost:30200/json/version | jq -r .Browser
# → Chrome/131.0.6778.33

# Tear down
make teardown-all
```

For multi-account (each pair logs in with its own Teams account):

```bash
cp k8s/.env.creds.example k8s/.env.creds
$EDITOR k8s/.env.creds   # fill in PAIR_0_*, PAIR_1_*, ...
make deploy N=3
```

### About registries

The default flow uses **no external registry**:

- `make load` builds both images locally and runs `kind load
  docker-image` to put them into the kind node's containerd.
- The chart's default `pairs.image.agent` is `teams-agent` (no registry
  prefix); the pods pull the bare image from the local node.
- `pullPolicy: IfNotPresent` for prod, `pullPolicy: Never`
  (auto-detected) for kind.

If you need a registry (multi-node kind, real cluster, etc.), two
options, both described in §4.4:

1. **In-cluster** (`k8s/bin/setup.sh registry`): deploys `registry:2`
   in the cluster. Pair with `REGISTRY=localhost:5000`.
2. **External** (any registry you have): `REGISTRY=ghcr.io/myorg
   make deploy N=5`.

---

## 3. Architecture (per pair)

```
teams-agent pod (one per replica)
├─ container: agent        image: teams-agent:latest
│   ├─ Chromium 131           --remote-debugging-port=9223
│   ├─ CDP forwarder          python3 _cdp_forwarder.py   (9222 → 9223)
│   ├─ tshark                 veth0-host (or eth0) → /captures/teams_*.pcap
│   ├─ PulseAudio             virtual_mic sink (.monitor = "microphone")
│   ├─ Xvfb + x11vnc + noVNC  :99, :5900, :6080
│   ├─ listener (speex+Vosk)  parec → /data/transcripts/transcript-*.txt
│   └─ per-pair creds         /etc/pair-secrets/teams-agent-N/{TEAMS_EMAIL,…}
│
├─ container: management   image: teams-management:latest
│   └─ Pi + tool CLI          talks to CDP via localhost:9222
│       (TEAMS_DOCKER_MODE=k8s, TEAMS_K8S_POD=teams-agent-N)
│
├─ Volumes (emptyDir, shared between containers):
│   ├─ pulse-runtime  /tmp/pulse
│   ├─ x11-runtime    /tmp/.X11-unix
│   └─ home-runtime   /root
│
└─ Volumes (PVCs, per-pod):
    ├─ data-teams-agent-N      → /data      (chromium-profile, transcripts)
    ├─ logs-teams-agent-N      → /logs      (entrypoint, chromium, tshark logs)
    └─ captures-teams-agent-N  → /captures  (tshark pcaps, screenshots)

Per-pod Services (NodePort, deterministic):
    teams-agent-N-cdp    :30200+N → 9222
    teams-agent-N-vnc    :30500+N → 5900
    teams-agent-N-novnc  :30800+N → 6080
```

**Pod-level security context:** `runAsNonRoot: false`, capabilities
`add: [NET_ADMIN, NET_RAW]`, `drop: [ALL]`. The control-plane node
taints are tolerated by default (kind/minikube).

---

## 4. Workflows

### 4.1 Single-account (default)

All pairs log in with the same Teams account. Set credentials once:

```yaml
# k8s/.env (optional; otherwise pass --set on helm install)
REGISTRY=localhost:5000
```

```bash
make deploy N=3
# All 3 pods share the teams-agent-creds Secret
```

To set/rotate the shared credentials after install:

```bash
kubectl -n teams-agent create secret generic teams-agent-creds \
    --from-literal=TEAMS_EMAIL=user@example.com \
    --from-literal=TEAMS_PASSWORD=... \
    --from-literal=OPENAI_API_KEY=sk-... \
    --dry-run=client -o yaml | kubectl apply -f -
# Restart pods to pick up new creds
kubectl -n teams-agent rollout restart statefulset teams-agent
```

### 4.2 Multi-account (per-pair)

Each pair has its own Teams login + OpenAI key. Useful for testing
multi-tenant scenarios, isolating rate limits, or running
independent workflows per pair.

```bash
cp k8s/.env.creds.example k8s/.env.creds
$EDITOR k8s/.env.creds
# Format (one block per pair index):
#   PAIR_<N>_EMAIL=...
#   PAIR_<N>_PASSWORD=...
#   PAIR_<N>_OPENAI_API_KEY=...   # optional, falls back to shared

make deploy N=3
# Chart renders 3 per-pair Secrets + a projected volume per pod.
# entrypoint.sh reads /etc/pair-secrets/$HOSTNAME/TEAMS_EMAIL and
# exports it. Each pod ends up with its own TEAMS_EMAIL.
```

Verify the per-pair creds landed:

```bash
kubectl -n teams-agent exec teams-agent-0 -c agent -- \
  /bin/sh -c "tr '\0' '\n' < /proc/\$(pgrep -f chromium | head -1)/environ | grep TEAMS_EMAIL"
# → TEAMS_EMAIL=alice@example.com
```

To rotate one pair's creds without affecting the others:

```bash
kubectl -n teams-agent patch secret teams-agent-1-creds -p \
    "$(cat <<'EOF'
{"data":{"TEAMS_PASSWORD":"<base64 of new password>"}}
EOF
)"
# Restart the affected pod
kubectl -n teams-agent delete pod teams-agent-1
```

### 4.3 With in-cluster registry (Strategy B — optional, only if you need it)

When you need to share images across multiple nodes (or want to
avoid `kind load` calls between cluster recreations), deploy the
in-cluster `registry:2`:

```bash
make registry
kubectl -n registry port-forward svc/registry 5000:5000 &
export REGISTRY=localhost:5000
make load                                  # now pushes to localhost:5000
make deploy N=3
```

Within the cluster, pods pull from `<release>-N:5000/teams-agent`
(automatic since the chart references the same registry URL).
Multiple nodes share the registry — no need for `kind load` per
node.

### 4.4 With external registry (Strategy A — completely optional)

For a public or cloud registry, set the registry explicitly:

```bash
export REGISTRY=ghcr.io/myorg
docker login ghcr.io                    # one-time
make load                              # builds + tags + pushes
# Chart image refs become ghcr.io/myorg/teams-agent, etc.
make deploy N=5
```

This is **only needed for non-kind clusters with multiple nodes**;
single-node kind works fine without any registry. For private
registries, create an `imagePullSecret` in the namespace and reference
it in `pairs.image.pullSecrets`.

---

## 5. Reference — `Makefile` targets

| Target              | What it does                                                          |
|---------------------|-----------------------------------------------------------------------|
| `help`              | Print this table (default target)                                    |
| `create`            | Create a local kind cluster with NodePort 30200-30899 mapped         |
| `delete`            | Tear down the local kind cluster                                      |
| `verify`            | Cluster prerequisite checks (kubectl, StorageClass, RBAC, NET_ADMIN)   |
| `registry`          | Deploy in-cluster `registry:2` (Strategy B)                          |
| `registry-down`     | Remove the in-cluster registry (keeps the data PVC)                   |
| `load`              | Build + tag + push both images, then `kind load` for local dev        |
| `rebuild`           | Rebuild images locally without pushing (faster iteration)           |
| `deploy N=N`        | Helm install the chart with N pairs                                  |
| `upgrade N=N`       | Helm upgrade with new pair count                                      |
| `scale N=N`         | Scale existing release to N pairs                                    |
| `uninstall`         | Helm uninstall (keeps PVCs and the cluster)                          |
| `template N=N`      | Render the chart without applying                                     |
| `lint`              | `helm lint` the chart                                                |
| `status`            | List all pairs + their NodePort services                             |
| `connect N=K [svc]` | Print URLs (or port-forward) for pair K                              |
| `shell N=K`         | `kubectl exec` into pair K's management container                    |
| `logs-agent N=K`    | Tail agent container logs                                            |
| `logs-mgmt N=K`     | Tail management container logs                                       |
| `test N=N`          | Run smoke + pcap checks against the cluster                          |
| `teardown`          | Helm uninstall + delete PVCs (keeps cluster)                        |
| `teardown-all`      | Delete PVCs + cluster (very destructive)                            |
| `creds-seed`        | Print `--set creds.perPair=...` from `k8s/.env.creds`                |

### Common override variables

| Variable         | Default       | Notes                                                |
|------------------|---------------|------------------------------------------------------|
| `N`              | `1`           | Replica count for deploy/scale/test                 |
| `TAG`            | `latest`      | Image tag (default matches `k8s/bin/images-load.sh`)|
| `REGISTRY`       | *(empty)*     | e.g. `ghcr.io/me`, `localhost:5000`, or empty       |
| `PULL_POLICY`    | auto          | `Never` for kind, `IfNotPresent` for prod           |
| `TEAMS_NS`       | `teams-agent` | Override namespace (for multi-cluster setups)       |

## 6. Reference — `k8s/bin/setup.sh` subcommands

`setup.sh` is what the Makefile wraps. You can call it directly
if you need finer control:

```bash
k8s/bin/setup.sh verify
k8s/bin/setup.sh install N=3
k8s/bin/setup.sh upgrade N=10
k8s/bin/setup.sh uninstall
k8s/bin/setup.sh template N=3 --set pairs.image.pullPolicy=IfNotPresent
k8s/bin/setup.sh connect ls
k8s/bin/setup.sh connect 0 cdp
k8s/bin/setup.sh creds-seed k8s/.env.creds
k8s/bin/setup.sh test 3
```

| Subcommand      | Purpose                                                              |
|-----------------|----------------------------------------------------------------------|
| `create`        | Create local kind cluster                                          |
| `delete`        | Tear down the cluster                                              |
| `verify`        | Prerequisite check                                                  |
| `registry`      | Deploy in-cluster `registry:2`                                    |
| `registry-down` | Remove the in-cluster registry                                     |
| `load`          | Build + push + `kind load`                                          |
| `rebuild`       | Build images locally                                               |
| `install N=N`   | `helm install`                                                      |
| `upgrade N=N`   | `helm upgrade`                                                      |
| `uninstall`     | `helm uninstall`                                                    |
| `template N=N`  | `helm template`                                                     |
| `lint`          | `helm lint`                                                         |
| `connect`       | `connect.sh` wrapper (URLs, port-forward, list)                    |
| `creds-seed`    | Render `--set-json creds.perPair=...` from `k8s/.env.creds`         |
| `test N=N`      | Run smoke + pcap checks                                            |
| `all`           | `verify` + `load`                                                   |
| `status`        | Cluster + per-pair services status                                 |
| `help`          | This table                                                          |

---

## 7. Observability

### Smoke test (recommended after every deploy/scale)

```bash
make test N=3
# → 8 checks per pair (Ready, CDP, env, NodePort, 3 PVCs, secret match)
```

For one pair: `k8s/tests/smoke.sh` (direct, no Makefile).

### pcap check (informational)

```bash
# After starting a real capture (tool net --start --interface eth0),
# pcap-check confirms the pcap file exists and is non-empty.
k8s/tests/pcap-check.sh 3 --verbose
```

### Container logs

```bash
# Tail the last 100 lines of one container
make logs-agent N=0          # agent container (chromium, tshark, x11vnc, ...)
make logs-mgmt  N=0          # management container (Pi + tools)

# Or directly:
kubectl -n teams-agent logs teams-agent-0 -c agent     --tail=200
kubectl -n teams-agent logs teams-agent-0 -c management --tail=200
```

### Persistent state

Each pair's state lives in its three PVCs:

```bash
# Where are the PVCs mounted on the host (for kind)?
for pv in $(kubectl -n teams-agent get pvc -o jsonpath='{range .items[*]}{.spec.volumeName}{"\n"}{end}'); do
    kubectl get pv "$pv" -o jsonpath='{.spec.hostPath.path}' 2>/dev/null && echo "  ← $pv"
done
# On the kind node, the path is /var/local-path-provisioner/<pvc-uuid>_teams-agent_<vol>-<pod>
```

The per-pair `data/` PVC holds:
- `chromium-profile/` — login cookies, history
- `transcripts/`      — Vosk transcripts from the listener

The `captures/` PVC holds:
- `teams_<timestamp>.pcap` — tshark captures (only with `--interface eth0`)
- `*.png`                 — screenshots from `tool capture`

The `logs/` PVC holds:
- `entrypoint.log`
- `chromium/`, `tshark/`, `xvfb.log`, `x11vnc.log`, `novnc.log`, `forwarder.log`

---

## 8. Troubleshooting

### 8.1 Pod stuck in `Pending`

```bash
kubectl -n teams-agent describe pod teams-agent-0 | grep -A 5 Events
# Common causes:
#  - "0/N nodes are available: 1 node(s) had untolerated taint"
#     → chart adds control-plane tolerations by default. Verify values.yaml
#       `scheduling.tolerations` is being rendered (helm template).
#  - "Insufficient cpu/memory"
#     → raise resources.limits in values.yaml, or scale down `pairs.replicas`.
#  - "PodMetrics unavailable"
#     → metrics-server not installed (not used in our chart, can ignore).
```

### 8.2 Pod in `ImagePullBackOff`

```bash
kubectl -n teams-agent describe pod teams-agent-0 | grep -A 3 "Failed.*pull"
# Common causes:
#  - Image not in kind containerd:
#      kind load docker-image --name teams-test teams-agent:latest
#  - ImagePullPolicy=Never but image tag is wrong (e.g. tag=9a18895
#    but kind only has :latest). Use TAG=latest or rebuild the image.
#  - In-cluster registry not yet reachable:
#      kubectl -n registry port-forward svc/registry 5000:5000 &
#  - Wrong REGISTRY env var (chart references a registry the cluster
#    can't reach).
```

### 8.3 tshark keeps restarting (veth dead code)

The entrypoint's `start_tshark` tries `veth0-host` first (the
docker-compose-era interface), which doesn't exist in K8s. The
fallback is the pod's main interface (`eth0`), but it also
captures with the default filter — so the tshark process exits
and the supervisor restarts it in a loop.

**Symptoms:** `tshark died; restarting` repeating every 5 s in the
agent container logs; `pcap-check` shows empty pcaps.

**Workaround for real captures:** use the `tool net` workflow with
`--interface eth0` — that takes a different code path and works
correctly. The default entrypoint capture will be removed when we
delete the dead `veth0-host` code (tracked as a follow-up).

### 8.4 `make test` fails with "pod not found"

The cluster may have been torn down between deploy and test. Verify:

```bash
kubectl config current-context         # should be kind-teams-test
kubectl get nodes                       # at least one Ready
kubectl -n teams-agent get pods         # should show teams-agent-N
```

If the cluster is missing, recreate it: `make create`.

### 8.5 Per-pair creds out of sync

```bash
# What the Secret says
kubectl -n teams-agent get secret teams-agent-0-creds -o jsonpath='{.data.TEAMS_EMAIL}' | base64 -d

# What the running chromium has
kubectl -n teams-agent exec teams-agent-0 -c agent -- \
  /bin/sh -c "tr '\0' '\n' < /proc/\$(pgrep -f chromium | head -1)/environ | grep TEAMS_EMAIL"

# If they differ, the pod was started before the Secret was updated.
# Force a restart:
kubectl -n teams-agent delete pod teams-agent-0
```

### 8.6 `kubectl exec` times out inside the pod

If `kubectl exec` hangs, the pod may be in a CrashLoopBackOff or
the container has a startup probe failure:

```bash
kubectl -n teams-agent describe pod teams-agent-0 | grep -E "State:|Reason:|Message:" | head -10
kubectl -n teams-agent logs teams-agent-0 -c agent --previous --tail=50
```

### 8.7 `make deploy` fails with "INSTALLATION FAILED: context deadline exceeded"

Helm's `--wait` timed out waiting for pods to be Ready. Most
common cause: image not yet in kind containerd. Re-run `make load`
or check the pod status with `kubectl -n teams-agent get pods`.

For other Pod-level failures, see section 8.1.

### 8.8 Image hash drift between Docker and kind

When you rebuild an image (`make rebuild`), the new image has a
new sha256. kind may still serve the old image from containerd's
cache, even if the host Docker has the new one.

Symptoms: a code change to `entrypoint.sh` doesn't take effect.

```bash
# Verify what's in Docker
docker images teams-agent --format "{{.ID}}\t{{.CreatedSince}}"

# Verify what's in kind containerd
docker exec teams-test-control-plane ctr -n k8s.io images ls | grep teams-agent

# Force a re-import
kind load docker-image --name teams-test teams-agent:latest
# Restart all pods
kubectl -n teams-agent rollout restart statefulset teams-agent
```

---

## 9. Migration from docker-compose

If you have a running `docker-compose` deployment:

1. **Move persistent data** to K8s PVCs:
   - chromium profile → `data-teams-agent-0/chromium-profile/`
   - captures → `captures-teams-agent-0/`
2. **Update tooling**: tools that did `docker exec teams-agent …`
   now need `kubectl exec -n teams-agent teams-agent-0 -c agent -- …`
   or use `env.bash` auto-detection (K8s mode = `kubectl exec`).
3. **Set per-pair creds**: copy `k8s/.env.creds.example` to
   `k8s/.env.creds` and fill in (one block per pair you want
   independent logins for).
4. **Network access**: docker-compose used `localhost:9222` (single
   port). K8s uses per-pod NodePorts (`:30200+idx`). Update
   scripts to use `make connect N=0` to find the right URL.
5. **Test the migration** with `make test` — it verifies both
   intra-pod CDP and host-side NodePort.

The docker-compose path is intentionally preserved for single-node
dev; this is *additive*, not a replacement.

---

## 10. Production considerations

Items deliberately deferred from the v1 chart (each is a
follow-up task, not a blocker for dev):

- **StorageClass**: chart uses dynamic PVC provisioning. For
  multi-zone HA, pin via `topologyConstraints` and use a
  zone-aware StorageClass (EBS gp3, GCE PD, Longhorn).
- **RBAC**: chart creates a `ServiceAccount` but no Role/RoleBinding.
  For least-privilege, grant only `get/list/watch` on pods in the
  namespace (the tool layer needs this for `kubectl exec`).
- **PodDisruptionBudget**: add `minAvailable: 1` to prevent
  voluntary disruption of all pairs at once during node drains.
- **NetworkPolicy**: deny cross-pod traffic; only intra-pod
  `localhost` is needed. The chart doesn't render a NetworkPolicy yet.
- **Resource requests/limits**: the chart has reasonable defaults
  (~1.5 GiB/pair). Tune via `resources.agent` / `resources.management`
  based on actual usage.
- **ImagePullSecrets**: for ECR/GCR/ACR, create a `Secret` of type
  `docker-registry` and reference it in `pairs.image.pullSecrets`.
- **HPA / VPA**: pairs are not interchangeable (each has its own
  Teams account), so HPA doesn't fit. Scale manually via
  `make scale N=N`. If you need autoscaling, scale the StatefulSet
  via a custom controller that updates the chart's `creds.perPair[]`
  in lockstep.
- **Backup**: each pair's `data/` PVC is the source of truth for
  login state. Snapshot via your StorageClass's snapshot API
  (e.g. `VolumeSnapshot` for CSI drivers).

---

## 11. See also

- **`docs/plans/k8s-scaling-plan.md`** — design rationale (why this
  topology, why StatefulSet, why per-pod Services, why projected
  volumes for Phase P6)
- **`docs/plans/k8s-implementation.md`** — phase-by-phase changelog
- **`k8s/README.md`** — quick reference for the `k8s/` directory
- **`Makefile`** — every target with example usage
- **`k8s/bin/setup.sh` (help)** — every subcommand
- **`k8s/tests/smoke.sh` / `pcap-check.sh`** — health checks