SHELL := /bin/bash

CILIUM_VERSION  := 1.20.0
OTELCOL_VERSION := 0.170.0
JAEGER_VERSION  := 4.12.0
ARGOCD_VERSION  := 10.3.3
ESO_VERSION     := 2.9.0
RENDER_DIR      := .render

.DEFAULT_GOAL := help

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

.PHONY: repos
repos: ## Add and refresh the upstream chart repositories
	@helm repo add cilium https://helm.cilium.io >/dev/null
	@helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
	@helm repo add external-secrets https://charts.external-secrets.io >/dev/null
	@helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts >/dev/null
	@helm repo add jaegertracing https://jaegertracing.github.io/helm-charts >/dev/null
	@helm repo update >/dev/null
	@echo "chart repositories up to date"

.PHONY: render
render: repos ## Render every chart and kustomization into .render/
	@rm -rf $(RENDER_DIR) && mkdir -p $(RENDER_DIR)
	@echo "==> cilium (phase 1)"
	@helm template cilium cilium/cilium --version $(CILIUM_VERSION) -n kube-system \
		-f system/cilium/values/base.yaml \
		-f system/cilium/values/dev-phase1.yaml > $(RENDER_DIR)/cilium-phase1.yaml
	@echo "==> cilium (phase 2)"
	@helm template cilium cilium/cilium --version $(CILIUM_VERSION) -n kube-system \
		-f system/cilium/values/base.yaml \
		-f system/cilium/values/dev-phase2.yaml > $(RENDER_DIR)/cilium-phase2.yaml
	@echo "==> argocd"
	@helm template argocd argo/argo-cd --version $(ARGOCD_VERSION) -n argocd \
		-f system/argocd/values/base.yaml > $(RENDER_DIR)/argocd.yaml
	@echo "==> external-secrets"
	@helm template external-secrets external-secrets/external-secrets --version $(ESO_VERSION) \
		-n external-secrets \
		-f system/external-secrets/values/base.yaml > $(RENDER_DIR)/external-secrets.yaml
	@echo "==> otel-collector"
	@helm template otel-collector open-telemetry/opentelemetry-collector --version $(OTELCOL_VERSION) \
		-n platform-observability \
		-f system/otel-collector/values/base.yaml > $(RENDER_DIR)/otel-collector.yaml
	@echo "==> jaeger"
	@helm template jaeger jaegertracing/jaeger --version $(JAEGER_VERSION) -n platform-observability \
		-f system/jaeger/values/base.yaml > $(RENDER_DIR)/jaeger.yaml
	@echo "==> tenants (kustomize)"
	@kustomize build system/tenants/manifests > $(RENDER_DIR)/tenants.yaml
	@echo "==> handoff (kustomize)"
	@kustomize build system/handoff/manifests > $(RENDER_DIR)/handoff.yaml
	@echo "rendered $$(grep -ch '^kind:' $(RENDER_DIR)/*.yaml | paste -sd+ | bc) objects into $(RENDER_DIR)/"

.PHONY: check
check: ## Assert the structural invariants (see scripts/check-invariants.py)
	@python3 scripts/check-invariants.py

KUBECONFORM_SCHEMAS := \
	-schema-location default \
	-schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

AUTHORED := projects/ registrations/ bootstrap/root-app.yaml \
	system/gateway-api-crds/app.yaml system/cilium/app.yaml \
	system/argocd/app.yaml system/external-secrets/app.yaml \
	system/handoff/app.yaml system/handoff/manifests/ \
	system/tenants/app.yaml system/tenants/manifests/ \
	system/otel-collector/app.yaml system/jaeger/app.yaml

.PHONY: validate-authored
validate-authored: ## Schema-validate the manifests in this repo (the ones we wrote)
	@if command -v kubeconform >/dev/null 2>&1; then \
		echo "==> authored manifests"; \
		kubeconform -strict -summary $(KUBECONFORM_SCHEMAS) $(AUTHORED); \
	else \
		echo "kubeconform not installed - skipping (CI runs it)"; \
		echo "install: https://github.com/yannh/kubeconform/releases"; \
	fi

.PHONY: validate
validate: render check validate-authored ## Schema-validate everything
	@if command -v kubeconform >/dev/null 2>&1; then \
		echo "==> rendered chart output"; \
		kubeconform -strict -summary -ignore-missing-schemas \
			$(KUBECONFORM_SCHEMAS) $(RENDER_DIR)/; \
	fi

.PHONY: phase-diff
phase-diff: render ## Show exactly what the phase 1 -> phase 2 cutover changes
	@diff -u \
		<(awk '/^  name: cilium-config$$/,/^---/' $(RENDER_DIR)/cilium-phase1.yaml | grep -E '^  [a-z0-9-]+:' | sort) \
		<(awk '/^  name: cilium-config$$/,/^---/' $(RENDER_DIR)/cilium-phase2.yaml | grep -E '^  [a-z0-9-]+:' | sort) \
		|| true

.PHONY: lint
lint: ## Shellcheck and YAML parse every manifest
	@if command -v shellcheck >/dev/null 2>&1; then shellcheck bootstrap/bootstrap.sh; \
		else echo "shellcheck not installed - skipping"; fi
	@python3 -c "import sys,yaml,pathlib; \
[list(yaml.safe_load_all(p.read_text())) for p in pathlib.Path('.').rglob('*.yaml') \
 if '.render' not in p.parts]; print('all YAML parses')"

.PHONY: all
all: check validate ## Everything CI runs

.PHONY: clean
clean: ## Remove rendered output
	@rm -rf $(RENDER_DIR)
