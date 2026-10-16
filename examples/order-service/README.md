# order-service (Golden Path Service)

Reference service generated via GitOps Vault Golden Path onboarding automation.

## Features
- **GitOps Ready**: Managed by ArgoCD via `k8s/application.yaml`.
- **Dynamic Credentials**: Integrated with HashiCorp Vault Kubernetes authentication. No long-lived database credentials stored in Git or Kubernetes secrets.
- **Security Hardening**: Non-root UID 10001, read-only root filesystem, Linux capabilities dropped (`ALL`), seccomp runtime default.
- **Resource Guardrails**: Pre-configured CPU/memory limits and requests.
- **Health Checks**: Standardized HTTP `/healthz` and `/ready` probes.

## Architecture
1. **Deployment**: Runs in namespace `apps` with ServiceAccount `order-service`.
2. **Vault Auth**: ServiceAccount token mounted at `/var/run/secrets/kubernetes.io/serviceaccount/token` is exchanged for a temporary Vault token bound to policy `order-service`.
3. **Dynamic Database Creds**: Reads `database/creds/app-role` with short-lived TTL and automatic rotation.
4. **Networking**: ClusterIP Service exposes container port `8080` on service port `8080`.

## Onboarding Checklist
- [ ] Implement service business logic and HTTP endpoints.
- [ ] Verify unit tests pass with `go test ./...`.
- [ ] Push container image to internal registry.
- [ ] Commit manifests to `deployments/order-service/` and register `gitops/apps/order-service.yaml` in the GitOps repository.
