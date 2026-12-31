#!/usr/bin/env bash
# Render the manifest templates in kubernetes/ and tests/scenarios/ into .rendered/.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/state-lib.sh
source "${LIB_DIR}/state-lib.sh"

# envsubst replaces only these variables, so other dollar signs stay untouched
# shellcheck disable=SC2016
readonly TEMPLATE_VARS='${CLUSTER_NAME} ${KARPENTER_NODE_ROLE} ${AMI_ALIAS} ${AMI_ALIAS_DRIFT_TARGET}'

usage() {
  cat <<USAGE
Usage: $(basename "$0") [--offline] [--help]

Render the manifest templates into .rendered/. By default the values come from
the Terraform outputs of the deployed environment.

Options:
  --offline   Use environment variables and naming conventions only, without
              Terraform state or AWS access (for validation and CI)
  --help      Show this help
USAGE
}

main() {
  local mode="terraform" file relative count=0
  case "${1:-}" in
    "") ;;
    --offline) mode="offline" ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac

  require_tools envsubst find
  if [[ "${mode}" == "terraform" ]]; then
    require_deployment
    load_terraform_outputs
  else
    export CLUSTER_NAME="${CLUSTER_NAME:-${DEFAULT_CLUSTER_NAME}}"
    export KARPENTER_NODE_ROLE="${KARPENTER_NODE_ROLE:-${CLUSTER_NAME}-karpenter-node}"
  fi

  rm -rf "${RENDERED_DIR}"
  while IFS= read -r -d '' file; do
    relative="${file#"${REPO_ROOT}/"}"
    mkdir -p "${RENDERED_DIR}/$(dirname "${relative}")"
    envsubst "${TEMPLATE_VARS}" <"${file}" >"${RENDERED_DIR}/${relative}"
    count=$((count + 1))
  done < <(find "${REPO_ROOT}/kubernetes" "${REPO_ROOT}/tests/scenarios" -name '*.yaml' -print0 | sort -z)

  if grep -rnE '\$\{[A-Z_]+\}' "${RENDERED_DIR}"; then
    fail "Some template variables were not rendered"
  fi
  log "Rendered ${count} manifests into ${RENDERED_DIR#"${REPO_ROOT}/"}/ (${mode} values)"
}

main "$@"
