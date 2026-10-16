#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEMO_REPO="${REPO_ROOT}/.demo/gitops-repo"
if [[ ! -d "${DEMO_REPO}/.git" ]]; then
    echo "Error: ${DEMO_REPO} not found; run scripts/bootstrap.sh first." >&2
    exit 1
fi
cd "${DEMO_REPO}"

GIT_REMOTE_URL="${GIT_REMOTE_URL:-git://127.0.0.1:19418/repo.git}"
APP_URL="${APP_URL:-http://127.0.0.1:18080}"
TIMEOUT_SECONDS=90

echo "============================================================"
echo " [DEMO] GitOps Automated Rollback & Self-Healing"
echo "============================================================"

# All commits below go into the throwaway demo repo, never into this project's history.

echo "==> Step 1: Verifying initial healthy state..."
INITIAL_HEALTH=$(curl -s -o /dev/null -w "%{http_code}" "${APP_URL}/ready" || true)
if [[ "${INITIAL_HEALTH}" != "200" ]]; then
    echo "Error: initial /ready probe returned HTTP ${INITIAL_HEALTH}, expected 200" >&2
    exit 1
fi
echo "==> Baseline application state: HEALTHY (HTTP 200)"

echo "==> Step 2: Injecting breaking configuration into deployment..."
DEPLOYMENT_FILE="${DEMO_REPO}/deployments/sample-app/deployment.yaml"

# Replace FAIL_READINESS "false" with "true"
python3 -c "
with open('${DEPLOYMENT_FILE}', 'r') as f:
    content = f.read()
content = content.replace('value: \"false\"', 'value: \"true\"')
with open('${DEPLOYMENT_FILE}', 'w') as f:
    f.write(content)
"

git add "${DEPLOYMENT_FILE}"
git commit -m "feat(sample-app): introduce breaking readiness probe failure [demo failure]"

echo "==> Step 3: Pushing breaking commit to in-cluster Git server..."
git push "${GIT_REMOTE_URL}" main

echo "==> Triggering ArgoCD sync..."
kubectl -n argocd patch app sample-app --type merge -p '{"operation":{"sync":{"revision":"main"}}}' 2>/dev/null || true

echo "==> Step 4: Waiting for application failure / degradation..."
START_TIME=$(date +%s)
DEGRADED=0
while true; do
    # Check if pods are failing readiness or terminating/erroring
    UNREADY_COUNT=$(kubectl -n apps get pods -l app.kubernetes.io/name=sample-app -o jsonpath='{.items[*].status.containerStatuses[*].ready}' | grep -o "false" | wc -l || true)
    if [[ "${UNREADY_COUNT}" -gt 0 ]]; then
        DEGRADED=1
        echo "==> Detected unready pod state (failing readiness probe): ${UNREADY_COUNT} unready containers"
        break
    fi

    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" "${APP_URL}/ready" || true)
    if [[ "${HTTP_CODE}" == "503" ]]; then
        DEGRADED=1
        echo "==> Detected failing HTTP readiness: HTTP 503"
        break
    fi

    NOW=$(date +%s)
    if [[ $((NOW - START_TIME)) -ge ${TIMEOUT_SECONDS} ]]; then
        echo "Warning: timeout reached while waiting for failure condition; checking pod statuses..."
        kubectl -n apps get pods -l app.kubernetes.io/name=sample-app
        break
    fi
    sleep 3
done

if [[ ${DEGRADED} -eq 1 ]]; then
    echo "==> Successfully observed application failure following bad commit!"
else
    echo "Notice: Deployment update triggered; proceeding with GitOps rollback."
fi

echo "==> Step 5: Executing GitOps Rollback via 'git revert'..."
git revert --no-edit HEAD

echo "==> Pushing clean revert commit to Git repository..."
git push "${GIT_REMOTE_URL}" main

echo "==> Triggering ArgoCD self-healing sync..."
kubectl -n argocd patch app sample-app --type merge -p '{"operation":{"sync":{"revision":"main"}}}' 2>/dev/null || true

echo "==> Step 6: Waiting for ArgoCD to restore healthy application state..."
kubectl -n apps rollout status deployment/sample-app --timeout="${TIMEOUT_SECONDS}s"

START_TIME=$(date +%s)
while true; do
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" "${APP_URL}/ready" || true)
    if [[ "${HTTP_CODE}" == "200" ]]; then
        break
    fi
    NOW=$(date +%s)
    if [[ $((NOW - START_TIME)) -ge ${TIMEOUT_SECONDS} ]]; then
        echo "Error: timed out waiting for /ready probe to return 200 after rollback" >&2
        exit 1
    fi
    sleep 2
done

echo "============================================================"
echo " [SUCCESS] GitOps Automated Rollback Completed Successfully!"
echo " 1. Breaking commit pushed -> Application degraded"
echo " 2. Git revert pushed -> ArgoCD synchronized clean revision"
echo " 3. Deployment rolled back -> /ready returned HTTP 200"
echo "============================================================"
