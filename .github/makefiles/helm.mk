##@ Helm

HELM_CHART_NAME ?= 
HELM_CHART_DIR ?= charts/$(HELM_CHART_NAME)
CHART_VERSION ?= $(VERSION)$(GIT_TAG)
HELM_REGISTRY ?= ghcr.io/stakater/charts
LOCALBIN ?= bin
# Prefer a globally installed helm if available, otherwise use the local bin path
# This resolves to the global helm path when present, else to ./bin/helm
HELM := $(shell command -v helm 2>/dev/null || echo $(LOCALBIN)/helm)

# Any extra args to pass to helmify
HELMIFY_ARGS ?=

# Any extra args to pass to helm unittest (e.g., --debug)
HELM_UNITTEST_ARGS ?=

# Optional postprocessing script to run after helmify
# Projects can override this to run custom scripts
HELMIFY_POSTPROCESS ?=

# helm push is retried, with a doubling backoff, only on a transient registry error: GHCR
# intermittently answers "manifest blob unknown" or a 5xx for a chart it has just received, and a
# rerun of the same push passes. A failed login, a bad reference or a missing chart fails at once.
# A 429 (rate limit) and network errors (connection reset, timeout) are deliberately not retried: a
# few seconds' wait does not clear a rate limit, and a network error is not the registry race this
# works around, so a rerun of the job is the right fix for both. Each wait is capped at 60s.
# The recipe survives `.SHELLFLAGS = -ec` (kubebuilder Makefiles): a failed push is caught, not fatal.
# REGISTRY_TRANSIENT_RE is the classifier of .github/scripts/retry.sh, copied because this file is
# downloaded on its own; keep the two identical (.github/scripts/retry_test.sh tests both).
HELM_PUSH_ATTEMPTS ?= 3
HELM_PUSH_RETRY_DELAY ?= 5
REGISTRY_TRANSIENT_RE := blob unknown|status code 5[0-9][0-9]|HTTP status: 5[0-9][0-9]|(502 Bad Gateway|503 Service Unavailable|504 Gateway Time-?out)

define helm_push_with_retry
@chart="dist/$(HELM_CHART_NAME)-$(CHART_VERSION).tgz"; attempts="$(HELM_PUSH_ATTEMPTS)"; delay="$(HELM_PUSH_RETRY_DELAY)"; \
	case "$$attempts" in ""|0|*[!0-9]*) echo "ERROR: HELM_PUSH_ATTEMPTS must be a whole number >= 1" >&2; exit 2;; esac; \
	case "$$delay" in ""|*[!0-9]*|0?*) echo "ERROR: HELM_PUSH_RETRY_DELAY must be whole seconds, without a leading zero" >&2; exit 2;; esac; \
	errf=$$(mktemp); trap 'rm -f "$$errf"' EXIT; n=1; \
	while :; do \
		rc=0; $(HELM) push "$$chart" oci://$(HELM_REGISTRY) 2>"$$errf" || rc=$$?; cat "$$errf" >&2; \
		if [ "$$rc" -eq 0 ]; then exit 0; fi; \
		if [ "$$rc" -eq 126 ] || [ "$$rc" -eq 127 ] || ! grep -qiE '$(REGISTRY_TRANSIENT_RE)' "$$errf"; then \
			echo "helm push failed (exit $$rc) with an error that is not a transient registry error; not retrying" >&2; exit "$$rc"; fi; \
		if [ "$$n" -ge "$$attempts" ]; then \
			echo "helm push failed $$n time(s) with a transient registry error, giving up (exit $$rc)" >&2; exit "$$rc"; fi; \
		if [ "$$delay" -gt 60 ]; then delay=60; fi; \
		echo "helm push hit a transient registry error (exit $$rc), attempt $$n/$$attempts; retrying in $${delay}s" >&2; \
		sleep "$$delay"; delay=$$((delay * 2)); n=$$((n + 1)); \
	done
endef

##@ Required variables check
.PHONY: check-helm-reqs
check-helm-reqs:
	@missing=0; \
	if [ -z "$(HELM_CHART_NAME)" ]; then echo "ERROR: HELM_CHART_NAME is not set"; missing=1; fi; \
	if [ -z "$(CHART_VERSION)" ]; then echo "ERROR: CHART_VERSION is not set"; missing=1; fi; \
	if [ -z "$(GIT_USER)" ]; then echo "ERROR: GIT_USER is not set"; missing=1; fi; \
	if [ -z "$(GIT_TOKEN)" ]; then echo "ERROR: GIT_TOKEN is not set"; missing=1; fi; \
	if [ -z "$(IMG)" ]; then echo "ERROR: IMG is not set"; missing=1; fi; \
	if [ "$${missing}" -ne 0 ]; then echo "One or more required variables are missing. Aborting."; exit 1; fi

.PHONY: install-helm
install-helm:
	@echo "Checking for helm..."
	@if command -v helm >/dev/null 2>&1; then \
		echo "helm found at $$(command -v helm) - skipping install"; \
	elif [ -x "$(LOCALBIN)/helm" ]; then \
		echo "helm already installed at $(LOCALBIN)/helm - skipping install"; \
	else \
		echo "Installing helm to $(LOCALBIN)..."; \
		mkdir -p $(LOCALBIN); \
		curl -sSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | HELM_INSTALL_DIR=$(LOCALBIN) bash; \
	fi


.PHONY: helmify
helmify: ## Generate Helm chart from Kustomize manifests
	@echo "Checking for helmify..."
	@command -v helmify >/dev/null 2>&1 || { echo "helmify not found. Installing..."; go install github.com/arttor/helmify/cmd/helmify@latest; }
	@echo "Generating Helm chart from Kustomize manifests..."
	@rm -rf $(HELM_CHART_DIR)
	@mkdir -p $(HELM_CHART_DIR)
	cd config/manager && $(KUSTOMIZE) edit set image controller=${IMG}
	$(KUSTOMIZE) build config/default | yq 'del(.. | .imagePullSecrets?)' | helmify -crd-dir -image-pull-secrets $(HELMIFY_ARGS) $(HELM_CHART_DIR)
	@echo "✓ Helm chart generated at $(HELM_CHART_DIR)"
	@if [ -n "$(HELMIFY_POSTPROCESS)" ]; then \
		echo "Running postprocessing script..."; \
		"$(HELMIFY_POSTPROCESS)"; \
		echo "✓ Postprocessing completed"; \
	fi

.PHONY: helm-lint
helm-lint: helmify install-helm ## Lint the Helm chart
	@echo "Linting Helm chart..."
	@command -v $(HELM) >/dev/null 2>&1 || { echo "ERROR: $(HELM) not found. Install it: https://helm.sh/docs/intro/install/"; exit 1; }
	$(HELM) lint $(HELM_CHART_DIR) --strict
	@echo "✓ Helm chart linting passed!"

HELM_UNITTEST_VERSION ?= 0.6.3

.PHONY: helm-test
helm-test: helmify install-helm ## Run helm unittest tests against the generated chart
	@helmversion=$$($(HELM) version 2>/dev/null | jq -r -R '[scan("(\\w+):\"([^\"]*)\"")] | map({ (.[0]): .[1] }) | add.Version | ltrimstr("v")'); \
	installed=$$($(HELM) plugin list 2>/dev/null | awk '$$1 == "unittest" { print $$2 }'); \
 	if [ "$$(printf '%s\n' "$(HELM_UNITTEST_VERSION)" "$$installed" | sort -V | head -n1)" = "$(HELM_UNITTEST_VERSION)" ]; then \
		echo "helm unittest plugin v$(HELM_UNITTEST_VERSION) already installed (found: $${installed:-none}) - skipping install"; \
	else \
		echo "Installing helm unittest plugin v$(HELM_UNITTEST_VERSION) (found: $${installed:-none})..."; \
		helmpluginargs="--version $(HELM_UNITTEST_VERSION)"; \
		[ -n "$$installed" ] && $(HELM) plugin uninstall unittest >/dev/null 2>&1 || true; \
		if [ "$${helmversion%%.*}" -lt 3 ]; then \
			echo "ERROR: helm version $$helmversion is not supported by helm unittest plugin. Please upgrade to Helm v3 or later."; \
			exit 1; \
		fi; \
		if [ "$${helmversion%%.*}" -ge 4 ]; then \
			helmpluginargs="$$helmpluginargs --verify=false"; \
		fi; \
		$(HELM) plugin install https://github.com/helm-unittest/helm-unittest $$helmpluginargs ; \
	fi
	$(HELM) unittest $(HELM_UNITTEST_ARGS) $(HELM_CHART_DIR)
	@echo "✓ Helm chart tests passed!"

.PHONY: helm-package
helm-package: helm-lint check-helm-reqs ## Package the Helm chart
	@echo "Packaging Helm chart..."
	@mkdir -p dist
	$(HELM) package $(HELM_CHART_DIR) -d dist --version $(CHART_VERSION)
	@echo "✓ Chart packaged: dist/$(HELM_CHART_NAME)-$(CHART_VERSION).tgz"

.PHONY: helm-release
helm-release: helm-package check-helm-reqs ## Release Helm chart to OCI registry
	@echo "Releasing Helm chart to OCI registry..."
	@command -v $(HELM) >/dev/null 2>&1 || { echo "ERROR: $(HELM) not found"; exit 1; }
	@if [ -z "$(GIT_TOKEN)" ]; then \
		echo "ERROR: GIT_TOKEN not set."; \
		echo "For local dev, export GIT_TOKEN with your GitHub PAT:"; \
		echo "  export GIT_TOKEN=ghp_xxxxxxxxxxxx"; \
		echo ""; \
		echo "Attempting to use existing Docker credentials..."; \
	else \
		echo "Logging in to GitHub Container Registry..."; \
		echo "$(GIT_TOKEN)" | $(HELM) registry login ghcr.io -u $(GIT_USER) --password-stdin; \
	fi
	@echo "Pushing chart to oci://$(HELM_REGISTRY)/$(HELM_CHART_NAME):$(CHART_VERSION)"
	$(helm_push_with_retry)
	@echo "✓ Chart released to: oci://$(HELM_REGISTRY)/$(HELM_CHART_NAME):$(CHART_VERSION)"

.PHONY: helm-push
helm-push: ## Push an already packaged chart (dist/) to the OCI registry, retrying a transient error. Assumes you are already logged in (helm registry login); helm-release logs in for you
	$(helm_push_with_retry)

