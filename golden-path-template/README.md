# {{SERVICE_NAME}} (Golden Path Service)

Reference service generated via GitOps Vault Golden Path onboarding automation.

## Features
- **GitOps Ready**: Managed by ArgoCD via `k8s/application.yaml`.
- **Dynamic Credentials**: Integrated with HashiCorp Vault Kubernetes authentication. No long-lived database credentials stored in Git or Kubernetes secrets.
- **Security Hardening**: Non-root UID 10001, read-only root filesystem, Linux capabilities dropped (`ALL`), seccomp runtime default.
- **Resource Guardrails**: Pre-configured CPU/memory limits and requests.
- **Health Checks**: Standardized HTTP `/healthz` and `/ready` probes.

## Architecture
1. **Deployment**: Runs in namespace `{{NAMESPACE}}` with ServiceAccount `{{SERVICE_NAME}}`.
2. **Vault Auth**: ServiceAccount token mounted at `/var/run/secrets/kubernetes.io/serviceaccount/token` is exchanged for a temporary Vault token bound to policy `{{SERVICE_NAME}}`.
3. **Dynamic Database Creds**: Reads `database/creds/app-role` with short-lived TTL and automatic rotation.
4. **Networking**: ClusterIP Service exposes container port `{{CONTAINER_PORT}}` on service port `{{SERVICE_PORT}}`.

## Onboarding Checklist
- [ ] Implement service business logic and HTTP endpoints.
- [ ] Verify unit tests pass with `go test ./...`.
- [ ] Push container image to internal registry.
- [ ] Commit manifests to `deployments/{{SERVICE_NAME}}/` and register `gitops/apps/{{SERVICE_NAME}}.yaml` in the GitOps repository.
