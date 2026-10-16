#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

echo "============================================================"
echo " [TEST] Running Offline Static Checks"
echo "============================================================"

# 1. YAML Syntax Check via PyYAML
echo "==> 1. Validating YAML syntax across all manifests..."
python3 -c "
import collections.abc, collections
collections.Hashable = collections.abc.Hashable
import glob, sys, yaml

failed = False
yaml_files = glob.glob('**/*.yaml', recursive=True) + glob.glob('**/*.yml', recursive=True)
# Exclude git or hidden dirs
yaml_files = [f for f in yaml_files if not f.startswith('.git/')]

for f in yaml_files:
    try:
        with open(f, 'r', encoding='utf-8') as stream:
            # Multi-document yaml loader
            list(yaml.safe_load_all(stream))
    except Exception as e:
        print(f'YAML error in {f}: {e}', file=sys.stderr)
        failed = True

if failed:
    sys.exit(1)
print(f'Successfully validated {len(yaml_files)} YAML files.')
"

# 2. Kubernetes Manifest Validation via Kubeconform
echo "==> 2. Validating Kubernetes manifests with kubeconform..."
if command -v kubeconform >/dev/null 2>&1; then
    kubeconform -summary -ignore-missing-schemas \
        deployments/git-server/*.yaml \
        deployments/vault/*.yaml \
        deployments/postgres/*.yaml \
        deployments/vault-config/*.yaml \
        deployments/sample-app/*.yaml \
        gitops/*.yaml \
        gitops/apps/*.yaml \
        examples/order-service/k8s/*.yaml
    echo "==> Kubeconform checks passed."
else
    echo "Warning: kubeconform not installed, skipping schema checks."
fi

# 3. ShellCheck Analysis
echo "==> 3. Running shellcheck on shell scripts..."
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck \
        scripts/check-prereqs.sh \
        scripts/bootstrap.sh \
        scripts/new-service.sh \
        scripts/verify-secrets.sh \
        scripts/demo-rollback.sh \
        deployments/git-server/entrypoint.sh \
        tests/static-checks.sh
    echo "==> ShellCheck checks passed with 0 warnings."
else
    echo "Warning: shellcheck not installed, skipping."
fi

# 4. App Unit Tests
echo "==> 4. Running Go unit tests with race detection..."
(cd "${REPO_ROOT}/app" && go test -v -race ./...)

# 5. Golden Path Generator Test
echo "==> 5. Testing Golden Path service generator..."
TMP_SERVICE_DIR="$(mktemp -d -t golden-path-test-XXXXXX)"
"${REPO_ROOT}/scripts/new-service.sh" test-ci-service "${TMP_SERVICE_DIR}" apps

if command -v kubeconform >/dev/null 2>&1; then
    kubeconform -summary -ignore-missing-schemas "${TMP_SERVICE_DIR}/k8s"/*.yaml
fi
rm -r "${TMP_SERVICE_DIR}"
echo "==> Golden Path generator test passed."

# 6. Gitleaks Secret Detection
echo "==> 6. Running gitleaks detect..."
if command -v gitleaks >/dev/null 2>&1; then
    gitleaks detect --source "${REPO_ROOT}" --no-banner
    gitleaks detect --source "${REPO_ROOT}" --no-git --no-banner
    echo "==> Gitleaks verified: no secret leaks found."
else
    echo "Warning: gitleaks not installed, skipping."
fi

echo "============================================================"
echo " [SUCCESS] All Offline Static Checks Passed!"
echo "============================================================"
