#!/usr/bin/env bash
# Check that the tools a make target needs are installed.
#
#   scripts/check-prereqs.sh [lint|test|demo|scan|all]     (default: all)
#
# lint: what `make lint` runs.   test: what `make test` runs.
# demo: what `make demo` runs (cluster and container tools are only needed here).
# scan: what the gitleaks targets run.   all: every profile.
set -euo pipefail

profile="${1:-all}"
case "${profile}" in
  lint|test|demo|scan|all) ;;
  *)
    echo "usage: $0 [lint|test|demo|scan|all]" >&2
    exit 2
    ;;
esac

missing=0

# wanted <profile>...: true when the selected profile is one of the arguments (or all).
wanted() {
  [[ "${profile}" == "all" ]] && return 0
  local p
  for p in "$@"; do
    [[ "${p}" == "${profile}" ]] && return 0
  done
  return 1
}

# check_tool "<profiles>" <tool> "<install hint>" "<version command>"
check_tool() {
  local profiles="$1" tool="$2" install_cmd="$3" ver_cmd="$4"
  # shellcheck disable=SC2086
  wanted ${profiles} || return 0
  if ! command -v "${tool}" >/dev/null 2>&1; then
    printf "  %-15s [MISSING] -> install: %s\n" "${tool}" "${install_cmd}"
    missing=$((missing + 1))
    return 0
  fi
  local version
  version=$(eval "${ver_cmd}" 2>&1 | head -n 1) || true
  printf "  %-15s [OK] (%s)\n" "${tool}" "${version}"
}

# docker daemon must be reachable for the demo profile
check_docker_daemon() {
  wanted demo || return 0
  command -v docker >/dev/null 2>&1 || return 0
  if docker info >/dev/null 2>&1; then
    printf "  %-15s [OK] (daemon reachable)\n" "docker daemon"
  else
    printf "  %-15s [MISSING] -> ensure Docker Desktop / daemon is running\n" "docker daemon"
    missing=$((missing + 1))
  fi
}

# golangci-lint v2 is required (the repo config uses `version: "2"`)
check_golangci_lint() {
  wanted lint || return 0
  if ! command -v golangci-lint >/dev/null 2>&1; then
    printf "  %-15s [MISSING] -> install: %s\n" "golangci-lint" "brew install golangci-lint"
    missing=$((missing + 1))
    return 0
  fi
  local version
  version=$(golangci-lint version 2>&1 | awk '/has version/ {print $4}')
  if [[ "${version}" == 2.* ]]; then
    printf "  %-15s [OK] (%s)\n" "golangci-lint" "${version}"
  else
    printf "  %-15s [MISSING] -> found %s, v2.x required: brew upgrade golangci-lint\n" "golangci-lint" "${version:-unknown}"
    missing=$((missing + 1))
  fi
}

echo "Checking prerequisites for gitops-vault-golden-path (profile: ${profile})..."

check_tool "lint test" "go" "brew install go" "go version | awk '{print \$3}'"
check_tool "test demo" "python3" "brew install python3" "python3 --version | awk '{print \$2}'"
check_tool "demo" "docker" "brew install --cask docker" "docker --version | awk '{print \$3}' | tr -d ','"
check_tool "demo" "kind" "brew install kind" "kind version | awk '{print \$2}'"
check_tool "demo" "kubectl" "brew install kubectl" "kubectl version --client 2>/dev/null | awk '/Client Version:/ {print \$3}'"
check_tool "demo" "git" "brew install git" "git --version | awk '{print \$3}'"
check_tool "demo" "curl" "brew install curl" "curl --version | awk 'NR==1 {print \$2}'"
check_tool "lint test" "kubeconform" "brew install kubeconform" "kubeconform -v"
check_tool "lint test" "shellcheck" "brew install shellcheck" "shellcheck --version | awk '/version:/ {print \$2}'"
check_tool "test" "gitleaks" "brew install gitleaks" "gitleaks version"
check_tool "lint" "yamllint" "brew install yamllint" "yamllint --version | awk '{print \$NF}'"
check_tool "lint" "actionlint" "brew install actionlint" "actionlint -version"
check_tool "lint" "hadolint" "brew install hadolint" "hadolint --version | awk '{print \$NF}'"
check_golangci_lint
check_docker_daemon

if [ "${missing}" -ne 0 ]; then
  echo ""
  echo "Error: ${missing} required prerequisite(s) missing for profile '${profile}'." >&2
  exit 1
fi

echo "All prerequisites satisfied for profile '${profile}'."
