#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

CLUSTER_NAME="gitops-vault"
KIND_CONFIG="${REPO_ROOT}/bootstrap/kind-config.yaml"
ARGOCD_VERSION="v2.12.3"
ARGOCD_MANIFEST="https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"
LOCAL_GIT_URL="git://127.0.0.1:19418/repo.git"

echo "============================================================"
echo " [BOOTSTRAP] GitOps Vault Golden Path Cluster Setup"
echo " Cluster: ${CLUSTER_NAME}"
echo "============================================================"

# Step 1: Kind Cluster Provisioning
if kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
    echo "==> Kind cluster '${CLUSTER_NAME}' already exists."
else
    echo "==> Creating kind cluster '${CLUSTER_NAME}'..."
    kind create cluster --config "${KIND_CONFIG}" --name "${CLUSTER_NAME}"
fi

kubectl cluster-info --context "kind-${CLUSTER_NAME}"

# Step 2: Build local application and git-server images
echo "==> Building local container images..."
docker build -t sample-app:v1.0.0 "${REPO_ROOT}/app"
docker build -t git-server:latest "${REPO_ROOT}/deployments/git-server"

# Step 3: Load locally built images into kind cluster
echo "==> Loading locally built images into kind cluster '${CLUSTER_NAME}'..."
kind load docker-image sample-app:v1.0.0 --name "${CLUSTER_NAME}"
kind load docker-image git-server:latest --name "${CLUSTER_NAME}"

# Step 4: Deploy In-Cluster Git Server
echo "==> Setting up in-cluster Git server in namespace 'argocd'..."
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "${REPO_ROOT}/deployments/git-server/git-server.yaml"

echo "==> Waiting for git-server pod to be ready..."
kubectl -n argocd rollout status deployment/git-server --timeout=60s

# Step 5: Snapshot the working tree into a throwaway repo and push it to the in-cluster Git server.
# The demo repo lives in .demo/ (gitignored) so the rollback demo never writes commits into this project's history.
echo "==> Pushing snapshot of the working tree to in-cluster Git server..."
DEMO_REPO="${REPO_ROOT}/.demo/gitops-repo"
mkdir -p "${DEMO_REPO}"
if [[ ! -d "${DEMO_REPO}/.git" ]]; then
    git init -q -b main "${DEMO_REPO}"
    git -C "${DEMO_REPO}" config user.name "gitops-demo"
    git -C "${DEMO_REPO}" config user.email "gitops-demo@example.invalid"
fi
find "${DEMO_REPO}" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
git ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' f; do
    [[ -e "${f}" ]] || continue
    mkdir -p "${DEMO_REPO}/$(dirname "${f}")"
    cp -p "${f}" "${DEMO_REPO}/${f}"
done
git -C "${DEMO_REPO}" add -A
if ! git -C "${DEMO_REPO}" diff --cached --quiet; then
    git -C "${DEMO_REPO}" commit -q -m "chore: snapshot for gitops demo"
fi
PUSH_SUCCESS=0
for i in $(seq 1 15); do
    if git -C "${DEMO_REPO}" push "${LOCAL_GIT_URL}" HEAD:main 2>/dev/null; then
        PUSH_SUCCESS=1
        echo "==> Git repository pushed successfully."
        break
    fi
    echo "Waiting for Git server port (attempt $i/15)..."
    sleep 2
done
if [[ ${PUSH_SUCCESS} -eq 0 ]]; then
    echo "Error: failed to push to ${LOCAL_GIT_URL}" >&2
    exit 1
fi

# Step 6: Install ArgoCD
echo "==> Installing ArgoCD (${ARGOCD_VERSION})..."
kubectl apply -n argocd -f "${ARGOCD_MANIFEST}"

echo "==> Waiting for ArgoCD controllers to become available..."
kubectl -n argocd rollout status deployment/argocd-repo-server --timeout=180s
kubectl -n argocd rollout status deployment/argocd-server --timeout=180s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=180s 2>/dev/null || \
kubectl -n argocd rollout status deployment/argocd-application-controller --timeout=180s 2>/dev/null || true

# Step 7: Deploy ArgoCD Root Application (App-of-Apps)
echo "==> Deploying GitOps Root Application..."
kubectl apply -f "${REPO_ROOT}/gitops/root-app.yaml"

echo "==> Waiting for child applications to be discovered and synchronized..."
# Wait for Vault and Postgres deployments to become ready
echo "==> Waiting for Vault and Postgres..."
START_WAIT=$(date +%s)
while true; do
    if kubectl -n vault get deployment vault >/dev/null 2>&1 && \
       kubectl -n postgres get deployment postgres >/dev/null 2>&1; then
        break
    fi
    NOW=$(date +%s)
    if [[ $((NOW - START_WAIT)) -ge 90 ]]; then
        echo "Notice: Triggering manual root-app sync..."
        kubectl -n argocd patch app root-app --type merge -p '{"operation":{"sync":{"revision":"HEAD"}}}' 2>/dev/null || true
        break
    fi
    sleep 3
done

kubectl -n vault rollout status deployment/vault --timeout=300s
kubectl -n postgres rollout status deployment/postgres --timeout=300s

echo "==> Waiting for vault-config configuration Job to complete..."
# Trigger vault-config sync if not yet created
START_WAIT=$(date +%s)
while true; do
    if kubectl -n vault get job vault-config >/dev/null 2>&1; then
        break
    fi
    NOW=$(date +%s)
    if [[ $((NOW - START_WAIT)) -ge 60 ]]; then
        echo "Notice: Syncing vault-config Application directly..."
        kubectl apply -f "${REPO_ROOT}/deployments/vault-config/vault-config-job.yaml"
        break
    fi
    sleep 2
done

kubectl -n vault wait --for=condition=complete job/vault-config --timeout=180s

echo "==> Waiting for sample-app deployment to be ready in namespace 'apps'..."
START_WAIT=$(date +%s)
while true; do
    if kubectl -n apps get deployment sample-app >/dev/null 2>&1; then
        break
    fi
    NOW=$(date +%s)
    if [[ $((NOW - START_WAIT)) -ge 60 ]]; then
        echo "Notice: Syncing sample-app Application directly..."
        kubectl apply -f "${REPO_ROOT}/deployments/sample-app/deployment.yaml"
        break
    fi
    sleep 2
done

kubectl -n apps rollout status deployment/sample-app --timeout=300s

echo "============================================================"
echo " [SUCCESS] GitOps Vault Golden Path Cluster is Ready!"
echo " In-Cluster Git: ${LOCAL_GIT_URL}"
echo " ArgoCD UI:      https://127.0.0.1:8080 (port-forward as needed)"
echo " Vault Dev API:  http://127.0.0.1:18200"
echo " Sample App:     http://127.0.0.1:18080"
echo "============================================================"
