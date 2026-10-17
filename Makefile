SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

CLUSTER_NAME := gitops-vault

.PHONY: help prereqs prereqs-lint prereqs-test prereqs-demo lint test demo clean

help: ## Show available Makefile targets
	@awk -F ':.*## ' '/^[a-zA-Z0-9_-]+:.*## / { printf "%s - %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

prereqs: ## Check every tool used by lint, test and demo
	@./scripts/check-prereqs.sh all

prereqs-lint prereqs-test prereqs-demo: prereqs-%:
	@./scripts/check-prereqs.sh $*

lint: prereqs-lint ## Run code, script, manifest, and workflow linters
	@echo "==> Running go vet..."
	@(cd app && go vet ./...)
	@echo "==> Running golangci-lint..."
	@(cd app && golangci-lint run ./...)
	@echo "==> Running shellcheck on shell scripts..."
	@shellcheck scripts/*.sh deployments/git-server/entrypoint.sh tests/*.sh
	@echo "==> Running yamllint on manifests and configs..."
	@yamllint .
	@echo "==> Running hadolint on Dockerfiles..."
	@hadolint app/Dockerfile deployments/git-server/Dockerfile examples/order-service/Dockerfile
	@echo "==> Running actionlint on workflows..."
	@actionlint
	@echo "==> Running kubeconform schema checks..."
	@kubeconform -summary -ignore-missing-schemas \
		deployments/git-server/*.yaml \
		deployments/vault/*.yaml \
		deployments/postgres/*.yaml \
		deployments/vault-config/*.yaml \
		deployments/sample-app/*.yaml \
		gitops/*.yaml \
		gitops/apps/*.yaml \
		examples/order-service/k8s/*.yaml
	@echo "==> Lint complete: all linters passed."

test: prereqs-test ## Run offline test suite (manifests, shellcheck, Go unit tests, generator, gitleaks)
	@echo "==> Running offline test suite..."
	@./tests/static-checks.sh

demo: prereqs-demo ## Provision kind cluster, install ArgoCD, bootstrap root app, verify dynamic Vault secrets, and demonstrate rollback
	@echo "==> Starting GitOps Vault end-to-end demo..."
	@./scripts/bootstrap.sh
	@echo ""
	@./scripts/verify-secrets.sh
	@echo ""
	@./scripts/demo-rollback.sh
	@echo ""
	@echo "========================================================================"
	@echo " [DEMO COMPLETE] All verification steps passed successfully!"
	@echo " Run 'make clean' to tear down cluster and release resources."
	@echo "========================================================================"

clean: ## Tear down kind cluster and remove local temporary files
	@echo "==> Cleaning up GitOps Vault cluster and local state..."
	@if kind get clusters 2>/dev/null | grep -q "^$(CLUSTER_NAME)$$"; then \
		echo "==> Deleting kind cluster $(CLUSTER_NAME)..."; \
		kind delete cluster --name $(CLUSTER_NAME); \
	else \
		echo "==> Cluster $(CLUSTER_NAME) is not running."; \
	fi
	@rm -rf /tmp/golden-path-test-* .demo
	@echo "==> Clean complete."
