# Vault Production Readiness Guide

This guide details the architectural, operational, and cryptographic upgrades required to transition HashiCorp Vault from the local dev-mode reference implementation to a production deployment.

---

## 1. High Availability (HA) & Storage Architecture

In the reference demo, Vault runs in `-dev` mode with an ephemeral in-memory storage engine. In production:

### Recommended Pattern: Integrated Raft Storage
- Run Vault as a **StatefulSet** with an odd number of replicas (3 or 5 nodes) across separate availability zones.
- Use HashiCorp's **Integrated Raft Storage**:
  ```hcl
  storage "raft" {
    path    = "/vault/data"
    node_id = "node-1"

    retry_join {
      leader_api_addr = "https://vault-0.vault-internal:8200"
    }
    retry_join {
      leader_api_addr = "https://vault-1.vault-internal:8200"
    }
    retry_join {
      leader_api_addr = "https://vault-2.vault-internal:8200"
    }
  }

  ha_enabled = "true"
  cluster_addr = "https://POD_IP:8201"
  api_addr     = "https://vault.example.internal:8200"
  ```
- Back persistent volumes with high-IOPS block storage (e.g., AWS EBS `gp3`, GCP Persistent Disk SSD).

---

## 2. Automated Unsealing via Cloud KMS

In dev mode, Vault automatically unseals in memory. Production Vault instances require automated unsealing backed by hardware or cloud Key Management Services (KMS).

### AWS KMS Auto-Unseal Example:
```hcl
seal "awskms" {
  region     = "us-east-1"
  kms_key_id = "arn:aws:kms:us-east-1:123456789012:key/your-key-id"
}
```

### Key Management Lifecycle:
1. When Vault boots, it contacts KMS with IAM credentials assigned via IRSA (IAM Roles for Service Accounts) or instance profiles.
2. The KMS decrypts the unseal master key and unseals Vault automatically without operator intervention.
3. Recovery unseal keys (Shamir shares) are generated during `vault operator init` and stored in separate secure vaults or distributed among senior security leads.

---

## 3. Mutual TLS (mTLS) & End-to-End Encryption

Plaintext HTTP communication is strictly forbidden in production.

1. **Listener Configuration**:
   ```hcl
   listener "tcp" {
     address       = "0.0.0.0:8200"
     tls_cert_file = "/vault/tls/tls.crt"
     tls_key_file  = "/vault/tls/tls.key"
     tls_min_version = "tls13"
   }
   ```
2. **Automated Certificate Rotation**:
   - Deploy `cert-manager` inside the cluster.
   - Issue internal certificates using a trusted internal CA or HashiCorp Vault's own PKI engine.
   - Rotate server certificates every 30 to 90 days with automatic pod reload.

---

## 4. Hardening Kubernetes Authentication

In the demo, Kubernetes auth is configured with default ServiceAccount tokens. For production hardening:

1. **Audience-Bound Tokens**:
   Configure projected ServiceAccount tokens with a specific audience (`vault`):
   ```yaml
   spec:
     containers:
       - name: app
         volumeMounts:
           - mountPath: /var/run/secrets/tokens
             name: vault-token
     volumes:
       - name: vault-token
         projected:
           sources:
             - serviceAccountToken:
                 path: vault-token
                 expirationSeconds: 600
                 audience: "vault"
   ```
2. **Vault Role Scoping**:
   Bind roles strictly to namespaces, service accounts, and token TTL limits:
   ```bash
   vault write auth/kubernetes/role/production-app \
     bound_service_account_names="production-app" \
     bound_service_account_namespaces="production" \
     audience="vault" \
     policies="production-app" \
     ttl="15m" \
     max_ttl="1h"
   ```

---

## 5. Audit Logging & Compliance Monitoring

1. **File / Syslog Audit Device**:
   Enable audit logging immediately after initialization:
   ```bash
   vault audit enable file file_path=/vault/audit/vault-audit.log
   ```
2. **Log Streaming**:
   - Stream audit logs to a centralized, tamper-proof SIEM (Splunk, Elastic, AWS CloudWatch) via FluentBit or Vector.
   - Verify that Vault hashes sensitive request payloads with HMAC-SHA256 to prevent plain credential leaks in audit logs while preserving correlation ability.

---

## 6. Disaster Recovery & Snapshot Backups

1. **Automated Raft Snapshots**:
   Deploy a Kubernetes CronJob to execute scheduled Raft snapshots:
   ```bash
   vault operator raft snapshot save /backup/vault-$(date +%Y%m%d%H%M%S).snap
   ```
2. **Encrypted Object Storage Backup**:
   Encrypt snapshots with a distinct external public key before pushing to Amazon S3 (with Object Lock / WORM) or Google Cloud Storage.
3. **Disaster Recovery Drills**:
   Quarterly recovery drills restoring snapshots to an isolated staging cluster to measure Mean Time to Recovery (MTTR) and verify snapshot integrity.
