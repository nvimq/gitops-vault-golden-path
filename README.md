# GitOps Vault Golden Path

> Reference implementation, not client code.

This repository demonstrates declarative GitOps delivery and ephemeral secret management on local Kubernetes by combining ArgoCD App-of-Apps, HashiCorp Vault dynamic database credentials, and automated self-healing rollback.

## What this proves

- Dynamic database credential minting: Demo script `scripts/verify-secrets.sh` (steps 2 and 3) and Go unit test `TestVaultLoginAndFetchCreds_MockServer` prove that the application authenticates to Vault via Kubernetes ServiceAccount JWT, receives a unique PostgreSQL role with a 60-second TTL, and queries the database with zero static passwords stored in code or configuration.
- Password sanitization: Demo script `scripts/verify-secrets.sh` (assertion step 2) and Go unit test `TestInfoHandler_NeverLeaksPassword` prove that database passwords are stripped from JSON serialization and never leak via the `/info` endpoint.
- On-demand credential rotation: Demo script `scripts/verify-secrets.sh` (steps 4 and 5) proves that calling `/refresh` mints a new dynamic database user, updates the connection pool in memory, and queries PostgreSQL without service interruption.
- Automated GitOps rollback and self-healing: Demo script `scripts/demo-rollback.sh` proves that when a breaking readiness probe change is pushed to the in-cluster Git server, ArgoCD halts healthy rollout, and an automated `git revert` restores the deployment to healthy status (HTTP 200).
- Standardized service scaffolding: Test step 5 in `tests/static-checks.sh` proves that `scripts/new-service.sh` generates compliant service blueprints (Deployment, Service, ServiceAccount, Vault role/policy, ArgoCD Application) that pass strict schema validation via `kubeconform`.

## Architecture

```mermaid
flowchart TD
    subgraph Host ["Host Workstation"]
        Dev["Engineer / Automation"]
        GitClient["Local Git Client<br/>git push git://127.0.0.1:19418/repo.git"]
        CurlTest["Verification Scripts<br/>curl http://127.0.0.1:18080"]
    end

    subgraph Cluster ["Kind Cluster: gitops-vault"]
        subgraph NS_Argo ["Namespace: argocd"]
            GitDaemon["In-Cluster Git Server<br/>git daemon :9418"]
            RootApp["Application: root-app<br/>App-of-Apps"]
            RepoServer["argocd-repo-server"]
            AppController["argocd-application-controller"]
        end

        subgraph NS_Vault ["Namespace: vault"]
            Vault["HashiCorp Vault Server<br/>Dev Mode :8200"]
            VaultConfig["vault-config Job<br/>K8s Auth + DB Engine Config"]
        end

        subgraph NS_Postgres ["Namespace: postgres"]
            Postgres["PostgreSQL :5432<br/>DB: appdb, Table: items"]
        end

        subgraph NS_Apps ["Namespace: apps"]
            SampleApp["sample-app Pod<br/>Go HTTP Service :8080"]
            ServiceAccount["ServiceAccount: sample-app<br/>Bound JWT Token"]
        end
    end

    Dev -->|Push commits| GitClient
    GitClient -->|Port 19418| GitDaemon
    RootApp -->|Watches gitops/apps/| RepoServer
    RepoServer -->|Pulls manifests| GitDaemon

    AppController -->|Sync Wave 1| Vault
    AppController -->|Sync Wave 1| Postgres
    AppController -->|Sync Wave 2| VaultConfig
    AppController -->|Sync Wave 3| SampleApp

    VaultConfig -->|Configures roles and policies| Vault
    VaultConfig -->|Verifies connection| Postgres

    SampleApp -->|Mounts token| ServiceAccount
    SampleApp -->|1. POST /v1/auth/kubernetes/login| Vault
    Vault -->|2. Validates JWT via TokenReview API| Cluster
    SampleApp -->|3. GET /v1/database/creds/app-role| Vault
    Vault -->|4. CREATE ROLE and GRANT| Postgres
    SampleApp -->|5. Connects with dynamic user| Postgres

    CurlTest -->|HTTP /info, /query, /refresh| SampleApp
```

For architectural details, trust boundaries, and production guides, see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), [docs/threat-model.md](docs/threat-model.md), and [docs/vault-production-readiness.md](docs/vault-production-readiness.md).

## Quickstart

### Prerequisites

Validate all required tools, linters, and docker daemon connectivity:
```bash
make prereqs
```
Each target checks only what it uses (`scripts/check-prereqs.sh lint|test|demo`); `make prereqs` checks all of them:

- `make lint`: `go`, `golangci-lint` (v2), `shellcheck`, `yamllint`, `hadolint`, `actionlint`, `kubeconform`
- `make test`: `go`, `python3` (with `pyyaml`), `kubeconform`, `shellcheck`, `gitleaks`
- `make demo`: `docker` (daemon running), `kind`, `kubectl`, `git`, `curl`, `python3`

`kind`, `kubectl` and `docker` are not needed for lint or test.

### Run Offline Tests

Runs YAML syntax verification, kubeconform schema checks, shellcheck, Go unit tests with race detection, template generation tests, and gitleaks:
```bash
make test
```
Expected output:
```text
============================================================
 [TEST] Running Offline Static Checks
============================================================
==> 1. Validating YAML syntax across all manifests...
Successfully validated 21 YAML files.
==> 2. Validating Kubernetes manifests with kubeconform...
Summary: 28 resources found in 15 files - Valid: 22, Invalid: 0, Errors: 0, Skipped: 6
==> Kubeconform checks passed.
==> 3. Running shellcheck on shell scripts...
==> ShellCheck checks passed with 0 warnings.
==> 4. Running Go unit tests with race detection...
PASS
ok  	sample-app	3.454s
==> 5. Testing Golden Path service generator...
==> Golden Path generator test passed.
==> 6. Running gitleaks detect...
==> Gitleaks verified: no secret leaks found.
============================================================
 [SUCCESS] All Offline Static Checks Passed!
============================================================
```

### Run End-to-End Demo

Provisions a kind cluster, builds container images, initializes the in-cluster Git server, installs ArgoCD, bootstraps the App-of-Apps tree, verifies dynamic secrets, and demonstrates automated rollback:
```bash
make demo
```
Expected output:
```text
============================================================
 [SUCCESS] Dynamic credentials rotate cleanly & query Postgres
 Initial Dynamic User: v-kubernet-app-role-kIUQWSPCavClKhP9sXAI-1792186062
 Rotated Dynamic User: v-kubernet-app-role-92RLwppokkNyqO1V08Ng-1792186065
============================================================
============================================================
 [DEMO] GitOps Automated Rollback & Self-Healing
============================================================
==> Step 1: Verifying initial healthy state...
==> Baseline application state: HEALTHY (HTTP 200)
==> Step 2: Injecting breaking configuration into deployment...
==> Step 3: Pushing breaking commit to in-cluster Git server...
==> Step 4: Waiting for application failure / degradation...
==> Detected unready pod state (failing readiness probe):        1 unready containers
==> Successfully observed application failure following bad commit!
==> Step 5: Executing GitOps Rollback via 'git revert'...
==> Step 6: Waiting for ArgoCD to restore healthy application state...
deployment "sample-app" successfully rolled out
============================================================
 [SUCCESS] GitOps Automated Rollback Completed Successfully!
 1. Breaking commit pushed -> Application degraded
 2. Git revert pushed -> ArgoCD synchronized clean revision
 3. Deployment rolled back -> /ready returned HTTP 200
============================================================
```

### Clean Up

Tears down the kind cluster and removes local temporary directories:
```bash
make clean
```

## Repo layout

```text
.
├── .editorconfig                       # Indentation and whitespace standards across file types
├── .github/actions/setup-tools/        # Composite action that installs Go, Python and linters for CI
├── .github/workflows/ci.yml            # CI: lint and offline tests on push and pull request; kind, ArgoCD and Vault demo only on manual dispatch
├── .gitignore                          # Exclusions for build artifacts, temp files, and .demo/
├── .gitleaks.toml                      # Gitleaks rule configuration
├── .hadolint.yaml                      # Hadolint Dockerfile linter configuration
├── .golangci.yml                       # golangci-lint v2 config (CI and local version pinned to 2.13.2)
├── .tool-versions                      # Pinned CLI tool versions (go, python, kubectl, kind, golangci-lint)
├── .yamllint                           # Yamllint configuration with relaxed line lengths
├── LICENSE                             # MIT license
├── Makefile                            # Automation targets: help, prereqs, lint, test, demo, clean
├── README.md                           # Project documentation, architecture, and verification status
├── SECURITY.md                         # Security reporting policy and reference code notice
├── app/                                # Go sample microservice with direct Vault API integration
│   ├── Dockerfile                      # Hardened non-root container image for sample-app
│   ├── go.mod / go.sum                 # Go dependency declarations
│   ├── main.go                         # HTTP server, Vault login, dynamic creds, and query handlers
│   └── main_test.go                    # Unit tests for handlers and Vault auth client
├── bootstrap/                          # Kind cluster bootstrap configuration
│   └── kind-config.yaml                # Kind cluster spec with loopback NodePort mappings
├── deployments/                        # Declarative Kubernetes workload manifests
│   ├── git-server/                     # In-cluster Git daemon deployment, service, and Dockerfile
│   ├── postgres/                       # PostgreSQL database deployment and service
│   ├── sample-app/                     # Sample application deployment
│   ├── vault/                          # HashiCorp Vault dev server deployment and service
│   └── vault-config/                   # One-shot Job configuring Vault K8s auth and DB engine
├── docs/                               # Deep-dive architectural and security documentation
│   ├── ARCHITECTURE.md                 # System architecture, sync waves, and direct API trade-offs
│   ├── threat-model.md                 # STRIDE threat assessment and trust boundaries
│   └── vault-production-readiness.md   # Production hardening guide (Raft, KMS unseal, mTLS)
├── examples/                           # Concrete generated service examples
│   └── order-service/                  # Example service generated by scripts/new-service.sh
├── golden-path-template/               # Scaffold template for onboarding new services
│   ├── Dockerfile                      # Skeleton container definition
│   ├── README.md                       # Service blueprint onboarding documentation
│   └── k8s/                            # Templated Deployment, Service, SA, and Vault role
├── gitops/                             # ArgoCD App-of-Apps declarative manifests
│   ├── root-app.yaml                   # Root Application watching gitops/apps/
│   └── apps/                           # Child Application specs (vault, postgres, config, app)
├── scripts/                            # Operational automation scripts
│   ├── bootstrap.sh                    # Kind cluster provisioning, image build, and ArgoCD bootstrap
│   ├── check-prereqs.sh                # Prerequisite and version verification script
│   ├── demo-rollback.sh                # Self-healing rollback demo script
│   ├── new-service.sh                  # Golden Path service scaffolding generator
│   └── verify-secrets.sh               # Dynamic secrets verification and rotation test script
└── tests/                              # Offline test automation
    └── static-checks.sh                # Test runner executing linters, schema checks, and tests
```

## Design decisions

- Direct application Vault API integration: The sample Go application authenticates directly against the Vault HTTP API using the projected Kubernetes ServiceAccount token instead of running the Vault Agent Injector sidecar. Tradeoff: eliminates sidecar container resource overhead and keeps secrets purely in memory without writing credentials to disk, but requires application code to include a lightweight Vault HTTP client.
- In-cluster loopback Git daemon: An Alpine-based `git daemon` pod runs inside the cluster in namespace `argocd` and exposes port 9418 over loopback NodePort 30418. Tradeoff: enables hermetic, offline-capable GitOps testing with zero external cloud dependencies or credentials, but is unauthenticated and intended strictly for local development.
- Isolated demo repository under `.demo/`: The rollback demonstration snapshots the repository working tree into `.demo/gitops-repo` (gitignored) and executes all breaking changes and reverts inside that throwaway repository. Tradeoff: protects project git history from synthetic failure commits and reverts, but requires initializing a local mirror clone on cluster bootstrap.
- Dev-mode Vault server: Vault runs in `-dev` mode with in-memory storage and an auto-unsealed root token (`root`). Tradeoff: provides instant bootstrap with zero cloud KMS configuration, but loses all state on pod restart and is not suitable for production without HA Raft storage and KMS auto-unseal.

## STATUS

The commit history was rebuilt into cohesive logical commits on `main`. The original pre-cleanup git history is permanently preserved in branch `backup/pre-cleanup`.

| Command | Result | Date |
|---|---|---|
| `make clean` | Success (cluster deleted, local temporary state removed) | 2026-10-17 |
| `make demo` | Success (cluster bootstrapped, Vault dynamic secrets verified, automated rollback passed) | 2026-10-17 |
| `make test` | Success (YAML check, kubeconform, shellcheck, Go unit tests, generator test, gitleaks clean) | 2026-10-17 |
| `make lint` | Success (go vet, golangci-lint, shellcheck, yamllint, hadolint, actionlint, kubeconform clean) | 2026-10-17 |
| `gitleaks detect --source . --no-git --no-banner` (tree) | Success (0 leaks found in clean working tree) | 2026-10-17 |
| `gitleaks detect --source . --no-banner` (history) | Success (0 leaks found across git history) | 2026-10-17 |
| `actionlint .github/workflows/ci.yml` (workflow lint) | Success (0 warnings, workflow syntax and action references valid) | 2026-10-17 |

### Not verified

- GitHub Actions workflows have not run on GitHub (validated only locally with actionlint and yamllint).
- Multi-replica Vault high availability under sustained load (tested with single-replica dev server).
- Ingress TLS termination with cert-manager (tested over loopback NodePort port forward).

## Limitations

- Vault dev mode: Vault runs in `-dev` mode with in-memory storage, no TLS (plaintext HTTP inside the pod network), and a documented throwaway root token (`root`). Production deployments require HA Raft storage, KMS auto-unseal, and mTLS as detailed in [docs/vault-production-readiness.md](docs/vault-production-readiness.md).
- In-cluster Git daemon security: The Git daemon operates over unauthenticated `git://` on loopback NodePort 30418. It lacks authentication, TLS, and access controls. Production GitOps requires authenticated HTTPS or SSH remotes.
- Direct API coupling: The application code directly manages Vault API authentication and database credential renewal rather than delegating to an external agent or CSI driver.
- Demo repository scope: Rollback tests execute in a throwaway git repository located at `.demo/gitops-repo`. This proves the ArgoCD self-healing mechanism without modifying the main repository branch history.

## License

[MIT](LICENSE)

Reference implementation, not client code.
