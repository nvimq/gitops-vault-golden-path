# Threat Model & Security Posture

This threat model analyzes the trust boundaries, threat actors, attack vectors, and mitigations across the GitOps Vault Golden Path stack using the STRIDE methodology.

---

## 1. Trust Boundaries

```
[ Developer / Workstation ]
          │ (1. Git Protocol over Loopback Port 19418)
          ▼
┌───────────────────────── Kind Cluster ──────────────────────────┐
│ [ Git Server (argocd) ]                                         │
│          │ (2. Git Protocol in-cluster)                         │
│          ▼                                                      │
│ [ ArgoCD Controllers (argocd) ]                                 │
│          │ (3. Kubernetes API server operations)                │
│          ▼                                                      │
│ ┌───────────────────────────┬─────────────────────────────────┐ │
│ │ Namespace: vault          │ Namespace: apps                 │ │
│ │ [ Vault Server ]          │ [ sample-app Pod ]              │ │
│ │       ▲                   │       │ (4. Token / Credentials)│ │
│ │       └───────────────────┼───────┘                         │ │
│ └───────────────────────────┴─────────────────────────────────┘ │
│          │ (5. PostgreSQL Connection Pool)                      │
│          ▼                                                      │
│ [ PostgreSQL Database (postgres) ]                              │
└─────────────────────────────────────────────────────────────────┘
```

1. **Boundary 1 (Developer to Git Server)**: Unauthenticated in local demo (bound to loopback `127.0.0.1:19418`). In production, this boundary requires SSH public key auth or HTTPS with OIDC/mTLS.
2. **Boundary 2 (Git Server to ArgoCD)**: In-cluster network communication over `git://`.
3. **Boundary 3 (ArgoCD to Kubernetes API)**: Handled via in-cluster ServiceAccount RBAC.
4. **Boundary 4 (sample-app to Vault)**: Kubernetes ServiceAccount JWT exchange for short-lived Vault token.
5. **Boundary 5 (Vault & sample-app to PostgreSQL)**: Role creation and database queries.

---

## 2. STRIDE Assessment Matrix

| Threat Category | Potential Attack Vector | Impact | Mitigations in Reference Architecture |
| :--- | :--- | :--- | :--- |
| **Spoofing** | Rogue pod attempts to masquerade as `sample-app` to obtain database credentials. | High: Unauthorized database access. | Vault validates Pod ServiceAccount identity via Kubernetes `TokenReview` API. Bound namespace (`apps`) and bound ServiceAccount (`sample-app`) enforced. |
| **Tampering** | Malicious commit pushed to Git repository modifies container image or probes. | High: Deployment of compromised binary or outage. | GitOps immutability: all deployments driven by declarative Git history. Demonstrated rollback mechanism instantly reverts malicious or broken changes. |
| **Repudiation** | Operator claims an unauthorized database query was executed by someone else. | Medium: Inability to audit queries. | Vault dynamic credentials assign unique role names (`v-kubernet-app-ro-...`) per pod/lease. Database logs trace every query to a distinct dynamic user. |
| **Information Disclosure** | Database credentials leaked in application logs or `/info` HTTP endpoint. | Critical: Credential exposure. | Application code explicitly strips passwords from all JSON serialization and HTTP endpoints. Secrets exist only in ephemeral process memory. |
| **Denial of Service** | Application pod crash-loops due to bad configuration or expired credentials. | High: Service downtime. | Rolling update strategy with `maxUnavailable: 0`. Readiness probes gate traffic. Exponential backoff retry on credential refresh. |
| **Elevation of Privilege** | Container escape or root breakout within application pod. | Critical: Host or node compromise. | Strict Pod Security Standards: `runAsNonRoot: true` (UID 10001), `readOnlyRootFilesystem: true`, Linux capabilities dropped (`ALL`), seccomp runtime default. |

---

## 3. Dev-Mode Inherent Limitations & Production Deviations

| Feature | Reference Implementation (Dev Mode) | Production Requirement |
| :--- | :--- | :--- |
| **Storage Engine** | In-memory (`in-memory`, lost on pod restart) | High-Availability Raft consensus across 3 or 5 distributed nodes |
| **Sealing / Encryption Key** | Auto-unsealed with hardcoded `root` token | Cloud KMS (AWS KMS, GCP KMS, Azure Key Vault) auto-unseal with Shamir threshold backup |
| **Transport Layer Security** | HTTP plaintext (`http://...:8200`) | End-to-end TLS 1.3 with mutual TLS (mTLS) and automated certificate rotation |
| **Root Token Lifecycle** | Documented throwaway dev token (`root`) | Root token revoked immediately post-initialization; all access via IAM/OIDC roles |
| **Network Boundaries** | Open container network | Kubernetes NetworkPolicies restricting port 8200 to authorized namespaces |
