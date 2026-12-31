#!/usr/bin/env bash
# Apply the plan saved by scripts/plan.sh, after checking that the AWS identity, the state backend and
# the plan still match the deployment in config.env.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/state-lib.sh
source "${LIB_DIR}/state-lib.sh"

usage() {
  cat <<USAGE
Usage: $(basename "$0") [--confirm <account>/<region>/<cluster>] [--help]

Apply the plan saved by make plan. A plan that deletes or replaces resources
needs a confirmation, either at the prompt or with --confirm.
USAGE
}

main() {
  local confirmation="" plan deletions
  case "${1:-}" in
    "") ;;
    --confirm) confirmation="${2:?--confirm needs a deployment ID}" ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac

  require_tools terraform sha256sum
  [[ -f "${PLAN_FILE}" ]] || fail "No saved plan. Run make plan first."
  require_deployment
  require_backend
  plan_record_matches || fail "The saved plan was not made for ${DEPLOYMENT_ID} by make plan, or it has changed since. Run make plan again."

  plan="$(terraform -chdir="${TF_DIR}" show -json "${PLAN_FILE}")" || fail "Cannot read the saved plan. Run make plan again."
  jq -e --arg account "${AWS_ACCOUNT_ID}" --arg region "${AWS_REGION}" --arg cluster "${CLUSTER_NAME}" '
    .variables | .aws_account_id.value == $account and .region.value == $region and .cluster_name.value == $cluster' \
    <<<"${plan}" >/dev/null || fail "The variables of the saved plan do not match ${DEPLOYMENT_ID}. Run make plan again."

  deletions="$(jq -r '.resource_changes[]? | select(.change.actions | index("delete")) | "  \(.address)"' <<<"${plan}")"
  if [[ -n "${deletions}" ]]; then
    log "This plan deletes or replaces these resources of ${DEPLOYMENT_ID}:"
    log "${deletions}"
    confirm_deployment "${confirmation}"
  fi

  info "Applying the saved plan to ${DEPLOYMENT_ID}"
  trap 'rm -f "${PLAN_FILE}" "${PLAN_RECORD}"' EXIT
  terraform -chdir="${TF_DIR}" apply -input=false "${PLAN_FILE}"
}

main "$@"
