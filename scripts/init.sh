#!/usr/bin/env bash
# Initialise Terraform with the state of the deployment in config.env. Stops when the state is still
# stored under the key that earlier versions used, so that no deployment is left without its state.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/state-lib.sh
source "${LIB_DIR}/state-lib.sh"

main() {
  local options=()
  require_tools terraform
  require_deployment
  require_backend_config
  check_legacy_state

  if [[ -f "${BACKEND_RECORD}" ]] && ! backend_record_matches; then
    info "Switching from the state $(jq -r '.backend.config | "s3://\(.bucket)/\(.key)"' "${BACKEND_RECORD}"), which is not changed"
    options=(-reconfigure)
  fi
  terraform -chdir="${TF_DIR}" init -input=false -lockfile=readonly -backend-config=backend.hcl "${options[@]}"
  backend_record_matches || fail "Terraform was not initialised for ${DEPLOYMENT_ID}"
  info "Terraform uses the state s3://${TF_STATE_BUCKET}/$(state_key)"
}

main "$@"
