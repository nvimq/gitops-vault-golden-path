# Architecture & Design

This document details the architectural decisions, components, and trust flows of the GitOps Vault Golden Path reference implementation.

```mermaid
flowchart TD
    subgraph DeveloperWorkstation ["Developer Workstation"]
        Dev["Developer / CI"]
        GitCli["git push git://...:19418"]
    end

    subgraph KindCluster ["Kind Kubernetes Cluster (gitops-vault)"]
        subgraph NamespaceArgo ["Namespace: argocd"]
            GitDaemon["Git Server\n(git daemon :9418)"]
            RepoServer["argocd-repo-server"]
            AppController["argocd-application-controller"]
            RootApp["Application: root-app"]
        end

        subgraph NamespaceVault ["Namespace: vault"]
            VaultServer["HashiCorp Vault\n(Dev Server :8200)"]
            VaultConfigJob["vault-config Job"]
        end

        subgraph NamespaceDB ["Namespace: postgres"]
            Postgres["PostgreSQL :5432\n(DB: appdb)"]
        end

        subgraph NamespaceApps ["Namespace: apps"]
            SampleApp["sample-app Pod\n(Go HTTP Service :8080)"]
            SAToken["ServiceAccount Token\n(/var/run/secrets/.../token)"]
        end
    end

    Dev -->|Local Git Push| GitCli
    GitCli -->|Port 19418| GitDaemon
    RootApp -->|App-of-Apps| RepoServer
    RepoServer -->|Pulls Manifests| GitDaemon
    AppController -->|Syncs| VaultServer
    AppController -->|Syncs| Postgres
    AppController -->|Syncs| VaultConfigJob
    AppController -->|Syncs| SampleApp

    VaultConfigJob -->|Configures K8s Auth & DB Engine| VaultServer
    VaultServer -->|Manages Dynamic Roles| Postgres

    SampleApp -->|1. Mounts| SAToken
    SampleApp -->|2. POST /v1/auth/kubernetes/login| VaultServer
    VaultServer -->|3. Validates Token via TokenReview API| KindCluster
    SampleApp -->|4. GET /v1/database/creds/app-role| VaultServer
    VaultServer -->|5. CREATE ROLE & GRANT| Postgres
    SampleApp -->|6. Connects with dynamic credentials| Postgres
```

---

## 1. GitOps Engine & Local In-Cluster Git Server

### App-of-Apps Pattern
ArgoCD is configured using the canonical App-of-Apps pattern:
- **`gitops/root-app.yaml`**: The top-level Application. It monitors the `gitops/apps/` directory in the Git repository.
- **`gitops/apps/`**: Declarative child Applications:
  - `vault.yaml` (Sync-wave 1): Provisions HashiCorp Vault.
  - `postgres.yaml` (Sync-wave 1): Provisions PostgreSQL database instance.
  - `vault-config.yaml` (Sync-wave 2): Executes the idempotent Vault configuration Job once Vault and PostgreSQL are accepting traffic.
  - `sample-app.yaml` (Sync-wave 3): Deploys the application once Vault dynamic credentials and policies are ready.

### Local In-Cluster Git Daemon
In cloud-native reference architectures, GitOps controllers require a Git server. Relying on external remotes (GitHub/GitLab) creates API rate-limit liabilities, credential leaks, and breaks offline development.
- **Solution**: A lightweight Alpine-based `git daemon` pod runs in the `argocd` namespace.
- It exposes standard git protocol (`git://`) on port 9418.
- ArgoCD accesses it via cluster DNS: `git://git-server.argocd.svc.cluster.local:9418/repo.git`.
- Local developers and automation push directly via kind NodePort `127.0.0.1:19418`.

---

## 2. Dynamic Secret Management Architecture

Static credentials stored in Kubernetes Secrets or environment variables represent the leading cause of database compromises in microservices. This reference implementation replaces static credentials with ephemeral, dynamic database credentials.

### Authentication Flow (Kubernetes Auth Method)
1. **Pod Identity**: The `sample-app` runs with ServiceAccount `sample-app` in namespace `apps`.
2. **Projected Token**: Kubernetes mounts a cryptographically signed ServiceAccount JWT inside the container at `/var/run/secrets/kubernetes.io/serviceaccount/token`.
3. **Vault Login**: The application sends this JWT to Vault's `/v1/auth/kubernetes/login` endpoint.
4. **TokenReview Delegation**: Vault uses its own ServiceAccount (bound to `system:auth-delegator`) to call the Kubernetes `TokenReview` API. The API server verifies the token's signature, expiry, and pod identity.
5. **Policy Issuance**: Vault issues a temporary Vault client token mapped to the `sample-app` policy.

### Database Secrets Engine (PostgreSQL)
1. **Role Definition**: Vault is configured with a PostgreSQL dynamic role:
   ```sql
   CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
   GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO "{{name}}";
   ```
2. **Dynamic Generation**: When the application queries `/v1/database/creds/app-role`:
   - Vault creates a unique PostgreSQL user: `v-kubernet-app-ro-xxxxxxxxxx`.
   - Vault assigns a cryptographically random password.
   - Vault sets a strict TTL (60 seconds for demo).
3. **Lease Expiration & Revocation**: When the lease expires without renewal, Vault executes a revocation statement (`REVOKE ...` / `DROP ROLE ...`), invalidating the credential automatically.

---

## 3. Application Integration Trade-Offs

When consuming Vault secrets in Kubernetes, three primary integration patterns exist:

| Feature / Metric | Direct Application API (Selected) | Vault Agent Injector Sidecar | CSI Secrets Store Driver |
| :--- | :--- | :--- | :--- |
| **Secret Freshness** | Instant in-memory rotation on demand | Requires filesystem polling or pod restart | Polling interval (typically 1-2m) |
| **Attack Surface** | In-memory only; secret never touches disk | Secret written to ephemeral volume (`/vault/secrets`) | Secret written to tmpfs volume mount |
| **Pod Complexity** | Single container, low memory footprint | Sidecar container doubles pod memory/CPU overhead | DaemonSet CSI driver dependency on all nodes |
| **Code Coupling** | Light HTTP client in application | Zero code changes (reads local files) | Zero code changes (reads local files) |
| **Startup Race Conditions** | Handled natively with application backoff retry | Vulnerable to init-container timing issues | Blocks pod scheduling until secret is mounted |

**Decision**: The sample application implements **Direct Vault API integration**. This eliminates sidecar resource bloat, keeps secrets strictly in memory (never written to disk), and enables programmatic zero-downtime rotation.
