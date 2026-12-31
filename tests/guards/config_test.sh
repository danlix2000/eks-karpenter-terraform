#!/usr/bin/env bash
# config.env alone selects the deployment. Nothing in the environment or on the command line may
# replace it, and a script that finds a conflict stops before it calls AWS.

refused_before_aws() {
  expect_refused "$@"
  refute_call '^aws '
}

test_missing_file() {
  rm config.env
  refused_before_aws "config.env not found" ./scripts/verify-clean.sh
}

test_unedited_example() {
  cp config.env.example config.env
  refused_before_aws "set AWS_ACCOUNT_ID" ./scripts/verify-clean.sh
}

test_file_is_not_executed() {
  # shellcheck disable=SC2016
  printf '%s\n' 'TF_STATE_BUCKET=$(touch executed)' >>config.env
  refused_before_aws "config.env line 5" ./scripts/verify-clean.sh
  [[ ! -e executed ]] || problem "config.env was executed"
}

test_unknown_setting() {
  printf 'AWS_ENDPOINT_URL=example\n' >>config.env
  refused_before_aws "unknown setting AWS_ENDPOINT_URL" ./scripts/verify-clean.sh
}

test_duplicate_setting() {
  printf 'CLUSTER_NAME=%s\n' "${OTHER_CLUSTER}" >>config.env
  refused_before_aws "CLUSTER_NAME is set twice" ./scripts/verify-clean.sh
}

test_conflicting_environment() {
  local setting
  for setting in "AWS_ACCOUNT_ID=${OTHER_ACCOUNT}" AWS_PROFILE=other "AWS_REGION=${OTHER_REGION}" \
    "AWS_DEFAULT_REGION=${OTHER_REGION}" AWS_DEFAULT_PROFILE=other "CLUSTER_NAME=${OTHER_CLUSTER}" TF_STATE_BUCKET=other-bucket; do
    refused_before_aws "${setting%%=*} is ${setting#*=} in the environment" \
      env "${setting}" ./scripts/destroy.sh --confirm "${DEPLOYMENT}"
  done
}

test_conflicting_make_variable() {
  refused_before_aws "CLUSTER_NAME is ${OTHER_CLUSTER} in the environment" make destroy "CLUSTER_NAME=${OTHER_CLUSTER}"
  refused_before_aws "AWS_REGION is ${OTHER_REGION} in the environment" make plan "AWS_REGION=${OTHER_REGION}"
}

test_equal_environment_is_accepted() {
  run env "AWS_REGION=${REGION}" "CLUSTER_NAME=${CLUSTER}" AWS_PROFILE=example ./scripts/destroy.sh --preview
  expect_status 0
}

test_replaced_credentials_and_endpoints() {
  local name
  for name in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE \
    AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_ENDPOINT_URL AWS_ENDPOINT_URL_EKS; do
    refused_before_aws "${name} is set" env "${name}=private-value" ./scripts/destroy.sh --confirm "${DEPLOYMENT}"
    refute_output "private-value"
  done
}

test_replaced_terraform_settings() {
  local name
  for name in TF_CLI_ARGS TF_CLI_ARGS_apply TF_WORKSPACE TF_DATA_DIR; do
    refused_before_aws "${name} is set" env "${name}=other" ./scripts/plan.sh
  done
}
