# Makefile — operator wrappers for the Teams-agent K8s deploy.
#
# Goal: a single set of commands that lets a new operator go from a
# fresh checkout to N running pairs without remembering which
# `k8s/bin/setup.sh` subcommand does what.
#
# Workflow:
#   make load                    # rebuild + push images
#   make deploy N=5               # bring up 5 pairs
#   make status                   # see what's running
#   make connect N=0              # print URLs for pair 0
#   make shell N=0                # exec into pair 0's management container
#   make scale N=10               # scale to 10 pairs
#   make teardown                 # remove everything (DESTRUCTIVE)
#
# All targets forward to k8s/bin/setup.sh, so there's no duplicated
# logic — if setup.sh learns a new flag, the Makefile inherits it.

# ---------------------------------------------------------------------------
# Configuration (override with `make deploy REGISTRY=... N=...`)
# ---------------------------------------------------------------------------
CHART    := k8s/chart
NS       := teams-agent
# Default to :latest so it matches what `k8s/bin/images-load.sh` pushes
# to the registry and what `kind load docker-image` puts in containerd.
# Override for production: `make deploy N=5 TAG=v0.2.0`
TAG      ?= latest
N        ?= 1
# Default to no registry. The chart then uses bare image names
# (`teams-agent:latest`, `teams-management:latest`) and `make load`
# only does `kind load docker-image`. No external registry required.
# Override for any registry-backed cluster:
#   make deploy N=5 REGISTRY=ghcr.io/myorg
#   REGISTRY=localhost:5000  (in-cluster, after `k8s/bin/setup.sh registry`)
REGISTRY ?=
# For kind-based local testing, the kubelet cannot reach the in-cluster
# registry for image pulls (see k8s/README.md §2 "Lessons learned"). We
# rely on `kind load docker-image` to seed the images, then tell the
# chart to never re-pull. Override this for production clusters:
#   make deploy N=5 PULL_POLICY=IfNotPresent
PULL_POLICY ?= Never

# ---------------------------------------------------------------------------
# Stub targets — let users write `make connect N=0 cdp` without Make
# complaining that "cdp" has no rule. The actual values are extracted
# via $(filter-out $@,$(MAKECMDGOALS)) in the connect recipe below.
# ---------------------------------------------------------------------------
.PHONY: cdp vnc novnc all
cdp vnc novnc all:
	@:

.PHONY: creds-seed
creds-seed: ## Print the --set creds.perPair flag derived from k8s/.env.creds.
	@cat k8s/.env.creds >/dev/null 2>&1 || { echo "ERROR: k8s/.env.creds not found. Copy k8s/.env.creds.example first." >&2; exit 1; }
	k8s/bin/setup.sh creds-seed

# ---------------------------------------------------------------------------
# Default target: show help.
# ---------------------------------------------------------------------------
.PHONY: help
.DEFAULT: help

help: ## Show this help.
	@awk 'BEGIN {FS = ":.*##"; printf "Usage: make <target> [VAR=VALUE...]\n\nTargets:\n"} \
	     /^[a-zA-Z_-]+:.*##/ {printf "  \033[36m%-12s\033[0m  %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
.PHONY: load rebuild verify
load: ## Build + push both images with TAG (defaults to 'latest').
	REGISTRY=$(REGISTRY) TAG=$(TAG) k8s/bin/setup.sh load $(TAG)

rebuild: ## Build images locally without pushing (faster iteration).
	k8s/bin/setup.sh rebuild $(TAG)

verify: ## Cluster prerequisite checks (kubectl / StorageClass / RBAC / NET_ADMIN).
	k8s/bin/setup.sh verify

# ---------------------------------------------------------------------------
# Cluster lifecycle
# ---------------------------------------------------------------------------
.PHONY: create delete registry
create: ## Create a local kind test cluster (with NodePort 30200-30899 mapped).
	k8s/bin/setup.sh create

delete: ## Tear down the local kind cluster (DESTRUCTIVE).
	k8s/bin/setup.sh delete

registry: ## Deploy the in-cluster registry:2 (Strategy B).
	k8s/bin/setup.sh registry

# ---------------------------------------------------------------------------
# Helm chart operations (the main scaling UX)
# ---------------------------------------------------------------------------
.PHONY: deploy upgrade scale uninstall lint template
deploy: ## Deploy N pairs (default N=1). Override with `make deploy N=5`.
	REGISTRY=$(REGISTRY) k8s/bin/setup.sh install N=$(N) \
	    --set pairs.image.tag=$(TAG) \
	    --set pairs.image.pullPolicy=$(PULL_POLICY) \
	    --wait --timeout 180s

upgrade: ## Helm upgrade with the same defaults as deploy.
	REGISTRY=$(REGISTRY) k8s/bin/setup.sh upgrade N=$(N) \
	    --set pairs.image.pullPolicy=$(PULL_POLICY) \
	    --wait --timeout 180s

scale: ## Scale to N pairs (e.g. make scale N=10).
	REGISTRY=$(REGISTRY) k8s/bin/setup.sh upgrade N=$(N) \
	    --reuse-values \
	    --set pairs.image.pullPolicy=$(PULL_POLICY) \
	    --wait --timeout 180s

uninstall: ## Helm uninstall (keeps PVCs and the cluster).
	k8s/bin/setup.sh uninstall

lint: ## helm lint (validate the chart).
	k8s/bin/setup.sh lint

template: ## helm template — render the chart without applying.
	k8s/bin/setup.sh template N=$(N)

# ---------------------------------------------------------------------------
# Day-to-day operations
# ---------------------------------------------------------------------------
.PHONY: status connect shell
status: ## List all pairs with their Ready status.
	k8s/bin/setup.sh connect ls

test: ## Run smoke + pcap-check tests against the deployed cluster.
	k8s/bin/setup.sh test $(N)

connect: ## Print URLs for pair N. Optional service arg: cdp|vnc|novnc|all.
	@svc="$(filter-out $@,$(MAKECMDGOALS))"; \
	if [ -z "$$svc" ]; then svc=all; fi; \
	k8s/bin/setup.sh connect $(N) $$svc

shell: ## Exec into the management container of pair N (default N=0).
	kubectl -n $(NS) exec -it teams-agent-$(N) -c management -- bash

logs-agent: ## Tail the agent container logs for pair N (default N=0).
	kubectl -n $(NS) logs -f teams-agent-$(N) -c agent --tail=100

logs-mgmt: ## Tail the management container logs for pair N (default N=0).
	kubectl -n $(NS) logs -f teams-agent-$(N) -c management --tail=100

# ---------------------------------------------------------------------------
# File ops
# ---------------------------------------------------------------------------
# Copy a host file into a pod container.
#
# Usage: make copy <host_file> <pod_idx> <container> <pod_path>
#   e.g.  make copy script.md     0 management /app/script.md
#         make copy run_script.sh 0 management /app/run_script.sh
#         make copy tools/foo.py  2 agent      /app/tools/foo.py
#
# Honors TEAMS_RELEASE_NAME (defaults to "teams-agent") so non-default
# helm releases work. The trailing `%:` rule silently absorbs the
# positional args so Make doesn't complain about unknown targets.
.PHONY: copy
# Use `kubectl exec ... cat > file` (not `kubectl cp`) because kubectl cp
# runs an internal tar that fails its post-extract `chown 1000` step on
# overlayfs containers and reports a non-zero exit even though the file
# actually landed. Streaming via stdin to `cat` is clean. We chmod +x
# after writing if the host file is executable, so scripts land ready-to-run.
copy: ## Copy a host file into a pod: make copy <host_file> <pod_idx> <container> <pod_path>.
	@args="$(filter-out $@,$(MAKECMDGOALS))"; \
	set -- $$args; \
	HOST_FILE="$$1"; \
	POD_IDX="$$2"; \
	CONTAINER="$$3"; \
	POD_PATH="$$4"; \
	if [ -z "$$HOST_FILE" ] || [ -z "$$POD_IDX" ] || \
	   [ -z "$$CONTAINER" ] || [ -z "$$POD_PATH" ]; then \
	    echo "Usage: make copy <host_file> <pod_idx> <container> <pod_path>" >&2; \
	    echo "  e.g.  make copy script.md 0 management /app/script.md" >&2; \
	    exit 2; \
	fi; \
	if [ ! -f "$$HOST_FILE" ]; then \
	    echo "ERROR: host file '$$HOST_FILE' not found." >&2; \
	    exit 2; \
	fi; \
	RELEASE="$${TEAMS_RELEASE_NAME:-teams-agent}"; \
	POD="$${RELEASE}-$${POD_IDX}"; \
	if ! kubectl -n $(NS) get pod "$$POD" >/dev/null 2>&1; then \
	    echo "ERROR: pod '$$POD' not found in namespace '$(NS)'." >&2; \
	    echo "       Available pairs:" >&2; \
	    kubectl -n $(NS) get pods -l app=teams-agent -o name 2>/dev/null \
	        | sed 's/^/         /' >&2; \
	    exit 2; \
	fi; \
	echo "==> kubectl -n $(NS) exec -i $$POD -c $$CONTAINER -- sh -c 'cat > $$POD_PATH' < $$HOST_FILE"; \
	CHMOD=""; \
	if [ -x "$$HOST_FILE" ]; then CHMOD=" && chmod +x '$$POD_PATH'"; fi; \
	kubectl -n $(NS) exec -i "$$POD" -c "$$CONTAINER" -- \
	    sh -c "cat > '$$POD_PATH'$$CHMOD" < "$$HOST_FILE" && \
	echo "==> done. Verify with:" && \
	echo "    kubectl -n $(NS) exec $$POD -c $$CONTAINER -- ls -la $$POD_PATH"

.PHONY: pull
# Pull a file from a pod container to the host.
#
# Usage: make pull <pod_idx> <container> <pod_path> <host_path>
#   e.g.  make pull 0 management /app/run_script.sh     scripts/from_pod.sh
#         make pull 2 agent      /data/transcripts/foo.txt transcripts/foo.txt
#
# If <host_path> is an existing directory or ends with '/', the source
# basename is appended (so `make pull 0 management /app/run_script.sh ./`
# writes ./run_script.sh). Honors TEAMS_RELEASE_NAME (defaults to
# "teams-agent"). The trailing `%:` rule silently absorbs the positional
# args so Make doesn't complain.
#
# Data flows OUT of the container via `kubectl exec ... cat <path>` (no
# `kubectl cp` here, because we don't need a tar pipe just to read a
# file — and `cat` streams cleanly over the exec channel for any size
# that fits in memory, which covers all our log/script use cases).
pull: ## Pull a file from a pod: make pull <pod_idx> <container> <pod_path> <host_path>.
	@args="$(filter-out $@,$(MAKECMDGOALS))"; \
	set -- $$args; \
	POD_IDX="$$1"; \
	CONTAINER="$$2"; \
	POD_PATH="$$3"; \
	HOST_PATH="$$4"; \
	if [ -z "$$POD_IDX" ] || [ -z "$$CONTAINER" ] || \
	   [ -z "$$POD_PATH" ] || [ -z "$$HOST_PATH" ]; then \
	    echo "Usage: make pull <pod_idx> <container> <pod_path> <host_path>" >&2; \
	    echo "  e.g.  make pull 0 management /app/run_script.sh scripts/from_pod.sh" >&2; \
	    exit 2; \
	fi; \
	RELEASE="$${TEAMS_RELEASE_NAME:-teams-agent}"; \
	POD="$${RELEASE}-$${POD_IDX}"; \
	if ! kubectl -n $(NS) get pod "$$POD" >/dev/null 2>&1; then \
	    echo "ERROR: pod '$$POD' not found in namespace '$(NS)'." >&2; \
	    echo "       Available pairs:" >&2; \
	    kubectl -n $(NS) get pods -l app=teams-agent -o name 2>/dev/null \
	        | sed 's/^/         /' >&2; \
	    exit 2; \
	fi; \
	DEST="$$HOST_PATH"; \
	case "$$DEST" in */) DEST="$$DEST$$(basename "$$POD_PATH")" ;; esac; \
	if [ -d "$$DEST" ]; then DEST="$$DEST/$$(basename "$$POD_PATH")"; fi; \
	mkdir -p "$$(dirname "$$DEST")" || { echo "ERROR: cannot create dir for '$$DEST'" >&2; exit 2; }; \
	echo "==> kubectl -n $(NS) exec $$POD -c $$CONTAINER -- cat $$POD_PATH > $$DEST"; \
	kubectl -n $(NS) exec "$$POD" -c "$$CONTAINER" -- \
	    cat "$$POD_PATH" > "$$DEST" && \
	echo "==> done. $$(wc -c < "$$DEST" | tr -d ' ') bytes written to $$DEST"

# ---------------------------------------------------------------------------
# Teardown
# ---------------------------------------------------------------------------
.PHONY: teardown
teardown: ## Helm uninstall + delete PVCs (DESTRUCTIVE — keeps cluster).
	k8s/bin/setup.sh uninstall
	kubectl delete pvc -n $(NS) -l app=teams-agent --ignore-not-found

teardown-all: ## Delete PVCs + cluster (very DESTRUCTIVE).
	k8s/bin/setup.sh uninstall || true
	kubectl delete pvc -n $(NS) -l app=teams-agent --ignore-not-found || true
	k8s/bin/setup.sh delete

# Catch-all so unknown targets don't error out.
%:
	@: