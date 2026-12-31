#!/usr/bin/env bash
# The state of a destroyed deployment can be deleted, but only its own objects, only after a backup and
# a confirmation, and never while something still uses it.

# state_is_deletable: the deployment is destroyed and the bucket also holds objects of others.
state_is_deletable() {
  cluster_is_gone
  empty_state_json | store_object "${STATE_KEY}"
  respond s3api list-object-versions "$(jq -n --arg key "${STATE_KEY}" --arg previous "${LEGACY_KEY}" \
    --arg other "eks-karpenter-terraform/${REGION}/${OTHER_CLUSTER}/terraform.tfstate" '{
    Versions: [{Key: $key, VersionId: "own-1", Size: 10}, {Key: $key, VersionId: "own-2", Size: 10},
      {Key: ($key + ".copy"), VersionId: "foreign-1", Size: 10}, {Key: $other, VersionId: "foreign-2", Size: 10},
      {Key: $previous, VersionId: "foreign-3", Size: 10}],
    DeleteMarkers: [{Key: ($key + ".tflock"), VersionId: "own-3"}, {Key: $other, VersionId: "foreign-4"}]}')"
  respond s3api delete-objects ''
  respond s3api delete-bucket ''
}

test_deletes_only_its_own_versions() {
  local payload
  state_is_deletable
  run ./scripts/delete-state.sh --delete-bucket --confirm "${DEPLOYMENT}"
  expect_status 0
  payload="$(grep 's3api delete-objects' "${STUB_DATA}/calls.log" | sed 's/.*--delete //')"
  [[ "$(jq -c '[.Objects[].VersionId]' <<<"${payload}")" == '["own-1","own-2","own-3"]' ]] || problem "wrong versions: ${payload}"
  expect_output "Kept bucket ${BUCKET}, because it holds other objects"
  expect_output "  ${LEGACY_KEY}"
  refute_call 's3api delete-bucket'
  expect_isolated
}

test_backs_up_before_deleting() {
  state_is_deletable
  run ./scripts/delete-state.sh --confirm "${DEPLOYMENT}"
  expect_status 0
  expect_order 's3api get-object .*--version-id own-1' 's3api get-object .*--version-id own-2' 's3api delete-objects'
  [[ "$(find .state-backup -type f | wc -l)" == 2 ]] || problem "expected two saved versions"
  [[ "$(stat -c %a "$(dirname "$(find .state-backup -type f | head -n 1)")")" == 700 ]] || problem "the backup is readable by others"
}

test_failed_backup_deletes_nothing() {
  state_is_deletable
  # Reads fail once the versions are listed
  # shellcheck disable=SC2016
  after aws "s3api list-object-versions" 'printf "aws: [ERROR]: An error occurred (AccessDenied)\n" >"${STUB_DATA}/aws/s3api.get-object.err"'
  expect_refused "Access denied" ./scripts/delete-state.sh --confirm "${DEPLOYMENT}"
}

test_needs_a_matching_confirmation() {
  state_is_deletable
  expect_refused "The confirmation did not match" ./scripts/delete-state.sh --delete-bucket
  expect_output "${STATE_KEY} (2 versions and delete markers)"
  expect_refused "does not match the deployment ${DEPLOYMENT}" \
    ./scripts/delete-state.sh --confirm "${ACCOUNT}/${OTHER_REGION}/${CLUSTER}"
}

test_refuses_while_the_cluster_exists() {
  state_is_deletable
  respond eks describe-cluster "$(cluster_json)"
  expect_refused "still exists. Run make destroy first" ./scripts/delete-state.sh --confirm "${DEPLOYMENT}"
}

test_refuses_when_the_cluster_cannot_be_checked() {
  state_is_deletable
  respond_error eks describe-cluster ExpiredTokenException
  expect_refused "Missing or expired credentials" ./scripts/delete-state.sh --confirm "${DEPLOYMENT}"
}

test_refuses_while_resources_are_tracked() {
  state_is_deletable
  state_json | store_object "${STATE_KEY}"
  expect_refused "still tracks 3 resources" ./scripts/delete-state.sh --confirm "${DEPLOYMENT}"
}

test_refuses_a_locked_state() {
  state_is_deletable
  printf '{}\n' | store_object "${STATE_KEY}.tflock"
  expect_refused "The state is locked" ./scripts/delete-state.sh --confirm "${DEPLOYMENT}"
}

test_deletes_an_empty_bucket_only_on_request() {
  state_is_deletable
  respond s3api list-object-versions ''
  run ./scripts/delete-state.sh --confirm "${DEPLOYMENT}"
  expect_status 0
  refute_call 's3api delete-bucket'
  run ./scripts/delete-state.sh --delete-bucket --confirm "${DEPLOYMENT}"
  expect_status 0
  expect_call "s3api delete-bucket --bucket ${BUCKET} --expected-bucket-owner ${ACCOUNT}"
}
