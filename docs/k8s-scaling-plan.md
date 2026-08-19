# Kubernetes scaling plan for the Teams AI Agent stack

> **TL;DR.** Yes — the current 2-container stack maps cleanly to a single
> Kubernetes **Pod with two containers** that share a network namespace,
> a `StatefulSet` for stable identity per stack, and per-pod `Services`
> for external CDP / VNC access. The four-pattern "I want to talk to
> N independent stacks at once" is exactly what `StatefulSet` +
> headless Service was designed for. Single-node clusters (k3s, k8s on
> one host) cover the use case without distributed storage; multi-node
> clusters require NFS / Longhorn / similar for the per-stack persistent
> volumes.

---

## 1. Why it's a good fit

| docker-compose concept | K8s equivalent | Status |
|---|---|---|
| 2 services per stack, both on `agent-net` | **Pod** with 2 containers, shared netns | ✅ direct |
| `container_name`, `hostname` | Pod name + container name (in `metadata`, `spec`) | ✅ direct |
| `cap_add: NET_ADMIN` | `securityContext.capabilities.add: [NET_ADMIN]` | ✅ direct |
| `volumes: ./captures:/captures` (hostPath) | `PersistentVolumeClaim` (`hostPath` single-node, `ReadWriteMany` storage for multi-node) | ⚠ needs storage choice |
| `ports: 9222:9222` (host-published) | per-pod `Service` of type `NodePort` or `LoadBalancer` | ⚠ needs port-allocation strategy |
| `networks.agent-net.ipv4_address: 172.27.0.2` | NOT NEEDED — pods share netns, talk via `localhost` | ✅ simplify |
| `TEAMS_DOCKER_CONTAINER=teams-agent` | `kubectl exec -n <ns> <pod> -c agent -- ...` | ⚠ tool-layer change |
| `restart: unless-stopped` | StatefulSet's default `restartPolicy: Always` | ✅ direct |
| `build:` blocks | pre-built images in a registry (or `kind load docker-image` for single-node kind) | ⚠ only for multi-node clusters |
| `image: teams-agent:latest` (shared, reused) | `image: <registry>/teams-agent:<tag>` in container spec (when registry is set) | ✅ direct |
| `depends_on: agent` (start ordering) | `readinessProbe` on agent's CDP + Pi agent waits | ✅ direct |
| bind-mounted `./tools`, `./config` (baked-in via Dockerfile) | same — baked into image at build time | ✅ unchanged |
| per-instance `AGENT_ID` env | `valueFrom: fieldRef { fieldPath: metadata.name }` | ✅ direct |

What changes for K8s is mostly **packaging and addressing**, not runtime
semantics. The entrypoint, the browser, the CDP forwarder, the tshark
capture, the PulseAudio virtual mic, the Xvfb/x11vnc/noVNC pipeline —
all of that runs unchanged inside the containers.

---

## 2. The scaling model

A "stack" = one **Pod** with two **containers**:

```
┌─────────────────────── teams-agent-pod-N ───────────────────────────┐
│                                                                     │
│   ┌─── container: agent ──────────┐   ┌─── container: management ─┐ │
│   │ Chromium 131                   │   │ Python 3.11 + Node 22     │ │
│   │ Xvfb + x11vnc + noVNC          │   │ Pi agent + `tool` CLI     │ │
│   │ PulseAudio (virtual_mic sink)  │◄─►│ (CDP, captures, audit)    │ │
│   │ tshark                         │   │                           │ │
│   │ entrypoint.sh (supervisor)     │   │                           │ │
│   │                                │   │                           │ │
│   │ listens on:                    │   │ talks to agent via        │ │
│   │  - 127.0.0.1:9223 (CDP)        │   │  - http://localhost:9222   │ │
│   │  - :99 (X11 unix socket)       │   │    (CDP forwarder)        │ │
│   │  - :5900 (x11vnc)              │   │                           │ │
│   │  - :6080 (websockify/noVNC)    │   │                           │ │
│   └────────────────────────────────┘   └───────────────────────────┘ │
│                                                                     │
│   shared: netns (localhost), emptyDir /tmp/pulse, emptyDir /tmp/xvfb │
└─────────────────────────────────────────────────────────────────────┘
            ▲                                       ▲
            │                                       │
            │ Per-pod Service:                       │ Per-pod Service:
            │  NodePort 30222→9222 (CDP)             │  NodePort 30090→5900 (VNC)
            │                                       │  NodePort 30080→6080 (noVNC)
            │                                       │
            └─────────────── external (host) ────────┘
```

Scaling knobs:

- `replicas: 4` in the StatefulSet → 4 pods (`teams-agent-0`..`-3`).
- Each pod gets a stable DNS name (`<pod>.<svc>.<ns>.svc.cluster.local`).
- Each pod's CDP / VNC / noVNC are reachable from outside via predictable
  NodePorts.

---

## 2.5 Per-pod network capture interfaces

This is a substantive architectural question, so it gets its own section
instead of being buried in "decision points".

### 2.5.1 What the current docker-compose setup actually does

The `entrypoint.sh` tries to create an in-container veth pair
(`veth0-host` ↔ `veth0-teams`, IPs `10.200.200.1/24` and `10.200.200.2/24`)
and tells tshark to listen on `veth0-host`. That code path:

- Was originally intended to put Chromium into a separate netns where
  `veth0-host` would be its only egress, giving tshark a clean capture
  point.
- **Doesn't actually achieve isolation today.** AGENTS.md is explicit:
  "in practice the kernel doesn't allow `unshare -n` under Docker's
  default seccomp profile. The container runs Chromium in its main netns,
  and tshark captures on the default-route interface (`eth0`)."
- The `start_tshark()` function falls back from `veth0-host` to
  `eth0` (and ultimately to `any`) if the veth pair isn't usable. So
  in practice, **every docker-compose instance captures on its eth0**
  with a `not arp and not icmp` BPF filter.

The veth pair is essentially decorative today — it gives a stable name
to look for, but not isolation.

### 2.5.2 What K8s gives you for free

**Each K8s pod has its own network namespace.** That netns boundary is
the isolation boundary. Pod N's `eth0` and pod M's `eth0` are completely
separate interfaces from the kernel's point of view.

So when you scale to 4 pods and run `tshark -i eth0` inside each one,
you automatically get:

- Per-stack isolated capture — pod N's pcap contains only pod N's traffic.
- Independent PCAP files per stack, no interleaving.
- Independent teardown / rotation — restarting pod N's capture doesn't
  affect pod M.

This is **better than today**, where each docker-compose stack happens
to capture only its own eth0 (because Docker's bridge namespace gives
each container its own netns) but you had to manually point tshark at
the right interface inside each one.

### 2.5.3 The complication: the management container

Within one Pod, the `agent` and `management` containers share the netns
(by design — that's how they reach each other via `localhost`). So tshark
on the pod's `eth0` captures **both** containers' traffic:

- Agent's traffic: Chromium's WebRTC, Teams HTTPS, OpenAI API calls from
  the agent process (if any).
- Management's traffic: CDP loopback to `localhost:9222`, OpenAI API
  calls from Pi, outbound HTTP for `npm install` / image pulls (at
  startup only).

In practice, the management container's outgoing traffic is small and
distinguishable, so the default `not arp and not icmp` filter plus a
filter for `not host 127.0.0.1` is usually sufficient. But it's not
*clean*.

### 2.5.4 Three options for cleaner per-stack capture

#### Option A — Status quo + BPF (default; no extra infra)

Keep the current architecture (1 pod = 2 containers, tshark on eth0).
Sharpen the BPF filter so the management container's noise is excluded:

```
# in start_tshark(), replace:
#   -f "${TEAMS_CAPTURE_FILTER:-not arp and not icmp}"
# with:
#   -f "$TEAMS_CAPTURE_FILTER"
# and set per-pod via env / ConfigMap:
not (arp or icmp or icmp6) \
and not host 127.0.0.1 \
and not host 169.254.169.254 \      # link-local / node metadata
and not (port 9250 or port 9251)    # OpenAI control plane if pinned
```

**Pros:** zero new infrastructure, works today.
**Cons:** not zero-noise; you still see Pi agent's API calls in the
PCAP.

#### Option B — Dedicated capture interface per pod via Multus + macvlan (clean)

Install [Multus CNI](https://github.com/k8snetworkplumbingwg/multus-cni)
plus a `macvlan` sub-CNI. Give each pod a *second* interface
(`net1` / `capture0`) defined as a `macvlan` slave of the pod's primary
eth0, with **no IP address and no default route**. tshark listens on
`net1` in promiscuous mode.

```
┌─ pod N network namespace ────────────────────────────┐
│                                                       │
│   eth0   <── CNI default, has IP, default route       │
│           used by both agent + management containers  │
│                                                       │
│   net1   <── macvlan slave of eth0, NO IP, NO route   │
│           tshark listens here in promiscuous mode     │
│           sees the same L2 frames as eth0             │
│                                                       │
│   any    <── captures everything on every iface       │
└───────────────────────────────────────────────────────┘
```

Multus annotation on the pod:

```yaml
metadata:
  annotations:
    k8s.v1.cni.cncf.io/networks: |
      [{"name": "capture-iface",
        "interface": "net1",
        "ips": []}]
```

**Pros:** truly passive capture with zero impact on the pod's networking;
the macvlan slave sees the same L2 frames as eth0 but the pod's
iptables rules never see the captured traffic (because it's a passive
listener, not a routed interface).
**Cons:** requires Multus + macvlan CNIs in the cluster (k3s doesn't
ship these by default; one-line install).

#### Option C — Host-side veth tap (most production-grade)

Every K8s pod's traffic traverses a host-side veth pair. On the host,
pod N's veth is something like `veth-abc123`. You run a host-side
`DaemonSet` (or a sidecar with hostPath access) that does:

```
# enumerate per-pod veths via the kubelet's
# /var/lib/cni/<net>/<pod-uid> symlinks or the CNI's introspection API
tshark -i veth-abc123 -w /captures/pod-N.pcap
```

This captures traffic **before** the pod's iptables rules, so you see
exactly what crossed the pod boundary — including dropped packets, NAT
translations, etc.

**Pros:** the "right" place to capture; what WireShark-in-the-middle
would see; works across any CNI.
**Cons:** node-local (each node runs its own DaemonSet), more moving
parts, requires DaemonSet + RBAC.

### 2.5.5 Recommendation

**Start with Option A** for the first K8s iteration (Phase 2). It's
zero-cost and sufficient for most debugging. **Plan for Option B**
when you need clean per-browser-only capture (e.g. when you want to
analyse Teams WebRTC SRTP streams without the Pi agent's noise mixed in).

Option C is the right answer if you ever need to debug the pod
boundary itself (e.g. "did the cluster's network policy drop this
packet?").

### 2.5.6 What this means for the existing veth-pair code

Once you're on K8s, the `veth0-host` / `veth0-teams` code in
`entrypoint.sh` is dead code that lies about the architecture. In the
K8s phase, delete those lines and let `start_tshark()` go straight to
the pod's main interface. You keep the `TEAMS_CAPTURE_FILTER` env var
but lose the `TEAMS_IFACE` / `TEAMS_IFACE_INSIDE` / `TEAMS_IFACE_OUTSIDE`
trio (or keep them as harmless no-ops).

---

## 3. Decision points and recommendations

### 3.1 Pod vs 2 pods

**Recommend: one Pod, two containers.** The two services need shared
filesystem (`/tmp/pulse` for the PulseAudio unix socket, `/tmp/.X11-unix`
for Xvfb, persistent captures/logs/data) and shared localhost. Splitting
into 2 pods forces you to expose every internal port as a Service, which
adds latency, IP flapping on restart, and DNS caching headaches. The
docker-compose design intentionally put both on the same network and
that translates to "same pod" in K8s.

### 3.2 Deployment vs StatefulSet

**Recommend: StatefulSet.**

- Stable pod identity (`teams-agent-0`, `-1`, `-2`, `-3`) — needed for
  predictable Service routing, predictable CDP port allocation, and for
  the host-side `tool` dispatcher to address each stack by name.
- Stable per-pod `PersistentVolumeClaim` (each stack's `captures/`,
  `logs/`, `data/` stay attached even after a pod reschedules to another
  node).
- Ordered startup/shutdown (pod `N+1` waits for `N` to be Ready).

The only stateful things we actually need are the volumes; the rest of
the rationale is "predictable names are nicer than `name-5f7b-abcde`".

### 3.3 Single-node vs multi-node

**Recommend: start with single-node (k3s on the existing host).**

- Single-node → `hostPath` PVs work, no distributed FS needed.
- 4 stacks × ~1.5 GB RAM = ~6 GB. Comfortable on one machine.
- Single-node k3s is one command: `curl -sfL https://get.k3s.io | sh -`.

For multi-node later: switch to Longhorn (built into k3s) or NFS.

### 3.4 Image registry

**Default: no external registry.** The chart uses bare image names
(`teams-agent:latest`, `teams-management:latest`); `make load` only
does `kind load docker-image`. This is sufficient for single-node
kind and any cluster that pre-loads images into its nodes.

- Single-node kind: `kind load docker-image teams-agent:latest` —
  no registry needed, works offline.
- Multi-node clusters (kind, kubeadm, EKS, GKE, …): pods need to
  pull from a registry that all nodes can reach. Two options:
  - **In-cluster registry** (cleanest for self-contained dev):
    `k8s/bin/setup.sh registry` deploys `registry:2`, then push to
    `localhost:5000` (after port-forward) or `registry.registry.svc:5000`
    from inside the cluster.
  - **External registry** (cleanest for prod): Docker Hub, GHCR,
    ECR, GCR, ACR. Override `REGISTRY=<your-registry>` before
    `make deploy`.
- Simplest escape hatch: every kubelet can also `docker load` /
  `ctr import` images, but that's per-node and doesn't scale.

### 3.5 Port allocation strategy for external access

Two patterns work. **Recommend pattern A** for ≤8 pods (matches the
"4 pods" use case cleanly).

**Pattern A: per-pod Service with deterministic NodePort**

For pod index `N`, allocate:
- CDP NodePort: `30200 + N` (30200..30203 for 4 pods) → 9222
- VNC NodePort: `30500 + N` → 5900
- noVNC NodePort: `30800 + N` → 6080

Pros: predictable, easy to script, no port conflicts between pods.
Cons: requires `N` to be known at templating time (Helm `range`,
Kustomize patches, or `for` loop in shell).

**Pattern B: single Service, dynamic NodePort**

One Service per port type with `clusterIP: None` (headless) +
auto-assigned NodePorts. Reachability: `<node-ip>:<random-nodeport>`,
discoverable via `kubectl get svc`.

Pros: works for arbitrary replica counts.
Cons: NodePort numbers move on restart, making automation harder.

For the "talk to pod 0/1/2/3 by name" use case, **pattern A** is the
right tool.

### 3.6 The `tools/network_capture.py` problem

It shells out to `docker exec teams-agent ...`. In K8s this becomes
`kubectl exec -n teams-agent teams-agent-0 -c agent -- ...`.

**Recommend: add a runtime mode-switch** to the tool.

```python
DOCKER_MODE = os.environ.get("TEAMS_DOCKER_MODE", "compose")  # "compose" | "k8s"
DOCKER_CONTAINER = os.environ.get("TEAMS_DOCKER_CONTAINER", "teams-agent")
K8S_POD = os.environ.get("TEAMS_K8S_POD", "teams-agent-0")
K8S_NAMESPACE = os.environ.get("TEAMS_K8S_NAMESPACE", "teams-agent")

def _docker_exec(cmd):
    if DOCKER_MODE == "k8s":
        return ["kubectl", "exec", "-n", K8S_NAMESPACE, K8S_POD, "-c", "agent", "--", *cmd]
    return ["docker", "exec", "-i", DOCKER_CONTAINER, *cmd]
```

The auto-detect at the top of `env.bash` already handles "which CDP_URL
am I talking to"; a sibling helper `_detect_docker_mode()` can default
`TEAMS_DOCKER_MODE=k8s` if `KUBERNETES_SERVICE_HOST` is set in the
environment.

### 3.7 The "bake or mount" choice for `/etc/pulse`

`entrypoint.sh` writes `/etc/pulse/daemon.conf.d/teams.conf` and
`/etc/pulse/default.pa.d/teams-virtual-mic.pa` at startup. In a
read-only-rootfs container (the K8s default), this fails.

**Recommend: bake the files into the image.** Move the contents of
`write_pulse_config()` into `Dockerfile` as `COPY` commands. The
runtime becomes immutable + restartable + safer.

### 3.8 Credentials

`TEAMS_EMAIL` / `TEAMS_PASSWORD` should be K8s `Secret`s, optionally
one Secret per stack (different accounts) or shared (same account).

**Recommend:** one Secret per stack, named like `teams-agent-0-creds`,
so each pod mounts its own. The StatefulSet's per-pod identity maps
naturally to per-pod secrets via `volumeClaimTemplates` or a
sidecar templating pattern.

### 3.9 Tooling on the host

The host still wants to `source env.bash && tool browser --check` and
have it Just Work for any pod. Options:

- **Per-stack `env.bash`** — same trick we used for instance #2 in
  docker-compose: each project tree has an `env.bash` whose auto-detect
  probes the right CDP URL.
- **A `kubectl-pi` plugin** — `kubectl pi connect teams-agent-2` shells
  into the management container and runs `tool browser --check` there.
- **`kubectl port-forward`** for ad-hoc access from the host
  (`kubectl port-forward teams-agent-2 9222:9222` then `CDP_URL=http://localhost:9222 tool browser --check`).

**Recommend: a small wrapper script `bin/connect.sh`** that:

1. Reads `$1` as pod index (e.g. `2` → `teams-agent-2`).
2. Picks the right NodePort and either `kubectl port-forward`s or
   prints the `<node-ip>:<port>` URL.
3. Optionally exec's into the management container with the right
   env vars set (`CDP_URL=http://localhost:9222`, `TEAMS_DOCKER_MODE=k8s`,
   `TEAMS_K8S_POD=teams-agent-2`).

---

## 4. Concrete deliverables

A new top-level layout (additive; docker-compose path stays working for
local development):

```
Teams-bot/
├── docker-compose.yml              ← unchanged; still used for dev
├── docs/
│   └── k8s-scaling-plan.md         ← this document
│
├── k8s/                            ← new
│   ├── README.md                   ← operator runbook
│   ├── base/
│   │   ├── kustomization.yaml      ← aggregates base resources
│   │   ├── namespace.yaml          ← namespace: teams-agent
│   │   ├── statefulset.yaml        ← teams-agent StatefulSet
│   │   ├── headless-svc.yaml       ← headless Service for stable DNS
│   │   ├── per-pod-services.yaml   ← rendered N=4 by kustomize or helm
│   │   ├── configmap.yaml          ← non-secret config (filters, etc.)
│   │   ├── secret.yaml             ← TEAMS_EMAIL / TEAMS_PASSWORD (template)
│   │   ├── pvc-template.yaml       ← volumeClaimTemplate (captures/logs/data)
│   │   └── rbac.yaml               ← ServiceAccount + perms for kubectl-exec
│   ├── overlays/
│   │   ├── single-node-hostpath/   ← dev: hostPath PVs, 4 replicas
│   │   │   ├── kustomization.yaml
│   │   │   └── pv-hostpath.yaml
│   │   ├── single-node-longhorn/   ← prod single-node w/ Longhorn
│   │   │   ├── kustomization.yaml
│   │   │   └── storageclass.yaml
│   │   └── multi-node-nfs/         ← prod multi-node w/ NFS
│   │       ├── kustomization.yaml
│   │       └── pv-nfs.yaml
│   ├── bin/
│   │   ├── images-load.sh          ← docker save → ctr import (k3s) / skopeo
│   │   ├── connect.sh              ← pod-index → URL helper
│   │   └── teardown.sh             ← clean removal
│   └── tests/
│       └── smoke.sh                ← `for N in 0..3; do curl CDP; done`
│
├── docker/                         ← Dockerfile changes
│   ├── Dockerfile                  ← bake /etc/pulse config (no more runtime writes)
│   └── Dockerfile.management       ← unchanged
│
└── tools/
    └── network_capture.py          ← + TEAMS_DOCKER_MODE=k8s branch
```

### 4.1 The `StatefulSet` skeleton (illustrative, not yet final)

```yaml
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: teams-agent
  namespace: teams-agent
spec:
  serviceName: teams-agent          # headless service for stable DNS
  replicas: 4                       # the "how many stacks" knob
  selector:
    matchLabels:
      app: teams-agent
  template:
    metadata:
      labels:
        app: teams-agent
    spec:
      serviceAccountName: teams-agent
      shareProcessNamespace: false  # each container keeps its own PID ns
      terminationGracePeriodSeconds: 30
      securityContext:
        # NET_ADMIN so the entrypoint can build the veth pair for tshark.
        # NOT privileged; we explicitly do NOT need SYS_ADMIN.
        capabilities:
          add: ["NET_ADMIN"]
          drop: ["ALL"]
      containers:
        - name: agent
          image: <REGISTRY>/teams-agent:<TAG>   # registry tag; for kind leave bare 'teams-agent'
          ports:
            - name: cdp
              containerPort: 9222              # forwarded 9223 -> 9222
            - name: cdp-internal
              containerPort: 9223
            - name: vnc
              containerPort: 5900
            - name: novnc
              containerPort: 6080
          env:
            - name: AGENT_ID
              valueFrom: { fieldRef: { fieldPath: metadata.name } }
            - name: POD_NAMESPACE
              valueFrom: { fieldRef: { fieldPath: metadata.namespace } }
            - name: CDP_PORT
              value: "9222"
            - name: CDP_INTERNAL_PORT
              value: "9223"
            - name: VNC_DISPLAY
              value: ":99"
            # ... rest as in docker-compose, but lifted from there ...
          readinessProbe:
            httpGet:
              path: /json/version
              port: cdp
            initialDelaySeconds: 10
            periodSeconds: 5
          resources:
            requests: { cpu: "500m", memory: "1Gi" }
            limits:   { cpu: "2",    memory: "3Gi" }
          volumeMounts:
            - name: data
              mountPath: /data
            - name: logs
              mountPath: /logs
            - name: captures
              mountPath: /captures
            - name: pulse-runtime
              mountPath: /tmp/pulse          # emptyDir shared with management
            - name: x11-runtime
              mountPath: /tmp/.X11-unix      # emptyDir shared
            - name: creds
              mountPath: /etc/teams-creds
              readOnly: true
        - name: management
          image: <REGISTRY>/teams-management:<TAG>   # registry tag; for kind leave bare 'teams-management'
          env:
            - name: AGENT_ID
              valueFrom: { fieldRef: { fieldPath: metadata.name } }
            - name: CDP_URL
              value: "http://localhost:9222"   # same pod, localhost
            - name: TEAMS_DOCKER_MODE
              value: "k8s"
            - name: TEAMS_K8S_POD
              valueFrom: { fieldRef: { fieldPath: metadata.name } }
            - name: TEAMS_K8S_NAMESPACE
              valueFrom: { fieldRef: { fieldPath: metadata.namespace } }
            - name: TEAMS_DOCKER_CONTAINER
              valueFrom: { fieldRef: { fieldPath: metadata.name } }
            # ... OPENAI_API_KEY, TEAMS_EMAIL/PASSWORD from Secret ...
          resources:
            requests: { cpu: "200m", memory: "512Mi" }
            limits:   { cpu: "1",    memory: "2Gi" }
          volumeMounts:
            - name: data
              mountPath: /data
            - name: logs
              mountPath: /logs
            - name: captures
              mountPath: /captures
            - name: pulse-runtime
              mountPath: /tmp/pulse
            - name: creds
              mountPath: /etc/teams-creds
              readOnly: true
      volumes:
        - name: pulse-runtime
          emptyDir: {}
        - name: x11-runtime
          emptyDir: {}
  volumeClaimTemplates:              # one PVC per pod per stack
    - metadata: { name: data }
      spec:
        accessModes: ["ReadWriteOnce"]
        storageClassName: <chosen>    # hostpath / longhorn / nfs
        resources: { requests: { storage: 5Gi } }
    - metadata: { name: logs }
      spec:
        accessModes: ["ReadWriteOnce"]
        storageClassName: <chosen>
        resources: { requests: { storage: 2Gi } }
    - metadata: { name: captures }
      spec:
        accessModes: ["ReadWriteOnce"]
        storageClassName: <chosen>
        resources: { requests: { storage: 10Gi } }
```

### 4.2 Per-pod Services (one Service per pod, per port group)

```yaml
# per pod, generated by Kustomize patch / Helm range:
apiVersion: v1
kind: Service
metadata:
  name: teams-agent-2-cdp       # {{ pod.name }}-cdp
  namespace: teams-agent
spec:
  type: NodePort
  selector:
    statefulset.kubernetes.io/pod-name: teams-agent-2
  ports:
    - name: cdp
      port: 9222
      targetPort: cdp           # 9222
      nodePort: 30202           # 30200 + index 2
```

The exact nodePort scheme and the way to render N copies depends on the
overlay strategy (Kustomize `components/` patch per index, or Helm
`range`). Both work; pick one.

---

## 5. Implementation phases

### Phase 0 — feasibility (no code changes; 1 hour)

- Confirm k3s installs cleanly on the host (`curl -sfL
  https://get.k3s.io | sh -`).
- Confirm the existing `teams-agent:latest` and `teams-management:latest`
  images exist (`docker images | grep teams`).
- Confirm ~6 GB headroom (4 pods × 1.5 GB) in the host's RAM.

### Phase 1 — K8s-cleanup of the images (½ day)

1. Move the contents of `entrypoint.sh::write_pulse_config()` into
   `Dockerfile` so the runtime container has a read-only rootfs.
2. Make `entrypoint.sh` tolerate `XDG_RUNTIME_DIR` being non-default
   (k8s pods often use `/tmp`).
3. Verify the image still starts and Chromium still launches inside a
   single-container `docker run` (regression check).
4. Tag & push to a local registry (`registry:2` container or `ctr
   import`).

### Phase 2 — minimal K8s manifest (1 day)

1. Create `k8s/base/` with: namespace, headless service, StatefulSet
   (replicas=1, hostPath storage).
2. Create `k8s/overlays/single-node-hostpath/` with the storage class +
   kustomization.
3. Apply, wait for `Ready`, `kubectl exec teams-agent-0 -c agent --
   curl -s http://localhost:9222/json/version | head` → Chromium
   reachable.
4. From the host: `kubectl port-forward teams-agent-0 9222:9222 &
   CDP_URL=http://localhost:9222 tool browser --check` → ✅

### Phase 3 — multi-stack & per-pod services (1 day)

1. Add per-pod Services for CDP/VNC/noVNC.
2. Render with Kustomize `components/teams-agent-N.yaml` or with a
   small `bin/gen-services.sh` that loops.
3. Add `bin/connect.sh` that takes a pod index, prints the
   `<node-ip>:<nodeport>` triplet, and optionally port-forwards.
4. Smoke test: connect to 4 pods simultaneously from 4 host shells,
   run `tool browser --check` in each.

### Phase 4 — K8s-mode tool layer (½ day)

1. Add `TEAMS_DOCKER_MODE` env to `tools/network_capture.py` (compose
   vs k8s).
2. Auto-detect via `KUBERNETES_SERVICE_HOST` in `env.bash`.
3. Update `env.bash` `_detect_cdp_url()` to probe the new per-pod
   NodePorts (e.g. `localhost:30200..30203`).
4. Optionally: a `bin/pi-shell.sh` that exec's into the management
   container with the right env so Pi can `tool` directly inside the
   pod.

### Phase 5 — production hardening (1-2 days, optional for v1)

1. Resource limits, HPA on CPU (not on memory — Chromium is greedy).
2. PodDisruptionBudget (`minAvailable: 1`).
3. NetworkPolicy allowing only the management container in the same
   pod to reach the agent's CDP (deny cross-pod access).
4. Prometheus metrics endpoint on the agent (CDP already exposes one).
5. Replace hostPath with Longhorn or NFS for HA.

---

## 6. Risks & open questions

| Risk | Mitigation |
|---|---|
| **Each stack is ~1.5 GB RAM.** 4 stacks = 6 GB + k3s/system overhead. Verify headroom. | Set explicit `resources.limits` per container so a runaway Chromium can't OOM the node. |
| **`hostPath` PVs are node-local.** A pod rescheduled to another node loses access to its `data/`. | For dev, `nodeName` pin in the StatefulSet template. For prod, use Longhorn / NFS. |
| **`ip link add` may still fail under k8s seccomp**, same as docker-compose. Already worked around in `entrypoint.sh` by capturing on the default-route iface as a fallback. | Verified path: don't rely on the veth pair; let the entrypoint's `CAP_IFACE` fallback take over (eth0 in the pod's netns). |
| **NodePort range collisions** if other workloads use 30200-30203. | Choose NodePorts explicitly and document them. If clashes, move the offset. |
| **Each pod runs its own PulseAudio daemon.** Fine in terms of CPU/RAM but the in-pod default sink name `virtual_mic` is repeated. Not a bug, but worth documenting. | Same as today; no change needed. |
| **`tools/network_capture.py` `docker exec` doesn't exist in K8s.** | Phase 4 above — k8s-mode branch. |
| **Image registry on a fresh node.** Single-node k3s can use `ctr import` from `docker save`. Multi-node needs an actual registry. | Single-node first; add registry before scaling out. |
| **`bind` mounts of host paths in `docker-compose.yml` (e.g. `./docs`, `./.pi`)** don't translate. K8s needs these either baked into the image or mounted as ConfigMaps / projected volumes. | Bake them into `teams-management` image (already the case for `tools/` and `config/`). `.pi/` and `docs/` are reference materials for the Pi agent; either bake or mount as ConfigMap. |
| **Per-pod capture isolation** — see section 2.5. The veth pair trick is decorative; on K8s the pod netns boundary IS the isolation, but management container's traffic is mixed in. | Start with Option A (sharper BPF); upgrade to Option B (Multus) when needed. |

---

## 7. References

- [K8s docs: Pods](https://kubernetes.io/docs/concepts/workloads/pods/)
- [K8s docs: StatefulSets](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/)
- [K8s docs: Pod security standards — Baseline](https://kubernetes.io/docs/concepts/security/pod-security-standards/#baseline)
- [k3s single-node install](https://docs.k3s.io/quick-start)
- [Longhorn distributed block storage](https://longhorn.io/)
- [Multus CNI](https://github.com/k8snetworkplumbingwg/multus-cni)
- The current project tree: `../Teams-bot/{docker-compose.yml,entrypoint.sh,Dockerfile,tools/_cdp.py,tools/network_capture.py,env.bash}`
- The current 2-instance setup: `../Teams-bot-2/docker-compose.yml` (shares the same image; that's why the K8s plan is cheap — one image, N pods)

---

## 8. Implementation status

This design has been fully implemented in the current repo.

**All 8 phases done (P0–P8):**

| Phase | Deliverable | Status |
|-------|-------------|--------|
| P0 | Cluster lifecycle + image load (no external registry required) | ✅ |
| P1 | Image hardening (PulseAudio baked in) | ✅ |
| P2 | Helm chart (`k8s/chart/`) | ✅ |
| P3 | Per-pod NodePort Services + `bin/connect.sh` | ✅ |
| P4 | `Makefile` with canonical operator UX | ✅ |
| P5 | Tool-layer K8s mode (`env.bash` + `network_capture.py`) | ✅ |
| P6 | Per-pair Secrets (multi-account support) | ✅ |
| P7 | Smoke tests + pcap-check | ✅ |
| P8 | `docs/k8s-runbook.md` operator documentation | ✅ |

**Where to go from here:**

- **`docs/k8s-runbook.md`** — the operator-facing how-to (quickstart,
  architecture, workflows, troubleshooting). Read this to deploy.
- **`docs/plans/k8s-implementation.md`** — phase-by-phase changelog of
  what was built and why. Read this to understand the code.
- **`k8s/README.md`** — concise reference for the `k8s/` directory.
- **`Makefile`** — every operator target, in one place.