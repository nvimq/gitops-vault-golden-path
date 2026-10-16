#!/usr/bin/env bash
set -euo pipefail

missing=0

check_tool() {
  local tool="$1"
  local install_cmd="$2"
  local ver_cmd="$3"

  if ! command -v "${tool}" >/dev/null 2>&1; then
    printf "  %-15s [MISSING] -> install: %s\n" "${tool}" "${install_cmd}"
    missing=$((missing + 1))
    return
  fi

  local version
  version=$(eval "${ver_cmd}" 2>&1)
  printf "  %-15s [OK] (%s)\n" "${tool}" "${version}"
}

echo "Checking prerequisites for gitops-vault-golden-path..."

check_tool "docker" "brew install --cask docker" "docker --version | awk '{print \$3}' | tr -d ','"

if command -v docker >/dev/null 2>&1; then
  if docker info >/dev/null 2>&1; then
    printf "  %-15s [OK] (daemon reachable)\n" "docker daemon"
  else
    printf "  %-15s [MISSING] -> ensure Docker Desktop / daemon is running\n" "docker daemon"
    missing=$((missing + 1))
  fi
fi

check_tool "kind" "brew install kind" "kind version | awk '{print \$2}'"
check_tool "kubectl" "brew install kubectl" "kubectl version --client 2>/dev/null | awk '/Client Version:/ {print \$3}'"
check_tool "kubeconform" "brew install kubeconform" "kubeconform -v 2>&1 | awk '{print \$1}'"
check_tool "shellcheck" "brew install shellcheck" "shellcheck --version | awk '/version:/ {print \$2}'"
check_tool "go" "brew install go" "go version | awk '{print \$3}'"
check_tool "python3" "brew install python3" "python3 --version | awk '{print \$2}'"
check_tool "git" "brew install git" "git --version | awk '{print \$3}'"
check_tool "curl" "brew install curl" "curl --version 2>&1 | awk 'NR==1 {print \$2}'"
check_tool "jq" "brew install jq" "jq --version 2>&1 | awk '{print \$NF}'"
check_tool "yamllint" "brew install yamllint" "yamllint --version | awk '{print \$NF}'"
check_tool "actionlint" "brew install actionlint" "actionlint -version 2>&1 | awk 'NR==1 {print \$1}'"
check_tool "hadolint" "brew install hadolint" "hadolint --version | awk '{print \$NF}'"
check_tool "gitleaks" "brew install gitleaks" "gitleaks version 2>&1 | awk '{print \$1}'"

if [ "${missing}" -ne 0 ]; then
  echo ""
  echo "Error: ${missing} required prerequisite(s) missing."
  exit 1
fi

echo "All prerequisites satisfied."
