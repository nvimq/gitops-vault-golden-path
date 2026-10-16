#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat << 'EOF'
Usage: scripts/new-service.sh <service-name> [output-dir] [namespace]

Generate a standardized Golden Path service scaffold with:
  - Hardened Kubernetes Deployment (non-root, read-only rootfs, drop capabilities)
  - ClusterIP Service and ServiceAccount
  - HashiCorp Vault dynamic database auth policy and role binding
  - ArgoCD Application CRD
  - Dockerfile skeleton and CI pipeline snippet
  - Offline manifest validation via kubeconform

Arguments:
  service-name   Required. RFC-1123 compliant service name (e.g., payment-service)
  output-dir     Optional. Destination directory (default: examples/<service-name>)
  namespace      Optional. Kubernetes namespace (default: apps)

Options:
  -h, --help     Show this help message and exit

Example:
  scripts/new-service.sh payment-service
  scripts/new-service.sh order-service /tmp/order-service apps
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

if [[ -z "${1:-}" ]]; then
    echo "Error: missing required argument <service-name>" >&2
    usage >&2
    exit 1
fi

SERVICE_NAME="$1"
TARGET_DIR="${2:-examples/${SERVICE_NAME}}"
NAMESPACE="${3:-apps}"
CONTAINER_PORT="${CONTAINER_PORT:-8080}"
SERVICE_PORT="${SERVICE_PORT:-8080}"
GIT_REPO_URL="${GIT_REPO_URL:-git://git-server.argocd.svc.cluster.local:9418/repo.git}"
IMAGE="${IMAGE:-registry.example.internal/${SERVICE_NAME}:v1.0.0}"

# Validate service name against RFC 1123 subdomain rules
if [[ ! "${SERVICE_NAME}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
    echo "Error: service-name '${SERVICE_NAME}' must match RFC 1123 (lowercase alphanumeric and hyphens)" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMPLATE_DIR="${REPO_ROOT}/golden-path-template"

if [[ ! -d "${TEMPLATE_DIR}" ]]; then
    echo "Error: template directory not found at ${TEMPLATE_DIR}" >&2
    exit 1
fi

echo "==> Scaffolding Golden Path service '${SERVICE_NAME}' into ${TARGET_DIR}..."
mkdir -p "${TARGET_DIR}"

# Copy all template files into target directory
cp -R "${TEMPLATE_DIR}/"* "${TARGET_DIR}/"
cp "${TEMPLATE_DIR}/.gitlab-ci.yml" "${TARGET_DIR}/.gitlab-ci.yml" 2>/dev/null || true

# Replace placeholders safely across generated files
replace_vars() {
    local file="$1"
    if [[ -f "${file}" ]]; then
        # Use python for portable, cross-platform template substitution without sed delimiter issues
        python3 -c "
import sys
content = open(sys.argv[1], 'r', encoding='utf-8').read()
replacements = {
    '{{SERVICE_NAME}}': sys.argv[2],
    '{{NAMESPACE}}': sys.argv[3],
    '{{CONTAINER_PORT}}': sys.argv[4],
    '{{SERVICE_PORT}}': sys.argv[5],
    '{{GIT_REPO_URL}}': sys.argv[6],
    '{{IMAGE}}': sys.argv[7],
}
for k, v in replacements.items():
    content = content.replace(k, v)
with open(sys.argv[1], 'w', encoding='utf-8') as f:
    f.write(content)
" "${file}" "${SERVICE_NAME}" "${NAMESPACE}" "${CONTAINER_PORT}" "${SERVICE_PORT}" "${GIT_REPO_URL}" "${IMAGE}"
    fi
}

export -f replace_vars 2>/dev/null || true

find "${TARGET_DIR}" -type f | while read -r generated_file; do
    python3 -c "
import sys
path = sys.argv[1]
with open(path, 'r', encoding='utf-8') as f:
    content = f.read()
replacements = {
    '{{SERVICE_NAME}}': sys.argv[2],
    '{{NAMESPACE}}': sys.argv[3],
    '{{CONTAINER_PORT}}': sys.argv[4],
    '{{SERVICE_PORT}}': sys.argv[5],
    '{{GIT_REPO_URL}}': sys.argv[6],
    '{{IMAGE}}': sys.argv[7],
}
for k, v in replacements.items():
    content = content.replace(k, v)
with open(path, 'w', encoding='utf-8') as f:
    f.write(content)
" "${generated_file}" "${SERVICE_NAME}" "${NAMESPACE}" "${CONTAINER_PORT}" "${SERVICE_PORT}" "${GIT_REPO_URL}" "${IMAGE}"
done

echo "==> Validating generated Kubernetes manifests..."
if command -v kubeconform >/dev/null 2>&1; then
    kubeconform -summary -ignore-missing-schemas "${TARGET_DIR}/k8s"/*.yaml
    echo "==> Kubeconform validation passed!"
else
    echo "Notice: kubeconform not found; skipping schema validation."
fi

