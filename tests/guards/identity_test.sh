#!/usr/bin/env bash
# Every command that reaches AWS verifies the account first and stops when it is another account or
# cannot be verified.

readonly COMMANDS=(
  "scripts/bootstrap-state.sh"
  "scripts/bootstrap-state.sh --check"
  "scripts/init.sh"
  "scripts/plan.sh"
  "scripts/apply.sh --confirm ${DEPLOYMENT}"
  "scripts/kubeconfig.sh"
  "scripts/apply-karpenter.sh"
  "scripts/render-manifests.sh"
  "scripts/run-scenario.sh 01-provisioning"
  "scripts/destroy.sh --preview"
  "scripts/destroy.sh --confirm ${DEPLOYMENT}"
  "scripts/verify-clean.sh"
  "scripts/delete-state.sh --confirm ${DEPLOYMENT}"
  "tests/scenarios/01-provisioning/run.sh"
)

# every_command_is_refused <message>: each command stops after the identity check, its only call.
every_command_is_refused() {
  local command arguments calls
  printf 'saved plan\n' >terraform/tfplan
  for command in "${COMMANDS[@]}"; do
    : >"${STUB_DATA}/calls.log"
    read -ra arguments <<<"${command}"
    expect_refused "$1" bash "${arguments[@]}"
    calls="$(<"${STUB_DATA}/calls.log")"
    [[ "${calls}" == "aws sts get-caller-identity" ]] || problem "${command} made other calls: ${calls}"
  done
}

test_another_account() {
  respond sts get-caller-identity "{\"Account\": \"${OTHER_ACCOUNT}\", \"Arn\": \"arn:aws:iam::${OTHER_ACCOUNT}:user/example\"}"
  every_command_is_refused "signs in to account ${OTHER_ACCOUNT}, but config.env expects ${ACCOUNT}"
}

test_expired_session() {
  respond_error sts get-caller-identity ExpiredToken
  every_command_is_refused "Missing or expired credentials"
}

test_network_failure() {
  respond_network_error sts get-caller-identity
  every_command_is_refused "Network or AWS API failure"
}

test_unreadable_identity() {
  local answer
  for answer in '' '{}' 'not JSON' '{"Account": "1111", "Arn": "arn:aws:iam::1111:user/example"}'; do
    respond sts get-caller-identity "${answer}"
    expect_refused "The account cannot be verified" ./scripts/destroy.sh --confirm "${DEPLOYMENT}"
  done
}

# A new script that calls AWS must appear in the list above. The libraries, the read-only preflight
# check, which reports an unverified account as a failed check, and the offline scripts are exceptions.
test_every_script_is_covered() {
  local script name
  for script in scripts/*.sh; do
    name="$(basename "${script}")"
    case "${name}" in
      lib.sh | state-lib.sh | preflight.sh | generate-schemas.sh | validate-manifests.sh | check-links.sh | install-tools.sh) ;;
      *) [[ " ${COMMANDS[*]} " == *"scripts/${name}"* ]] || problem "${script} is not covered by this test" ;;
    esac
  done
}

test_preflight_reports_another_account() {
  respond sts get-caller-identity "{\"Account\": \"${OTHER_ACCOUNT}\", \"Arn\": \"arn:aws:iam::${OTHER_ACCOUNT}:user/example\"}"
  expect_refused "signs in to account ${OTHER_ACCOUNT}" ./scripts/preflight.sh
  refute_call '^aws (iam|ec2|eks|s3api|service-quotas)'
}
