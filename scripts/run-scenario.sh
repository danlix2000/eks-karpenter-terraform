#!/usr/bin/env bash
# Run or clean up one test scenario and save the output under tests/results/.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly SCENARIOS_DIR="${REPO_ROOT}/tests/scenarios"
readonly RESULTS_DIR="${REPO_ROOT}/tests/results"

usage() {
  cat <<USAGE
Usage: $(basename "$0") <scenario> [run|cleanup]
       $(basename "$0") --list

Run a scenario from tests/scenarios/ and save its output to tests/results/.
The scenario removes its resources at the end unless KEEP_RESOURCES=true.
USAGE
}

list_scenarios() {
  find "${SCENARIOS_DIR}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort
}

main() {
  local scenario="${1:-}" action="${2:-run}" log_file

  case "${scenario}" in
    "" | -h | --help)
      usage
      [[ -n "${scenario}" ]] || exit 2
      exit 0
      ;;
    --list)
      list_scenarios
      exit 0
      ;;
  esac
  [[ -f "${SCENARIOS_DIR}/${scenario}/run.sh" ]] \
    || fail "Unknown scenario ${scenario}. Available: $(list_scenarios | tr '\n' ' ')"
  [[ "${action}" == "run" || "${action}" == "cleanup" ]] || fail "Unknown action ${action}. Use run or cleanup."

  require_tools aws kubectl terraform jq envsubst curl
  check_credential_env
  check_aws_identity >/dev/null
  cluster_exists || fail "Cluster ${CLUSTER_NAME} does not exist. Run make apply first."
  check_api_access
  load_terraform_outputs
  use_cluster_kubeconfig
  "${LIB_DIR}/render-manifests.sh" >/dev/null

  if [[ "${action}" == "run" ]]; then
    kubectl wait --for=condition=Ready ec2nodeclass/default --timeout=10s >/dev/null 2>&1 \
      || fail "The default EC2NodeClass is not ready. Run make karpenter first."
  fi

  mkdir -p "${RESULTS_DIR}"
  log_file="${RESULTS_DIR}/${scenario}-${action}-$(date -u +%Y%m%dT%H%M%SZ).log"
  export SCENARIO_NAME="${scenario}"
  info "Scenario ${scenario} (${action}), log: ${log_file#"${REPO_ROOT}/"}"
  bash "${SCENARIOS_DIR}/${scenario}/run.sh" "${action}" 2>&1 | tee "${log_file}"
}

main "$@"
