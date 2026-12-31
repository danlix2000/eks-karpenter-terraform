#!/usr/bin/env bash
# The Terraform state bucket, key and content must belong to this deployment. Existing buckets and
# state objects of other projects are never used, changed or deleted.

# Commands that use the state bucket
readonly BACKEND_COMMANDS=(
  "scripts/bootstrap-state.sh"
  "scripts/init.sh"
  "scripts/plan.sh"
  "scripts/apply.sh --confirm ${DEPLOYMENT}"
  "scripts/destroy.sh --confirm ${DEPLOYMENT}"
  "scripts/delete-state.sh --delete-bucket --confirm ${DEPLOYMENT}"
)

every_command_is_refused() {
  local command arguments
  printf 'saved plan\n' >terraform/tfplan
  for command in "${BACKEND_COMMANDS[@]}"; do
    read -ra arguments <<<"${command}"
    expect_refused "$1" bash "${arguments[@]}"
  done
  refute_call '^terraform '
}

# settings_are_missing: the bucket belongs to the project but has none of the required settings.
settings_are_missing() {
  respond s3api get-bucket-versioning ''
  respond_error s3api get-bucket-encryption ServerSideEncryptionConfigurationNotFoundError
  respond_error s3api get-public-access-block NoSuchPublicAccessBlockConfiguration
  respond_error s3api get-bucket-policy NoSuchBucketPolicy
  respond_error s3api get-bucket-lifecycle-configuration NoSuchLifecycleConfiguration
  settings_can_be_written
}

settings_can_be_written() {
  local operation
  for operation in create-bucket wait put-bucket-tagging put-bucket-versioning put-bucket-encryption \
    put-public-access-block put-bucket-policy put-bucket-lifecycle-configuration; do
    respond s3api "${operation}" ''
  done
}

settings_are_complete() {
  respond s3api get-bucket-versioning '{"Status": "Enabled"}'
  respond s3api get-bucket-encryption \
    '{"ServerSideEncryptionConfiguration": {"Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "aws:kms"}}]}}'
  respond s3api get-public-access-block '{"PublicAccessBlockConfiguration": {"BlockPublicAcls": true,
    "IgnorePublicAcls": true, "BlockPublicPolicy": true, "RestrictPublicBuckets": true}}'
  respond s3api get-bucket-policy "$(jq -n --arg bucket "arn:aws:s3:::${BUCKET}" '{Policy: ({Statement: [{Effect: "Deny",
    Action: "s3:*", Principal: "*", Resource: [$bucket, $bucket + "/*"],
    Condition: {Bool: {"aws:SecureTransport": "false"}}}]} | tojson)}')"
  respond s3api get-bucket-lifecycle-configuration \
    '{"Rules": [{"Status": "Enabled", "NoncurrentVersionExpiration": {"NoncurrentDays": 30}}]}'
}

test_bucket_without_ownership_tags() {
  respond_error s3api get-bucket-tagging NoSuchTagSet
  every_command_is_refused "exists without the ownership tags"
}

test_bucket_of_another_project() {
  respond s3api get-bucket-tagging '{"TagSet": [{"Key": "Project", "Value": "another-project"}]}'
  every_command_is_refused "is tagged for another project"
}

test_bucket_of_another_account() {
  respond_error s3api head-bucket 403
  every_command_is_refused "Access denied"
}

test_bucket_lookup_failure_creates_nothing() {
  respond_network_error s3api head-bucket
  expect_refused "Network or AWS API failure" ./scripts/bootstrap-state.sh
}

test_bootstrap_creates_a_private_bucket() {
  local setting
  rm terraform/backend.hcl
  respond_error s3api head-bucket 404
  settings_are_missing
  # shellcheck disable=SC2016
  after aws "s3api create-bucket" 'rm "${STUB_DATA}/aws/s3api.head-bucket.err"'
  run ./scripts/bootstrap-state.sh
  expect_status 0
  expect_order 's3api create-bucket .*BucketOwnerEnforced' "s3api wait bucket-exists --bucket ${BUCKET}" \
    's3api put-bucket-tagging .*eks-karpenter-terraform.*scripts/bootstrap-state.sh' 's3api put-bucket-versioning'
  for setting in versioning encryption policy lifecycle-configuration; do
    expect_call "s3api put-bucket-${setting} --bucket ${BUCKET} --expected-bucket-owner ${ACCOUNT}"
  done
  expect_call "s3api put-public-access-block --bucket ${BUCKET} --expected-bucket-owner ${ACCOUNT}"
  grep -qF "\"${STATE_KEY}\"" terraform/backend.hcl || problem "terraform/backend.hcl does not select the deployment"
}

test_bootstrap_keeps_other_settings() {
  settings_are_complete
  settings_can_be_written
  respond s3api get-bucket-versioning '{"Status": "Suspended"}'
  respond s3api get-bucket-policy '{"Policy": "{\"Statement\": [{\"Effect\": \"Allow\", \"Action\": \"s3:GetObject\"}]}"}'
  expect_refused "2 bucket setting(s) do not meet the requirements" ./scripts/bootstrap-state.sh
  expect_output "FAIL  versioning: the bucket has a different setting, which is not overwritten"
}

test_bootstrap_repeats_without_changes() {
  settings_are_complete
  run ./scripts/bootstrap-state.sh
  expect_status 0
  expect_no_changes
}

test_check_mode_changes_nothing() {
  settings_are_missing
  expect_refused "5 bucket setting(s) do not meet the requirements" ./scripts/bootstrap-state.sh --check
}

test_backend_of_another_deployment() {
  local command arguments
  printf 'saved plan\n' >terraform/tfplan
  backend_file "${BUCKET}" "eks-karpenter-terraform/${REGION}/${OTHER_CLUSTER}/terraform.tfstate"
  for command in scripts/init.sh scripts/plan.sh "scripts/apply.sh" "scripts/destroy.sh --confirm ${DEPLOYMENT}"; do
    read -ra arguments <<<"${command}"
    expect_refused "was written for another deployment" bash "${arguments[@]}"
  done
  refute_call '^terraform '
}

test_terraform_initialised_for_another_deployment() {
  local command arguments
  printf 'saved plan\n' >terraform/tfplan
  initialised_for "${BUCKET}" "eks-karpenter-terraform/${OTHER_REGION}/${CLUSTER}/terraform.tfstate"
  for command in scripts/plan.sh "scripts/apply.sh" "scripts/render-manifests.sh" "scripts/destroy.sh --confirm ${DEPLOYMENT}"; do
    read -ra arguments <<<"${command}"
    expect_refused "Terraform is not initialised for ${DEPLOYMENT}" bash "${arguments[@]}"
  done
  refute_call '^terraform '
}

test_another_workspace() {
  printf 'other' >terraform/.terraform/environment
  expect_refused "Terraform workspace other is selected" ./scripts/plan.sh
  refute_call '^terraform '
}

test_state_of_another_deployment() {
  local state
  for state in "$(state_json "${OTHER_CLUSTER}")" "$(state_json "${CLUSTER}" "${OTHER_REGION}")" \
    "$(state_json "${CLUSTER}" "${REGION}" "${OTHER_ACCOUNT}")"; do
    printf '%s\n' "${state}" >"${STUB_DATA}/state.json"
    expect_refused "not verified as part of ${DEPLOYMENT}" ./scripts/plan.sh
    expect_refused "not verified as part of ${DEPLOYMENT}" ./scripts/destroy.sh --confirm "${DEPLOYMENT}"
  done
  refute_call '^terraform .* plan'
}

test_state_without_ownership_tags() {
  state_json | jq 'del(.resources[].instances[].attributes.tags_all)' >"${STUB_DATA}/state.json"
  expect_refused "not verified as part of ${DEPLOYMENT}" ./scripts/plan.sh
  expect_refused "not verified as part of ${DEPLOYMENT}" ./scripts/destroy.sh --confirm "${DEPLOYMENT}"
}

test_unreadable_state() {
  printf 'not JSON\n' >"${STUB_DATA}/state.json"
  expect_refused "Cannot interpret the Terraform state" ./scripts/destroy.sh --confirm "${DEPLOYMENT}"
}

test_state_that_does_not_track_the_cluster() {
  empty_state_json >"${STUB_DATA}/state.json"
  expect_refused "does not track it" ./scripts/plan.sh
  expect_refused "does not track it" ./scripts/destroy.sh --confirm "${DEPLOYMENT}"
}

test_init_uses_the_committed_provider_versions() {
  rm terraform/.terraform/terraform.tfstate
  run ./scripts/init.sh
  expect_status 0
  expect_call '^terraform .* init .*-lockfile=readonly'
  refute_call '^terraform .* -reconfigure'
}

test_init_stops_when_the_previous_key_tracks_the_deployment() {
  state_json | store_object "${LEGACY_KEY}"
  expect_refused "Complete the state migration first" ./scripts/init.sh
  rm "${STUB_DATA}/objects/${STATE_KEY}"
  expect_refused "Complete the state migration first" ./scripts/init.sh
  refute_call '^terraform .* init'
}

test_init_stops_when_the_previous_key_has_no_clear_owner() {
  local change
  for change in 'del(.tags_all)' 'del(.tags_all.Cluster)' '.tags_all.Project = "another-project"'; do
    state_json "${OTHER_CLUSTER}" \
      | jq "(.resources[].instances[].attributes | select(.tags_all)) |= (${change})" | store_object "${LEGACY_KEY}"
    expect_refused "Complete the state migration first" ./scripts/init.sh
  done
  refute_call '^terraform .* init'
}

test_init_stops_when_the_previous_key_cannot_be_read() {
  respond_error s3api get-object AccessDenied
  expect_refused "Access denied" ./scripts/init.sh
  refute_call '^terraform .* init'
}

test_init_accepts_an_empty_state_at_the_previous_key() {
  empty_state_json | store_object "${LEGACY_KEY}"
  run ./scripts/init.sh
  expect_status 0
  expect_call '^terraform .* init'
}

test_init_ignores_the_previous_key_of_another_cluster() {
  state_json "${OTHER_CLUSTER}" | store_object "${LEGACY_KEY}"
  run ./scripts/init.sh
  expect_status 0
  expect_output "tracks another deployment"
}
