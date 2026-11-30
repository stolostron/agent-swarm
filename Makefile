# ──────────────────────────────────────────────────────────────
#  Swarmer — Makefile
# ──────────────────────────────────────────────────────────────
#  Variables (override on the command line or in .env)
# ──────────────────────────────────────────────────────────────
-include .env
# Record whether IMAGE_REF was explicitly supplied (including through .env).
DEPLOY_IMAGE_OVERRIDE := $(if $(filter undefined,$(origin IMAGE_REF)),,1)

# Container image settings
IMAGE        ?= swarmer
IMAGE_TAG    ?= local
REGISTRY     ?=
LOCAL_IMAGE_REF = $(IMAGE):$(IMAGE_TAG)
PUSH_IMAGE_REF = $(REGISTRY)/$(IMAGE):$(IMAGE_TAG)
# Registry deploys use the pushed manifest digest; kind overrides IMAGE_REF locally.
IMAGE_REF    ?= $(shell python3 scripts/image_release.py read-digest IMAGE_DIGEST 2>/dev/null)

# docker or podman
CONTAINER_CMD ?= podman

# Agent tool image (overridable via .env or command line)
AGENT_IMAGE_OPENCODE ?=
export AGENT_IMAGE_OPENCODE

# Kubernetes
NAMESPACE            ?= swarmer
KIND_CLUSTER         ?= swarmer
KIND_IMAGE_REF       ?=
OPENSHIFT_OAUTH_URL  ?=
SWARMER_HOST         ?=

# Port-forward ports
LOCAL_PORT      ?= 8080
OS_LOCAL_PORT   ?= 17671

# User token duration
TOKEN_DURATION ?= 8h

# agent-containers build defaults (registry + image tag — checked in)
AC_DEFAULTS ?= .push-defaults

# OpenShell gateway
OPENSHELL_VERSION        ?= 0.1.10
AGENT_SANDBOX_VERSION    ?= v1.0.8
OPENSHELL_NAMESPACE      ?= openshell
OPENSHELL_TLS_DIR        ?= auth/openshell
# Default size of the workspace PVC (backing each sandbox's /sandbox mount) at the
# OpenShell gateway level. Distinct from the sandbox pod's ephemeral-storage COMPUTE
# resource, which is hardcoded to 10Gi in openshell_client.create_sandbox() (ACM-39804)
# and not configurable via this variable. Override with OPENSHELL_WORKSPACE_STORAGE=<val>
# if needed. `make deploy` applies this on every run — first install (--install) or
# in-place upgrade (--reuse-values) — via helm; only newly created sandbox PVCs pick
# up a changed value.
OPENSHELL_WORKSPACE_STORAGE ?= 10Gi

# ──────────────────────────────────────────────────────────────
#  Phony targets
# ──────────────────────────────────────────────────────────────
.PHONY: setup-secret user-token api-info mcp-setup update-deps grant-workspace grant-workspace-access grant-workspace-create \
        dev lint helm-lint test smoke-test-jira \
        sync-images image-build image-push \
        deploy _deploy-resolved delete connect mcp-setup mcp-api mcp-url api-url openshell-register connect-openshell status \
        kind-deploy _kind-deploy-resolved _kind-deploy-cluster-resolved kind-delete kind-destroy test-e2e-kind \
        help

# ──────────────────────────────────────────────────────────────
#  Developer tooling
# ──────────────────────────────────────────────────────────────

update-deps:  ## Fetch the latest stable OpenShell dependencies and update pins
	$(eval LATEST_OPENSHELL := $(shell curl -fsSL https://pypi.org/pypi/openshell/json | jq -r '.info.version // empty'))
	$(eval LATEST_AGENT_SANDBOX := $(shell curl -fsSL 'https://api.github.com/repos/kubernetes-sigs/agent-sandbox/releases?per_page=20' | jq -r '[.[] | select(.prerelease == false and .draft == false)][0].tag_name // empty'))
	$(if $(strip $(LATEST_OPENSHELL)),,$(error Failed to fetch latest OpenShell version - aborting without modifying files))
	$(if $(strip $(LATEST_AGENT_SANDBOX)),,$(error Failed to fetch latest Agent Sandbox version - aborting without modifying files))
	@echo "$(LATEST_OPENSHELL)" | grep -Eq '^[0-9]+(\.[0-9]+)+([a-zA-Z0-9_.-]+)?$$' || \
	  (echo "Error: invalid OpenShell version format: $(LATEST_OPENSHELL)" >&2 && exit 1)
	@echo "$(LATEST_AGENT_SANDBOX)" | grep -Eq '^v?[0-9]+(\.[0-9]+)+([a-zA-Z0-9_.-]+)?$$' || \
	  (echo "Error: invalid Agent Sandbox version format: $(LATEST_AGENT_SANDBOX)" >&2 && exit 1)
	@curl -fsI "https://github.com/kubernetes-sigs/agent-sandbox/releases/download/$(LATEST_AGENT_SANDBOX)/sandbox.yaml" >/dev/null 2>&1 || \
	 (echo "Error: sandbox.yaml not found for Agent Sandbox $(LATEST_AGENT_SANDBOX)" >&2 && exit 1)
	@echo "OpenShell: $(OPENSHELL_VERSION) -> $(LATEST_OPENSHELL)"
	@echo "Agent Sandbox: $(AGENT_SANDBOX_VERSION) -> $(LATEST_AGENT_SANDBOX)"
	@# Portable in-place edit: GNU sed's `-i` and BSD/macOS sed's `-i` take backup-suffix
	@# arguments differently (BSD requires `-i ''`), and `\s` is a GNU-only escape that
	@# BSD sed silently fails to match. Use a temp-file swap + POSIX [[:space:]] instead
	@# so this works identically on both.
	@sed 's/^OPENSHELL_VERSION[[:space:]]*?= .*/OPENSHELL_VERSION        ?= $(LATEST_OPENSHELL)/' Makefile > Makefile.tmp && mv Makefile.tmp Makefile
	@sed 's/^AGENT_SANDBOX_VERSION[[:space:]]*?= .*/AGENT_SANDBOX_VERSION    ?= $(LATEST_AGENT_SANDBOX)/' Makefile > Makefile.tmp && mv Makefile.tmp Makefile
	@sed 's/^openshell[=><].*$$/openshell==$(LATEST_OPENSHELL)     # OpenShell sandbox SDK; update with make update-deps/' requirements.txt > requirements.txt.tmp && mv requirements.txt.tmp requirements.txt

sync-images:  ## Sync AGENT_IMAGE_OPENCODE in .env from ../agent-containers .push-defaults
	@test -f $(AC_DEFAULTS) || (echo "$(AC_DEFAULTS) not found — create/update .push-defaults first" && exit 1)
	$(eval AC_REGISTRY := $(shell grep '^REGISTRY=' $(AC_DEFAULTS) | cut -d= -f2-))
	$(eval AC_TAG      := $(shell grep '^IMAGE_TAG=' $(AC_DEFAULTS) | cut -d= -f2-))
	@test -n "$(AC_REGISTRY)" -a -n "$(AC_TAG)" || (echo "Error: REGISTRY or IMAGE_TAG missing from $(AC_DEFAULTS)" && exit 1)
	@echo "$(AC_REGISTRY)" | grep -Eq '^[A-Za-z0-9.:_/-]+$$' || \
	  (echo "Error: REGISTRY in $(AC_DEFAULTS) contains unsupported characters" >&2 && exit 1)
	@echo "$(AC_TAG)" | grep -Eq '^[A-Za-z0-9._-]+$$' || \
	  (echo "Error: IMAGE_TAG in $(AC_DEFAULTS) contains unsupported characters" >&2 && exit 1)
	@echo "Syncing agent image → $(AC_REGISTRY)/opencode:$(AC_TAG)"
	@if [ -f .env ]; then \
	  umask 077; \
	  grep -q "^AGENT_IMAGE_OPENCODE=" .env || echo "AGENT_IMAGE_OPENCODE=" >> .env; \
	  sed "s|^AGENT_IMAGE_OPENCODE=.*|AGENT_IMAGE_OPENCODE=$(AC_REGISTRY)/opencode:$(AC_TAG)|" .env > .env.tmp \
	    && mv .env.tmp .env \
	    && echo "✓ Updated .env" \
	    || (echo "Error: failed to update .env" >&2 && exit 1); \
	else \
	  echo "  (no .env found — skipped; run 'cp .env.example .env' first if you need one)"; \
	fi
	@# NOTE: .env.example is committed and must never contain a real registry/image
	@# reference (Sensitive Data Policy) — .push-defaults is developer-local and
	@# often points at a personal registry, so it is intentionally NOT synced here.

setup-secret:  ## Generate a new SWARMER_SECRET_KEY and save to auth/secret.key
	@mkdir -p auth
	@python3 -c "import os,base64; print(base64.urlsafe_b64encode(os.urandom(32)).decode())" > auth/secret.key
	@echo "Secret key written to auth/secret.key"

user-token:  ## Issue a login token for a K8s user  (SA_USER=alice, TOKEN_DURATION=8h)
	@test -n "$(SA_USER)" || (echo "Usage: make user-token SA_USER=<name>" && exit 1)
	@kubectl create serviceaccount $(SA_USER) -n $(NAMESPACE) \
	  --dry-run=client -o yaml | kubectl apply -f - > /dev/null
	@echo ""
	@echo "Token for '$(SA_USER)' (valid $(TOKEN_DURATION)):"
	@echo "──────────────────────────────────────────────────"
	@kubectl create token $(SA_USER) -n $(NAMESPACE) --duration=$(TOKEN_DURATION)
	@echo "──────────────────────────────────────────────────"
	@echo "Paste this token into the Swarmer login page."
	@echo "'$(SA_USER)' logs in as: system:serviceaccount:$(NAMESPACE):$(SA_USER)"
	@echo "Grant workspace access via the UI: workspace -> Members tab -> Add Member -> that username"
	@echo "(or POST /api/v1/workspaces/<id>/members {\"user_id\": \"system:serviceaccount:$(NAMESPACE):$(SA_USER)\"})"

api-info: export _NAMESPACE := $(value NAMESPACE)
api-info:  ## Display Swarmer API URL, current user token, and opencode.json snippet
	@python3 scripts/mcp_setup.py --print-only --namespace "$${_NAMESPACE:-swarmer}"

mcp-setup: export _TOKEN := $(value TOKEN)
mcp-setup: export _URL := $(value URL)
mcp-setup: export _NAMESPACE := $(value NAMESPACE)
mcp-setup:  ## Configure opencode.json for Agent Swarm  (TOKEN=..., URL=...)
	@AGENT_SWARM_API_TOKEN="$${_TOKEN:-$$AGENT_SWARM_API_TOKEN}" AGENT_SWARM_API_URL="$${_URL:-$$AGENT_SWARM_API_URL}" python3 scripts/mcp_setup.py --namespace "$${_NAMESPACE:-swarmer}"

# SA_USER/OIDC_USER/WORKSPACE_NS/NAMESPACE are carried as exported shell env
# vars (not textually substituted into the recipe) and validated against a
# strict allow-list before ever reaching kubectl, so a value containing
# shell metacharacters cannot alter the command that runs.
#
# NOTE: the exported shell variables are deliberately named differently from
# the Make command-line variables they're sourced from (_SA_USER vs SA_USER).
# `target: export SA_USER := $(value SA_USER)` (i.e. reusing the same name)
# creates a self-referential target-specific variable that shadows the
# global SA_USER while evaluating its own right-hand side, causing GNU Make
# to silently truncate values containing "$(...)" sequences (e.g.
# "alice$(touch /x)" collapses to "alice") *before* our allow-list check
# ever runs. Using a distinct name avoids this Make quirk entirely.

# The SA_USER/OIDC_USER allow-list above permits characters (. _ : @) that
# are NOT valid in a Kubernetes object name (RoleBinding/ClusterRoleBinding
# `metadata.name` must be a DNS-1123 subdomain: lowercase alphanumeric and
# '-' or '.', max 253 chars), and OIDC subjects can be arbitrarily long.
# Rather than use the raw value as the binding name, derive a DNS-safe slug
# and append a short stable hash of the *original* value so distinct inputs
# that collapse to the same slug (e.g. "Alice@x" vs "alice_x") still
# produce distinct, collision-resistant binding names. The raw value is
# still used unmodified as the RBAC subject (--serviceaccount=/--user=).
define K8S_SAFE_NAME_PY
import hashlib, re, sys
prefix, raw = sys.argv[1], sys.argv[2]
slug = re.sub(r"[^a-z0-9-]+", "-", raw.lower()).strip("-")[:32] or "x"
digest = hashlib.sha256(raw.encode()).hexdigest()[:8]
print(f"{prefix}-{slug}-{digest}")
endef
export K8S_SAFE_NAME_PY

# WORKSPACE_NS/NAMESPACE are used as Kubernetes namespace names, which must
# be a valid DNS-1123 label: lowercase alphanumeric or '-', starting and
# ending with an alphanumeric character, max 63 characters. A character-set
# only check (as previously used) still lets through values with leading or
# trailing hyphens (e.g. "-ns" or "ns-") or over-length values, which the
# Kubernetes API would reject anyway but only after invoking kubectl with a
# less helpful error. Enforce the full label format up front instead.
define K8S_DNS_LABEL_CHECK_PY
import re, sys
name, value = sys.argv[1], sys.argv[2]
if not re.fullmatch(r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?", value):
    print(f"Error: {name} must be a valid Kubernetes namespace name (lowercase alphanumeric or '-', must start and end with an alphanumeric character, max 63 characters)", file=sys.stderr)
    sys.exit(1)
endef
export K8S_DNS_LABEL_CHECK_PY

grant-workspace-access: export _SA_USER := $(value SA_USER)
grant-workspace-access: export _OIDC_USER := $(value OIDC_USER)
grant-workspace-access: export _WORKSPACE_NS := $(value WORKSPACE_NS)
grant-workspace-access: export _NAMESPACE := $(value NAMESPACE)
grant-workspace-access:  # [Legacy/optional, hidden from `make help`] K8s namespace RoleBinding — workspace access is now DB-backed, see README.md Access Control (SA_USER=alice OR OIDC_USER=alice, WORKSPACE_NS=my-project)
	@echo "NOTE: Swarmer workspace access is a database ACL (ACM-41659) and no longer reads this"
	@echo "K8s RoleBinding for authorization. Use the Members tab (or POST /api/v1/workspaces/{id}/members)"
	@echo "to grant access instead — see README.md Access Control. Proceeding anyway..."
	@test -n "$$_SA_USER$$_OIDC_USER" || (echo "Usage: make grant-workspace-access SA_USER=<name> WORKSPACE_NS=<ns>  (or OIDC_USER=<name> for OpenShift/OIDC users)" && exit 1)
	@test -z "$$_SA_USER" -o -z "$$_OIDC_USER" || (echo "Error: specify only one of SA_USER or OIDC_USER, not both" && exit 1)
	@test -n "$$_WORKSPACE_NS" || (echo "Usage: make grant-workspace-access SA_USER=<name>|OIDC_USER=<name> WORKSPACE_NS=<ns>" && exit 1)
	@case "$$_SA_USER$$_OIDC_USER" in \
	  *[!A-Za-z0-9._:@-]*) echo "Error: SA_USER/OIDC_USER may only contain letters, digits, and . _ - : @" >&2; exit 1 ;; \
	esac
	@python3 -c "$$K8S_DNS_LABEL_CHECK_PY" WORKSPACE_NS "$$_WORKSPACE_NS"
	@python3 -c "$$K8S_DNS_LABEL_CHECK_PY" NAMESPACE "$$_NAMESPACE"
	@kubectl get clusterrole swarmer-user > /dev/null 2>&1 || \
	  (echo "Error: ClusterRole 'swarmer-user' not found on this cluster." >&2; \
	   echo "The grant would silently do nothing without it. Apply the RBAC manifests first:" >&2; \
	   echo "  kubectl apply -f k8s/swarmer/rbac.yaml" >&2; \
	   echo "(or run 'make deploy', which applies it automatically)" >&2; \
	   exit 1)
	@if [ -n "$$_SA_USER" ]; then \
	  _BIND_NAME=$$(python3 -c "$$K8S_SAFE_NAME_PY" swarmer-user "$$_SA_USER"); \
	  kubectl create rolebinding "$$_BIND_NAME" \
	    --clusterrole=swarmer-user \
	    --serviceaccount="$$_NAMESPACE:$$_SA_USER" \
	    --namespace="$$_WORKSPACE_NS" \
	    --dry-run=client -o yaml | kubectl apply -f -; \
	  echo "$$_SA_USER (ServiceAccount) can now access workspace namespace '$$_WORKSPACE_NS'."; \
	else \
	  _BIND_NAME=$$(python3 -c "$$K8S_SAFE_NAME_PY" swarmer-user "$$_OIDC_USER"); \
	  kubectl create rolebinding "$$_BIND_NAME" \
	    --clusterrole=swarmer-user \
	    --user="$$_OIDC_USER" \
	    --namespace="$$_WORKSPACE_NS" \
	    --dry-run=client -o yaml | kubectl apply -f -; \
	  echo "$$_OIDC_USER (OpenShift/OIDC User) can now access workspace namespace '$$_WORKSPACE_NS'."; \
	fi

grant-workspace-create: export _SA_USER := $(value SA_USER)
grant-workspace-create: export _OIDC_USER := $(value OIDC_USER)
grant-workspace-create: export _NAMESPACE := $(value NAMESPACE)
grant-workspace-create:  # [Legacy/optional, hidden from `make help`] K8s ClusterRoleBinding — set WORKSPACE_CREATE_POLICY instead, see README.md Access Control (SA_USER=alice OR OIDC_USER=alice)
	@echo "NOTE: Swarmer workspace creation is now controlled by SWARMER_WORKSPACE_CREATE_POLICY"
	@echo "(default 'all' — any authenticated user can create a workspace) and"
	@echo "SWARMER_WORKSPACE_ADMIN_USERS/GROUPS — this K8s ClusterRoleBinding is no longer read."
	@echo "See README.md Access Control. Proceeding anyway..."
	@test -n "$$_SA_USER$$_OIDC_USER" || (echo "Usage: make grant-workspace-create SA_USER=<name>  (or OIDC_USER=<name> for OpenShift/OIDC users)" && exit 1)
	@test -z "$$_SA_USER" -o -z "$$_OIDC_USER" || (echo "Error: specify only one of SA_USER or OIDC_USER, not both" && exit 1)
	@case "$$_SA_USER$$_OIDC_USER" in \
	  *[!A-Za-z0-9._:@-]*) echo "Error: SA_USER/OIDC_USER may only contain letters, digits, and . _ - : @" >&2; exit 1 ;; \
	esac
	@python3 -c "$$K8S_DNS_LABEL_CHECK_PY" NAMESPACE "$$_NAMESPACE"
	@kubectl get clusterrole swarmer-workspace-creator > /dev/null 2>&1 || \
	  (echo "Error: ClusterRole 'swarmer-workspace-creator' not found on this cluster." >&2; \
	   echo "The grant would silently do nothing without it. Apply the RBAC manifests first:" >&2; \
	   echo "  kubectl apply -f k8s/swarmer/rbac.yaml" >&2; \
	   echo "(or run 'make deploy', which applies it automatically)" >&2; \
	   exit 1)
	@if [ -n "$$_SA_USER" ]; then \
	  _BIND_NAME=$$(python3 -c "$$K8S_SAFE_NAME_PY" swarmer-workspace-creator "$$_SA_USER"); \
	  kubectl create clusterrolebinding "$$_BIND_NAME" \
	    --clusterrole=swarmer-workspace-creator \
	    --serviceaccount="$$_NAMESPACE:$$_SA_USER" \
	    --dry-run=client -o yaml | kubectl apply -f -; \
	  echo "$$_SA_USER (ServiceAccount) can now create new workspaces (but cannot see others' workspaces without grant-workspace-access)."; \
	else \
	  _BIND_NAME=$$(python3 -c "$$K8S_SAFE_NAME_PY" swarmer-workspace-creator "$$_OIDC_USER"); \
	  kubectl create clusterrolebinding "$$_BIND_NAME" \
	    --clusterrole=swarmer-workspace-creator \
	    --user="$$_OIDC_USER" \
	    --dry-run=client -o yaml | kubectl apply -f -; \
	  echo "$$_OIDC_USER (OpenShift/OIDC User) can now create new workspaces (but cannot see others' workspaces without grant-workspace-access)."; \
	fi

grant-workspace: grant-workspace-access  ## Deprecated alias for grant-workspace-access

dev:  ## Install deps and run development server with auto-reload (uses local kubeconfig)
	pip install -r requirements.txt
	@echo ""
	@echo "╔══════════════════════════════════════════════════════╗"
	@echo "║  Swarmer dev server → http://localhost:8090          ║"
	@echo "╚══════════════════════════════════════════════════════╝"
	@echo ""
	K8S_IN_CLUSTER=false uvicorn swarmer.main:app --host 0.0.0.0 --port 8090 --reload

lint: helm-lint  ## Run application and Helm linters
	ruff check swarmer/

helm-lint:  ## Validate the pinned OpenShell Helm chart
	@set -e; \
	CHART_DIR=$$(mktemp -d); \
	trap 'rm -rf "$$CHART_DIR"' EXIT; \
	helm pull oci://ghcr.io/nvidia/openshell/helm-chart \
		--version $(OPENSHELL_VERSION) --untar --untardir "$$CHART_DIR"; \
	helm lint "$$CHART_DIR/helm-chart" \
		--set agentSandbox.preflight.enabled=false \
		--set server.auth.allowUnauthenticatedUsers=true \
		--set server.drivers.kubernetes.workspaceMode=shared \
		--set server.credentialDrivers.kubernetesSecrets.enabled=false \
		--set server.credentialDrivers.vault.enabled=false \
		--set-string certManager.serverIssuerRef.name= \
		--set server.policyValidationFailureMode=fail_closed \
		--set server.workspaceDefaultStorageSize=$(OPENSHELL_WORKSPACE_STORAGE)

test:  ## Run unit tests (excludes Playwright browser tests)
	python3 -m pip install -q --break-system-packages -e "mcp-server[dev]" 2>/dev/null || python3 -m pip install -q -e "mcp-server[dev]"
	python3 -m pytest tests/ -q --ignore=tests/test_ui_patternfly.py
	python3 -m pytest mcp-server/tests/ -q --rootdir=mcp-server

smoke-test-jira:  ## Run Jira MCP OpenShell e2e smoke test (requires running OpenShell gateway)
	python3 scripts/openshell_jira_smoke_test.py

# ──────────────────────────────────────────────────────────────
#  Container image
# ──────────────────────────────────────────────────────────────

image-build:  ## Build the swarmer image (IMAGE_TAG=local by default)
	@set -e; \
	  AGENT_IMAGE_REF=$$(python3 scripts/resolve_agent_image.py); \
	  echo "Building $(LOCAL_IMAGE_REF) (OpenCode agent: $$AGENT_IMAGE_REF)..."; \
	  $(CONTAINER_CMD) build --build-arg "AGENT_IMAGE_OPENCODE=$$AGENT_IMAGE_REF" \
	    -f Containerfile -t "$(LOCAL_IMAGE_REF)" .

image-push:  ## Push the built tag and record its registry digest (requires REGISTRY=...)
	@test -n "$(REGISTRY)" || (echo "Set REGISTRY=your.registry.example.com" && exit 1)
	@test "$(CONTAINER_CMD)" = podman || (echo "image-push requires podman to capture the registry digest" && exit 1)
	@set -e; DIGEST_FILE=$$(mktemp); trap 'rm -f "$$DIGEST_FILE"' EXIT; \
	$(CONTAINER_CMD) tag "$(LOCAL_IMAGE_REF)" "$(PUSH_IMAGE_REF)"; \
	echo "Pushing $(PUSH_IMAGE_REF)..."; \
	$(CONTAINER_CMD) push --digestfile "$$DIGEST_FILE" "$(PUSH_IMAGE_REF)"; \
	python3 scripts/image_release.py record-push IMAGE_DIGEST "$$DIGEST_FILE" "$(REGISTRY)"; \
	echo "Pushed $(PUSH_IMAGE_REF) ($$(cat "$$DIGEST_FILE"))"

# ──────────────────────────────────────────────────────────────
#  Deploy / Delete  (auto-detects OpenShift vs generic K8s)
# ──────────────────────────────────────────────────────────────

deploy:  ## Deploy Swarmer with the resolved OpenCode image (SILENT=1 for non-interactive)
	@set -e; \
	  AGENT_IMAGE_REF=$$(python3 scripts/resolve_agent_image.py); \
	  $(MAKE) --no-print-directory _deploy-resolved AGENT_IMAGE_OPENCODE="$$AGENT_IMAGE_REF"

_deploy-resolved:
	@if [ -z "$(DEPLOY_IMAGE_OVERRIDE)" ]; then \
	  python3 scripts/image_release.py read-digest IMAGE_DIGEST --repository "$(REGISTRY)" >/dev/null || exit 1; \
	fi
	@test -n "$(IMAGE_REF)" || { echo "Set a valid IMAGE_REF or push an image first" >&2; exit 1; }
	@test -f auth/secret.key || (echo "Run 'make setup-secret' first." && exit 1)
	@echo "Deploying $(IMAGE_REF) → namespace $(NAMESPACE)..."
	@# ── 1. Namespace + RBAC + PVC ──────────────────────────────────────────
	kubectl apply -f k8s/swarmer/namespace.yaml
	kubectl apply -f k8s/swarmer/rbac.yaml
	kubectl apply -f k8s/swarmer/pvc.yaml
	kubectl apply -f k8s/swarmer/configmap.yaml
	@# ── 1.5 Resolve interactive deploy-time settings (persisted in .deploy-defaults) ──
	@set -e; \
	PREV_MAX=$$(grep '^MAX_CONCURRENT_AGENTS=' .deploy-defaults 2>/dev/null | cut -d= -f2 || true); \
	DEF_MAX=$${PREV_MAX:-5}; \
	MAX_VAL="$(MAX_CONCURRENT_AGENTS)"; \
	if [ -z "$$MAX_VAL" ] && [ "$(SILENT)" != "1" ]; then \
	  printf "MAX_CONCURRENT_AGENTS [$$DEF_MAX]: "; \
	  read MAX_INPUT; \
	  MAX_VAL=$${MAX_INPUT:-$$DEF_MAX}; \
	else \
	  MAX_VAL=$${MAX_VAL:-$$DEF_MAX}; \
	fi; \
	if ! echo "$$MAX_VAL" | grep -Eq '^[0-9]+$$'; then \
	  echo "Error: MAX_CONCURRENT_AGENTS must be a number" >&2; \
	  exit 1; \
	fi; \
	grep -v '^MAX_CONCURRENT_AGENTS=' .deploy-defaults 2>/dev/null > .deploy-defaults.tmp || true; \
	echo "MAX_CONCURRENT_AGENTS=$$MAX_VAL" >> .deploy-defaults.tmp; \
	mv .deploy-defaults.tmp .deploy-defaults
	@# ── 2. OpenShell (install if not already present) ──────────────────────
	@echo "$(OPENSHELL_WORKSPACE_STORAGE)" | grep -Eq '^[0-9]+(\.[0-9]+)?[EPTGMK]i?$$' || \
	  (echo "Error: OPENSHELL_WORKSPACE_STORAGE must be a Kubernetes quantity (e.g. 10Gi)" >&2 && exit 1)
	@set -e; \
	HELM_VER=$$(helm version --short 2>/dev/null | sed -n 's/^v\([0-9]*\.[0-9]*\).*/\1/p' | head -1); \
	HELM_MAJOR=$$(echo "$$HELM_VER" | cut -d. -f1); \
	HELM_MINOR=$$(echo "$$HELM_VER" | cut -d. -f2); \
	if [ -z "$$HELM_VER" ] || { [ "$$HELM_MAJOR" -lt 4 ] && { [ "$$HELM_MAJOR" -lt 3 ] || [ "$$HELM_MINOR" -lt 8 ]; }; }; then \
	  echo "Error: Helm 3.8+ required for OCI chart support (found: $$(helm version --short 2>/dev/null || echo 'not installed'))"; \
	  exit 1; \
	fi; \
	if kubectl get crd sandboxes.agents.x-k8s.io > /dev/null 2>&1; then \
	  STORED_VERSIONS=$$(kubectl get crd sandboxes.agents.x-k8s.io -o jsonpath='{.status.storedVersions}'); \
	  if echo "$$STORED_VERSIONS" | grep -q 'v1alpha1'; then \
	    echo "Error: Agent Sandbox v1alpha1 storage must be migrated before upgrading to $(AGENT_SANDBOX_VERSION)." >&2; \
	    echo "       Follow the upstream v1alpha1 → v1beta1 migration guide; direct upgrades from v0.4.x are unsupported." >&2; \
	    exit 1; \
	  fi; \
	fi; \
	MANIFEST_URL="https://github.com/kubernetes-sigs/agent-sandbox/releases/download/$(AGENT_SANDBOX_VERSION)/sandbox.yaml"; \
	kubectl apply -f "$$MANIFEST_URL"; \
	kubectl -n agent-sandbox-system rollout status deployment/agent-sandbox-controller --timeout=5m; \
	if ! helm status openshell -n $(OPENSHELL_NAMESPACE) > /dev/null 2>&1; then \
	  echo "OpenShell not found — installing $(OPENSHELL_VERSION)..."; \
	  kubectl create namespace $(OPENSHELL_NAMESPACE) --dry-run=client -o yaml | kubectl apply -f -; \
	  if command -v oc > /dev/null 2>&1; then \
	    oc adm policy add-scc-to-user anyuid    -z agent-sandbox-controller -n agent-sandbox-system 2>/dev/null || true; \
	    oc adm policy add-scc-to-user anyuid    -z openshell                -n $(OPENSHELL_NAMESPACE) 2>/dev/null || true; \
	    oc adm policy add-scc-to-user anyuid    -z openshell-sandbox        -n $(OPENSHELL_NAMESPACE) 2>/dev/null || true; \
	    oc adm policy add-scc-to-user privileged -z openshell                -n $(OPENSHELL_NAMESPACE) 2>/dev/null || true; \
	    oc adm policy add-scc-to-user privileged -z openshell-sandbox        -n $(OPENSHELL_NAMESPACE) 2>/dev/null || true; \
	  fi; \
	  DOCKER_CONFIG=$$(mktemp -d) helm upgrade --install openshell \
	    oci://ghcr.io/nvidia/openshell/helm-chart \
	    --version $(OPENSHELL_VERSION) \
	    --namespace $(OPENSHELL_NAMESPACE) \
	    --set server.auth.allowUnauthenticatedUsers=true \
	    --set server.drivers.kubernetes.workspaceMode=shared \
	    --set server.credentialDrivers.kubernetesSecrets.enabled=false \
	    --set server.credentialDrivers.vault.enabled=false \
	    --set-string certManager.serverIssuerRef.name= \
	    --set server.policyValidationFailureMode=fail_closed \
	    --set server.workspaceDefaultStorageSize=$(OPENSHELL_WORKSPACE_STORAGE) \
	    --wait --timeout 5m; \
	  echo "✓ OpenShell $(OPENSHELL_VERSION) installed (workspaceDefaultStorageSize=$(OPENSHELL_WORKSPACE_STORAGE))."; \
	else \
	  echo "OpenShell already installed — applying workspaceDefaultStorageSize=$(OPENSHELL_WORKSPACE_STORAGE) \
and pinned version $(OPENSHELL_VERSION) with chart defaults..."; \
	  CHART_MANIFEST=$$(mktemp); \
	  trap 'rm -f "$$CHART_MANIFEST"' EXIT; \
	  DOCKER_CONFIG=$$(mktemp -d) helm template openshell \
	    oci://ghcr.io/nvidia/openshell/helm-chart \
	    --version $(OPENSHELL_VERSION) \
	    --namespace $(OPENSHELL_NAMESPACE) \
	    --set agentSandbox.preflight.enabled=false \
	    --set server.auth.allowUnauthenticatedUsers=true \
	    --set server.drivers.kubernetes.workspaceMode=shared \
	    --set server.credentialDrivers.kubernetesSecrets.enabled=false \
	    --set server.credentialDrivers.vault.enabled=false \
	    --set-string certManager.serverIssuerRef.name= \
	    --set server.policyValidationFailureMode=fail_closed \
	    --set server.workspaceDefaultStorageSize=$(OPENSHELL_WORKSPACE_STORAGE) > "$$CHART_MANIFEST"; \
	  DESIRED_SERVICE_NAME=$$(python3 -c 'import sys, yaml; docs=yaml.safe_load_all(open(sys.argv[1])); print(next(x["spec"]["serviceName"] for x in docs if x and x.get("kind") == "StatefulSet" and x["metadata"].get("name") == "openshell"))' "$$CHART_MANIFEST"); \
	  CURRENT_SERVICE_NAME=$$(kubectl -n $(OPENSHELL_NAMESPACE) get statefulset openshell -o jsonpath='{.spec.serviceName}'); \
	  if [ "$$CURRENT_SERVICE_NAME" != "$$DESIRED_SERVICE_NAME" ]; then \
	    echo "OpenShell StatefulSet serviceName changes from $$CURRENT_SERVICE_NAME to $$DESIRED_SERVICE_NAME; recreating it while retaining its PVCs..."; \
	    RETENTION=$$(kubectl -n $(OPENSHELL_NAMESPACE) get statefulset openshell -o jsonpath='{.spec.persistentVolumeClaimRetentionPolicy.whenDeleted}'); \
	    if [ "$$RETENTION" = "Delete" ]; then \
	      echo "Error: refusing StatefulSet replacement because its PVC retention policy is Delete" >&2; exit 1; \
	    fi; \
	    PVC_NAMES=$$(kubectl -n $(OPENSHELL_NAMESPACE) get statefulset openshell -o json | python3 -c 'import json,sys; s=json.load(sys.stdin); print(" ".join(v["metadata"]["name"] + "-openshell-" + str(i) for v in s["spec"].get("volumeClaimTemplates", []) for i in range(s["spec"].get("replicas", 1))))'); \
	    for PVC in $$PVC_NAMES; do \
	      PVC_PHASE=$$(kubectl -n $(OPENSHELL_NAMESPACE) get pvc "$$PVC" -o jsonpath='{.status.phase}'); \
	      if [ "$$PVC_PHASE" != "Bound" ]; then \
	        echo "Error: refusing StatefulSet replacement because PVC $$PVC is not Bound (phase=$$PVC_PHASE)" >&2; exit 1; \
	      fi; \
	    done; \
	    kubectl -n $(OPENSHELL_NAMESPACE) delete statefulset openshell --cascade=foreground --wait=true; \
	  fi; \
	  DOCKER_CONFIG=$$(mktemp -d) helm upgrade openshell \
	    oci://ghcr.io/nvidia/openshell/helm-chart \
	    --version $(OPENSHELL_VERSION) \
	    --namespace $(OPENSHELL_NAMESPACE) \
	    --reset-values \
	    --set server.auth.allowUnauthenticatedUsers=true \
	    --set server.drivers.kubernetes.workspaceMode=shared \
	    --set server.credentialDrivers.kubernetesSecrets.enabled=false \
	    --set server.credentialDrivers.vault.enabled=false \
	    --set-string certManager.serverIssuerRef.name= \
	    --set server.policyValidationFailureMode=fail_closed \
	    --set server.workspaceDefaultStorageSize=$(OPENSHELL_WORKSPACE_STORAGE) \
	    --wait --timeout 5m; \
	  echo "✓ OpenShell upgraded (version=$(OPENSHELL_VERSION), workspaceDefaultStorageSize=$(OPENSHELL_WORKSPACE_STORAGE))."; \
	  echo "  NOTE: only newly created sandboxes get the new /sandbox PVC size; existing sandboxes are unaffected."; \
	fi; \
	# Grant OpenShift SCCs required for sandbox pods (no-op on plain k8s / if oc is absent) \
	if command -v oc > /dev/null 2>&1; then \
	  oc adm policy add-scc-to-user anyuid    -z agent-sandbox-controller -n agent-sandbox-system 2>/dev/null || true; \
	  oc adm policy add-scc-to-user anyuid    -z openshell         -n $(OPENSHELL_NAMESPACE) 2>/dev/null || true; \
	  oc adm policy add-scc-to-user anyuid    -z openshell-sandbox -n $(OPENSHELL_NAMESPACE) 2>/dev/null || true; \
	  oc adm policy add-scc-to-user privileged -z openshell         -n $(OPENSHELL_NAMESPACE) 2>/dev/null || true; \
	  oc adm policy add-scc-to-user privileged -z openshell-sandbox -n $(OPENSHELL_NAMESPACE) 2>/dev/null || true; \
	  echo "  ✓ OpenShift SCC grants applied (anyuid + privileged for openshell and openshell-sandbox)"; \
	fi
	@# ── 3. Extract OpenShell mTLS certs ────────────────────────────────────
	@mkdir -p $(OPENSHELL_TLS_DIR)
	@kubectl -n $(OPENSHELL_NAMESPACE) get secret openshell-client-tls \
	  -o jsonpath='{.data.ca\.crt}'  | base64 -d > $(OPENSHELL_TLS_DIR)/ca.crt
	@kubectl -n $(OPENSHELL_NAMESPACE) get secret openshell-client-tls \
	  -o jsonpath='{.data.tls\.crt}' | base64 -d > $(OPENSHELL_TLS_DIR)/tls.crt
	@kubectl -n $(OPENSHELL_NAMESPACE) get secret openshell-client-tls \
	  -o jsonpath='{.data.tls\.key}' | base64 -d > $(OPENSHELL_TLS_DIR)/tls.key
	@echo "✓ mTLS certs written to $(OPENSHELL_TLS_DIR)/"
	@# Register / refresh this cluster's OpenShell gateway in the local CLI
	$(MAKE) openshell-register
	@# ── 4. Secrets ─────────────────────────────────────────────────────────
	@# swarmer-secret
	@test -f auth/secret.key
	kubectl create namespace $(NAMESPACE) --dry-run=client -o yaml | kubectl apply -f -
	kubectl create secret generic swarmer-secret \
	  --from-literal=SWARMER_SECRET_KEY=$$(cat auth/secret.key) \
	  -n $(NAMESPACE) --dry-run=client -o yaml | kubectl apply -f -
	@# openshell-tls secret
	@test -f $(OPENSHELL_TLS_DIR)/ca.crt || (echo "OpenShell mTLS certs not found. Run 'make deploy' to install OpenShell first." && exit 1)
	kubectl create secret generic openshell-tls \
	  --from-file=ca.crt=$(OPENSHELL_TLS_DIR)/ca.crt \
	  --from-file=tls.crt=$(OPENSHELL_TLS_DIR)/tls.crt \
	  --from-file=tls.key=$(OPENSHELL_TLS_DIR)/tls.key \
	  -n $(NAMESPACE) --dry-run=client -o yaml | kubectl apply -f -
	@# Generate / refresh OpenShell bearer token
	@TOKEN=$$(python3 scripts/openshell_gen_token.py 2>/dev/null || true); \
	if [ -n "$$TOKEN" ]; then \
	  umask 077; \
	  if [ -f .env ]; then \
	    sed '/^OPENSHELL_BEARER_TOKEN=/d' .env > .env.tmp && mv .env.tmp .env || true; \
	  fi; \
	  echo "OPENSHELL_BEARER_TOKEN=$$TOKEN" >> .env; \
	  echo "✓ OPENSHELL_BEARER_TOKEN refreshed in .env (valid 30 days)"; \
	fi
	@# ── 5. Detect OAuth URL ────────────────────────────────────────────────
	@set -e; \
	OAUTH_URL="$(OPENSHIFT_OAUTH_URL)"; \
	if [ -z "$$OAUTH_URL" ]; then \
	  DETECTED=$$(kubectl get route oauth-openshift -n openshift-authentication \
	    -o jsonpath='{.spec.host}' 2>/dev/null || true); \
	  if [ -n "$$DETECTED" ]; then \
	    OAUTH_URL="https://$$DETECTED"; \
	    echo "Auto-detected OpenShift OAuth URL: $$OAUTH_URL"; \
	  else \
	    if [ "$(SILENT)" != "1" ]; then \
	      printf "OPENSHIFT_OAUTH_URL (leave blank for token-only login): "; \
	      read OAUTH_URL; \
	    fi; \
	  fi; \
	fi; \
	\
	MAX_VAL=$$(grep '^MAX_CONCURRENT_AGENTS=' .deploy-defaults 2>/dev/null | cut -d= -f2); \
	MAX_VAL=$${MAX_VAL:-5}; \
	\
	OPENSHELL_GW=$$(kubectl get svc openshell -n $(OPENSHELL_NAMESPACE) \
	  -o jsonpath='{.metadata.name}.{.metadata.namespace}.svc.cluster.local:{.spec.ports[?(@.appProtocol=="grpc")].port}' \
	  2>/dev/null || true); \
	if [ -z "$$OPENSHELL_GW" ]; then \
	  OPENSHELL_GW="openshell.$(OPENSHELL_NAMESPACE).svc.cluster.local:8080"; \
	fi; \
	\
	DEFAULT_TOOL="opencode"; \
	\
	IS_OCP=$$(kubectl api-resources --api-group=route.openshift.io 2>/dev/null | grep -c routes || true); \
	if [ "$$IS_OCP" -gt 0 ]; then \
	  echo "OpenShift cluster detected — applying OCP resources..."; \
	  kubectl apply -f k8s/openshift/service.yaml; \
	  if [ -n "$(SWARMER_HOST)" ]; then \
	    kubectl apply -f k8s/openshift/route.yaml; \
	    kubectl patch route swarmer -n $(NAMESPACE) --type=merge \
	      -p "{\"spec\":{\"host\":\"$(SWARMER_HOST)\"}}"; \
	  else \
	    kubectl apply -f k8s/openshift/route.yaml; \
	  fi; \
	  ROUTE_HOST="$(SWARMER_HOST)"; \
	  if [ -z "$$ROUTE_HOST" ]; then \
	    for i in $$(seq 1 15); do \
	      ROUTE_HOST=$$(kubectl get route swarmer -n $(NAMESPACE) \
	        -o jsonpath='{.spec.host}' 2>/dev/null); \
	      [ -n "$$ROUTE_HOST" ] && break; \
	      sleep 2; \
	    done; \
	  fi; \
	  if [ -z "$$ROUTE_HOST" ]; then \
	    echo "Error: Route hostname not assigned after 30s."; \
	    echo "       Check: kubectl get route swarmer -n $(NAMESPACE)"; \
	    exit 1; \
	  fi; \
	  sed "s|SWARMER_HOST|$$ROUTE_HOST|g" k8s/openshift/oauth-client.yaml | kubectl apply -f -; \
	  echo "OAuthClient registered → https://$$ROUTE_HOST/auth/callback"; \
	  PULL_POLICY="Always"; \
	  FS_GROUP="1001"; \
	  REDIRECT_URL=""; \
	else \
	  echo "Generic Kubernetes cluster — applying standard resources..."; \
	  kubectl apply -f k8s/swarmer/service.yaml; \
	  ROUTE_HOST=""; \
	  PULL_POLICY="IfNotPresent"; \
	  FS_GROUP=""; \
	  REDIRECT_URL=""; \
	fi; \
	\
	sed "s|SWARMER_IMAGE|$(IMAGE_REF)|g; \
	     s|IMAGE_PULL_POLICY_VALUE|$$PULL_POLICY|g; \
	     /fsGroup: FS_GROUP_VALUE/{ s|FS_GROUP_VALUE|$$FS_GROUP|; /fsGroup: $$/d; }; \
	     s|OPENSHIFT_OAUTH_URL_VALUE|$$OAUTH_URL|g; \
	     s|REDIRECT_BASE_URL_VALUE|$$REDIRECT_URL|g; \
	     s|DEFAULT_AGENT_TOOL_VALUE|$$DEFAULT_TOOL|g; \
	     s|AGENT_IMAGE_OPENCODE_VALUE|$(AGENT_IMAGE_OPENCODE)|g; \
	     s|MAX_CONCURRENT_AGENTS_VALUE|$$MAX_VAL|g; \
	     s|OPENSHELL_GATEWAY_URL_VALUE|$$OPENSHELL_GW|g" \
	  k8s/swarmer/deployment.yaml | kubectl apply -f -
	@# ── 6. Wait for rollout ─────────────────────────────────────────────────
	kubectl rollout status deployment/swarmer -n $(NAMESPACE) --timeout=120s
	@echo ""
	@echo "✓ Swarmer deployed."
	@set -e; \
	ROUTE=$$(kubectl get route swarmer -n $(NAMESPACE) -o jsonpath='{.spec.host}' 2>/dev/null || true); \
	if [ -n "$$ROUTE" ]; then \
	  echo "  Dashboard → https://$$ROUTE"; \
	else \
	  NODE_IP=$$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}' 2>/dev/null); \
	  if [ -z "$$NODE_IP" ]; then \
	    NODE_IP=$$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null); \
	  fi; \
	  if [ -n "$$NODE_IP" ]; then \
	    echo "  Dashboard → http://$$NODE_IP:30080"; \
	  else \
	    echo "  Run 'make connect' to access the dashboard (port-forward to localhost:$(LOCAL_PORT))."; \
	  fi; \
	fi

delete:  ## Remove swarmer and OpenShell from the current kubectl context
	@echo "Removing swarmer from namespace $(NAMESPACE)..."
	kubectl delete -f k8s/swarmer/deployment.yaml --ignore-not-found 2>/dev/null || true
	kubectl delete -f k8s/swarmer/configmap.yaml --ignore-not-found
	kubectl delete -f k8s/swarmer/service.yaml --ignore-not-found
	kubectl delete -f k8s/openshift/service.yaml --ignore-not-found 2>/dev/null || true
	kubectl delete -f k8s/openshift/route.yaml --ignore-not-found 2>/dev/null || true
	kubectl delete -f k8s/openshift/oauth-client.yaml --ignore-not-found 2>/dev/null || true
	kubectl delete -f k8s/swarmer/pvc.yaml --ignore-not-found
	kubectl delete secret swarmer-secret -n $(NAMESPACE) --ignore-not-found
	kubectl delete secret openshell-tls -n $(NAMESPACE) --ignore-not-found
	kubectl delete -f k8s/swarmer/rbac.yaml --ignore-not-found
	kubectl delete -f k8s/swarmer/namespace.yaml --ignore-not-found
	@echo "✓ Swarmer removed."
	@echo "Removing OpenShell from namespace $(OPENSHELL_NAMESPACE)..."
	helm uninstall openshell -n $(OPENSHELL_NAMESPACE) 2>/dev/null || true
	kubectl delete namespace $(OPENSHELL_NAMESPACE) --ignore-not-found
	@echo "✓ OpenShell removed."

connect:  ## Port-forward the swarmer dashboard to localhost:$(LOCAL_PORT)
	@echo "Forwarding http://localhost:$(LOCAL_PORT) → swarmer service..."
	kubectl port-forward -n $(NAMESPACE) service/swarmer $(LOCAL_PORT):8080

mcp-url: export _URL := $(value URL)
mcp-url:  ## Resolve Swarmer API URL and update opencode.json MCP config
	@set -e; \
	if [ -n "$$_URL" ]; then \
	  RESOLVED_URL="$$_URL"; \
	  echo "Using explicit URL override: $$RESOLVED_URL"; \
	  echo "export AGENT_SWARM_API_URL=\"$$RESOLVED_URL\""; \
	  python3 scripts/update_opencode_config.py "$$RESOLVED_URL" "opencode.json"; \
	  exit 0; \
	fi; \
	if ! command -v kubectl >/dev/null 2>&1; then \
	  echo "Error: kubectl is not installed or not in PATH" >&2; \
	  exit 1; \
	fi; \
	CTX=$$(kubectl config current-context 2>/dev/null || true); \
	if [ -z "$$CTX" ]; then \
	  echo "Error: No Kubernetes context found. Connect to a cluster first (e.g. 'oc login' or 'kubectl config use-context <name>')." >&2; \
	  exit 1; \
	fi; \
	if ! kubectl get deployment swarmer -n $(NAMESPACE) >/dev/null 2>&1 && \
	   ! kubectl get svc swarmer -n $(NAMESPACE) >/dev/null 2>&1; then \
	  echo "Error: Swarmer deployment/service not found in namespace '$(NAMESPACE)' on context '$$CTX' (or cluster unreachable / insufficient permissions)." >&2; \
	  exit 1; \
	fi; \
	RESOLVED_URL=""; \
	ROUTE_HOST=$$(kubectl get route swarmer -n $(NAMESPACE) -o jsonpath='{.spec.host}' 2>/dev/null || true); \
	if [ -n "$$ROUTE_HOST" ]; then \
	  ROUTE_TLS=$$(kubectl get route swarmer -n $(NAMESPACE) -o jsonpath='{.spec.tls}' 2>/dev/null || true); \
	  if [ -n "$$ROUTE_TLS" ]; then \
	    SCHEME="https"; \
	  else \
	    SCHEME="http"; \
	  fi; \
	  RESOLVED_URL="$$SCHEME://$$ROUTE_HOST"; \
	fi; \
	if [ -z "$$RESOLVED_URL" ]; then \
	  IS_KIND=0; \
	  case "$$CTX" in \
	    kind-*) IS_KIND=1 ;; \
	  esac; \
	  if [ "$$IS_KIND" -eq 0 ]; then \
	    NODE_PROVIDER=$$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null || true); \
	    case "$$NODE_PROVIDER" in \
	      kind://*) IS_KIND=1 ;; \
	    esac; \
	  fi; \
	  if [ "$$IS_KIND" -eq 1 ]; then \
	    RESOLVED_URL="http://localhost:$(LOCAL_PORT)"; \
	  fi; \
	fi; \
	if [ -z "$$RESOLVED_URL" ]; then \
	  INGRESS_HOST=$$(kubectl get ingress swarmer -n $(NAMESPACE) -o jsonpath='{.spec.rules[0].host}' 2>/dev/null || true); \
	  if [ -n "$$INGRESS_HOST" ]; then \
	    INGRESS_TLS=$$(kubectl get ingress swarmer -n $(NAMESPACE) -o jsonpath='{.spec.tls[0]}' 2>/dev/null || true); \
	    if [ -n "$$INGRESS_TLS" ]; then \
	      SCHEME="https"; \
	    else \
	      SCHEME="http"; \
	    fi; \
	    RESOLVED_URL="$$SCHEME://$$INGRESS_HOST"; \
	  fi; \
	fi; \
	if [ -z "$$RESOLVED_URL" ]; then \
	  LB_HOST=$$(kubectl get svc swarmer -n $(NAMESPACE) -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true); \
	  LB_IP=$$(kubectl get svc swarmer -n $(NAMESPACE) -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true); \
	  HOST_OR_IP="$${LB_HOST:-$$LB_IP}"; \
	  if [ -n "$$HOST_OR_IP" ]; then \
	    PORT=$$(kubectl get svc swarmer -n $(NAMESPACE) -o jsonpath='{.spec.ports[?(@.name=="http")].port}' 2>/dev/null || true); \
	    PORT="$${PORT:-8080}"; \
	    RESOLVED_URL="http://$$HOST_OR_IP:$$PORT"; \
	  fi; \
	fi; \
	if [ -z "$$RESOLVED_URL" ]; then \
	  NODE_IP=$$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}' 2>/dev/null || true); \
	  if [ -z "$$NODE_IP" ]; then \
	    NODE_IP=$$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true); \
	  fi; \
	  NODE_PORT=$$(kubectl get svc swarmer -n $(NAMESPACE) -o jsonpath='{.spec.ports[?(@.name=="http")].nodePort}' 2>/dev/null || true); \
	  if [ -n "$$NODE_IP" ] && [ -n "$$NODE_PORT" ]; then \
	    RESOLVED_URL="http://$$NODE_IP:$$NODE_PORT"; \
	  fi; \
	fi; \
	if [ -z "$$RESOLVED_URL" ]; then \
	  echo "Error: Could not resolve a reachable Swarmer URL. Run 'make connect' in another terminal and retry with URL=http://localhost:$(LOCAL_PORT)." >&2; \
	  exit 1; \
	fi; \
	echo "export AGENT_SWARM_API_URL=\"$$RESOLVED_URL\""; \
	python3 scripts/update_opencode_config.py "$$RESOLVED_URL" "opencode.json"

mcp-api: mcp-setup  ## Alias for mcp-setup
api-url: mcp-url  ## Alias for mcp-url

openshell-register:  ## Register (or refresh) the active cluster's OpenShell gateway in the local CLI
	@# Derive a stable gateway name from the current kubectl context
	@CTX=$$(kubectl config current-context 2>/dev/null || echo "unknown"); \
	GW_NAME=$$(echo "$$CTX" | tr '/:.' '-' | sed 's/[^a-zA-Z0-9_-]/-/g' | sed 's/^-*//'); \
	GW_DIR="$(HOME)/.config/openshell/gateways/$$GW_NAME"; \
	CERTS="$(OPENSHELL_TLS_DIR)"; \
	\
	# If gateway already registered, reuse its existing port to avoid drift. \
	# Only pick a new port for fresh registrations. \
	if [ -f "$$GW_DIR/metadata.json" ]; then \
	  PORT=$$(python3 -c "import json; d=json.load(open('$$GW_DIR/metadata.json')); ep=d.get('gateway_endpoint',''); print(ep.rsplit(':',1)[-1] if ':' in ep else '$(OS_LOCAL_PORT)')" 2>/dev/null); \
	  PORT=$${PORT:-$(OS_LOCAL_PORT)}; \
	else \
	  # Auto-select a free port: skip ports used by other gateways OR already bound on localhost \
	  PORT=$(OS_LOCAL_PORT); \
	  while true; do \
	    USED=0; \
	    for meta in $(HOME)/.config/openshell/gateways/*/metadata.json; do \
	      [ -f "$$meta" ] || continue; \
	      GNAME=$$(python3 -c "import json; d=json.load(open('$$meta')); print(d.get('name',''))" 2>/dev/null); \
	      [ "$$GNAME" = "$$GW_NAME" ] && continue; \
	      P=$$(python3 -c "import json; d=json.load(open('$$meta')); ep=d.get('gateway_endpoint',''); print(ep.rsplit(':',1)[-1] if ':' in ep else '')" 2>/dev/null); \
	      [ "$$P" = "$$PORT" ] && USED=1 && break; \
	    done; \
	    if [ "$$USED" -eq 0 ]; then \
	      python3 -c "import socket; s=socket.socket(); s.bind(('127.0.0.1',$$PORT)); s.close()" 2>/dev/null || USED=1; \
	    fi; \
	    [ "$$USED" -eq 0 ] && break; \
	    PORT=$$((PORT + 1)); \
	  done; \
	fi; \
	\
	echo "Registering gateway '$$GW_NAME' on localhost:$$PORT (context: $$CTX)"; \
	\
	# Create or update the gateway registration \
	if [ ! -f "$$GW_DIR/metadata.json" ]; then \
	  openshell gateway add https://localhost:$$PORT --local --name "$$GW_NAME" 2>&1 || true; \
	else \
	  echo "  Gateway '$$GW_NAME' already registered — refreshing certs (port unchanged: $$PORT)."; \
	fi; \
	\
	# Always pull fresh certs from the cluster secret so stale/rotated certs are never used \
	if kubectl -n $(OPENSHELL_NAMESPACE) get secret openshell-client-tls > /dev/null 2>&1; then \
	  mkdir -p "$$CERTS"; \
	  kubectl -n $(OPENSHELL_NAMESPACE) get secret openshell-client-tls \
	    -o jsonpath='{.data.ca\.crt}'  | base64 -d > "$$CERTS/ca.crt"; \
	  kubectl -n $(OPENSHELL_NAMESPACE) get secret openshell-client-tls \
	    -o jsonpath='{.data.tls\.crt}' | base64 -d > "$$CERTS/tls.crt"; \
	  kubectl -n $(OPENSHELL_NAMESPACE) get secret openshell-client-tls \
	    -o jsonpath='{.data.tls\.key}' | base64 -d > "$$CERTS/tls.key"; \
	  echo "  ✓ Fetched fresh mTLS certs from cluster secret"; \
	else \
	  echo "  ⚠ Secret openshell-client-tls not found in $(OPENSHELL_NAMESPACE) — using cached certs if available"; \
	fi; \
	\
	# Copy this cluster's certs only — never cross-contaminate with other clusters \
	if [ -f "$$CERTS/ca.crt" ]; then \
	  mkdir -p "$$GW_DIR/mtls"; \
	  cp "$$CERTS/ca.crt"  "$$GW_DIR/mtls/ca.crt"; \
	  cp "$$CERTS/tls.crt" "$$GW_DIR/mtls/tls.crt"; \
	  cp "$$CERTS/tls.key" "$$GW_DIR/mtls/tls.key"; \
	  echo "  ✓ mTLS certs installed for '$$GW_NAME'"; \
	else \
	  echo "  ⚠ No certs available — run 'make deploy' first"; \
	fi; \
	\
	# Save kubectl context so connect-openshell can forward the right cluster later \
	mkdir -p "$$GW_DIR"; \
	echo "$$CTX" > "$$GW_DIR/kubectl_context"; \
	\
	# Switch active gateway to this cluster \
	openshell gateway select "$$GW_NAME" 2>/dev/null || \
	  echo "$$GW_NAME" > "$(HOME)/.config/openshell/active_gateway"; \
	echo "  ✓ Active gateway set to '$$GW_NAME'"

connect-openshell:  ## Refresh certs + port-forward every registered OpenShell gateway (Ctrl-C stops all)
	$(MAKE) openshell-register
	python3 scripts/openshell_connect.py --namespace $(OPENSHELL_NAMESPACE)

status:  ## Show OpenShell and swarmer deployment status
	@echo "=== Helm release ==="
	@helm status openshell -n $(OPENSHELL_NAMESPACE) 2>/dev/null || echo "  (not installed)"
	@echo ""
	@echo "=== Gateway pods ==="
	@kubectl get pods -n $(OPENSHELL_NAMESPACE) 2>/dev/null || echo "  (namespace not found)"
	@echo ""
	@echo "=== Agent Sandbox CRDs ==="
	@kubectl get crds | grep -i sandbox 2>/dev/null || echo "  (none)"
	@echo ""
	@echo "=== mTLS certs ==="
	@ls -la $(OPENSHELL_TLS_DIR)/ 2>/dev/null || echo "  (not extracted — run 'make deploy' to install OpenShell)"
	@echo ""
	@echo "=== Swarmer deployment ==="
	@kubectl get deployment swarmer -n $(NAMESPACE) 2>/dev/null || echo "  (not deployed)"

# ──────────────────────────────────────────────────────────────
#  kind (local development cluster)
# ──────────────────────────────────────────────────────────────

kind-deploy:  ## Resolve once, then create kind cluster and deploy a local build or KIND_IMAGE_REF
	@set -e; \
	  AGENT_IMAGE_REF=$$(python3 scripts/resolve_agent_image.py); \
	  $(MAKE) --no-print-directory _kind-deploy-resolved AGENT_IMAGE_OPENCODE="$$AGENT_IMAGE_REF"

_kind-deploy-resolved:
	@test -f auth/secret.key || (echo "Run 'make setup-secret' first." && exit 1)
	@# Create cluster (idempotent)
	@if kind get clusters 2>/dev/null | grep -q "^$(KIND_CLUSTER)$$"; then \
	  echo "kind cluster '$(KIND_CLUSTER)' already exists — skipping creation."; \
	else \
	  kind create cluster --name $(KIND_CLUSTER) --config k8s/kind-config.yaml; \
	  echo "✓ kind cluster '$(KIND_CLUSTER)' created."; \
	fi
	@if [ -n "$(KIND_IMAGE_REF)" ]; then \
	  echo "Using registry image $(KIND_IMAGE_REF)"; \
	else \
	  $(CONTAINER_CMD) build --build-arg "AGENT_IMAGE_OPENCODE=$(AGENT_IMAGE_OPENCODE)" \
	    -f Containerfile -t "$(LOCAL_IMAGE_REF)" .; \
	  echo "Loading $(LOCAL_IMAGE_REF) into kind cluster '$(KIND_CLUSTER)'..."; \
	  if [ "$(CONTAINER_CMD)" = "podman" ]; then \
	    KIND_LOAD_REF=$$(case "$(IMAGE)" in \
	      *.*/*|*:*/*|localhost/*) echo "$(LOCAL_IMAGE_REF)" ;; \
	      */*) echo "docker.io/$(LOCAL_IMAGE_REF)" ;; \
	      *) echo "docker.io/library/$(LOCAL_IMAGE_REF)" ;; \
	    esac); \
	    podman tag "$(LOCAL_IMAGE_REF)" "$$KIND_LOAD_REF"; \
	    podman save "$$KIND_LOAD_REF" | kind load image-archive /dev/stdin --name $(KIND_CLUSTER); \
	  else \
	    kind load docker-image $(LOCAL_IMAGE_REF) --name $(KIND_CLUSTER); \
	  fi; \
	  echo "✓ Image loaded."; \
	fi
	@set -e; \
	  KUBECONFIG_FILE=$$(mktemp); \
	  trap 'rm -f "$$KUBECONFIG_FILE"' EXIT; \
	  kind export kubeconfig --name "$(KIND_CLUSTER)" --kubeconfig "$$KUBECONFIG_FILE"; \
	  CONTEXT=$$(kubectl --kubeconfig "$$KUBECONFIG_FILE" config current-context); \
	  test "$$CONTEXT" = "kind-$(KIND_CLUSTER)" || { \
	    echo "Error: expected kind context kind-$(KIND_CLUSTER), got '$$CONTEXT'" >&2; exit 1; \
	  }; \
	  KUBECONFIG="$$KUBECONFIG_FILE" $(MAKE) --no-print-directory _kind-deploy-cluster-resolved \
	    KIND_CLUSTER="$(KIND_CLUSTER)" NAMESPACE="$(NAMESPACE)" \
	    IMAGE_REF="$(if $(KIND_IMAGE_REF),$(KIND_IMAGE_REF),$(LOCAL_IMAGE_REF))" \
	    AGENT_IMAGE_OPENCODE="$(AGENT_IMAGE_OPENCODE)"

_kind-deploy-cluster-resolved:
	$(MAKE) deploy SILENT=1 IMAGE_REF="$(IMAGE_REF)" AGENT_IMAGE_OPENCODE="$(AGENT_IMAGE_OPENCODE)"
	@echo "Restarting swarmer deployment to ensure latest loaded image is running..."
	kubectl rollout restart deployment/swarmer -n $(NAMESPACE)
	kubectl rollout status deployment/swarmer -n $(NAMESPACE) --timeout=120s
	@echo ""
	@echo "╔══════════════════════════════════════════════════════╗"
	@echo "║  Swarmer is running in kind!                         ║"
	@echo "╚══════════════════════════════════════════════════════╝"
	@echo "  Dashboard → http://localhost:$(LOCAL_PORT)"

kind-delete:  ## Delete the kind cluster (removes all data inside it)
	kind delete cluster --name $(KIND_CLUSTER)
	@echo "✓ kind cluster '$(KIND_CLUSTER)' deleted."

kind-destroy: kind-delete  ## Alias for kind-delete

test-e2e-kind:  ## Run the KinD deployment lifecycle e2e test
	python3 scripts/e2e_kind_deploy.py --cluster-name $(KIND_CLUSTER) --namespace $(NAMESPACE)

# ──────────────────────────────────────────────────────────────
#  Help
# ──────────────────────────────────────────────────────────────

help:  ## Show this help
	@echo "Swarmer Makefile targets:"
	@echo ""
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' Makefile \
	  | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}' \
	  | sort
	@echo ""
	@echo "Variables (override on CLI or in .env):"
	@echo "  IMAGE=$(IMAGE)  IMAGE_TAG=$(IMAGE_TAG)  REGISTRY=$(REGISTRY)"
	@echo "  CONTAINER_CMD=$(CONTAINER_CMD)  KIND_CLUSTER=$(KIND_CLUSTER)"
	@echo "  NAMESPACE=$(NAMESPACE)  LOCAL_PORT=$(LOCAL_PORT)"
	@echo "  TOKEN_DURATION=$(TOKEN_DURATION)  AGENT_IMAGE_OPENCODE=$(AGENT_IMAGE_OPENCODE)"
	@echo ""
	@echo "Notes:"
	@echo "  Reset DB: delete data/swarmer.db (fresh schema created on next start)"

.DEFAULT_GOAL := help
