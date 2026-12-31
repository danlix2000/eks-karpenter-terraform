#!/usr/bin/env bash
# Create or verify the S3 bucket for the Terraform state and write terraform/backend.hcl. The bucket
# stays outside Terraform, so terraform destroy can never delete its own state. An existing bucket is
# used only when it carries the ownership tags of this project, and its settings are not overwritten.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/state-lib.sh
source "${LIB_DIR}/state-lib.sh"

readonly NONCURRENT_VERSION_DAYS="${NONCURRENT_VERSION_DAYS:-90}"

mode="apply"
problems=0

usage() {
  cat <<USAGE
Usage: $(basename "$0") [--check] [--help]

Create the S3 bucket for the Terraform state if it does not exist, add missing
security settings and write terraform/backend.hcl for the deployment in
config.env. Safe to run more than once.

Options:
  --check   Verify the bucket, its settings and terraform/backend.hcl without
            changing anything
  --help    Show this help

Environment:
  NONCURRENT_VERSION_DAYS   Days to keep old state versions (default: 90)
USAGE
}

s3api() {
  local operation="$1"
  shift
  aws s3api "${operation}" --bucket "${TF_STATE_BUCKET}" --expected-bucket-owner "${AWS_ACCOUNT_ID}" "$@"
}

create_bucket() {
  local location=()
  log "Creating bucket ${TF_STATE_BUCKET} in ${AWS_REGION}"
  [[ "${AWS_REGION}" == "us-east-1" ]] \
    || location=(--create-bucket-configuration "LocationConstraint=${AWS_REGION}")
  aws s3api create-bucket --bucket "${TF_STATE_BUCKET}" --object-ownership BucketOwnerEnforced \
    "${location[@]}" >/dev/null
  aws s3api wait bucket-exists --bucket "${TF_STATE_BUCKET}" --expected-bucket-owner "${AWS_ACCOUNT_ID}"
  s3api put-bucket-tagging --tagging "$(jq -cn --arg project "${PROJECT}" --arg manager "${BUCKET_MANAGER}" \
    '{TagSet: [{Key: "Project", Value: $project}, {Key: "ManagedBy", Value: $manager}]}')"
}

# ensure <description> <not-found error code> <read operation> <jq condition> <write arguments...>
# Accepts a setting that meets the condition and adds a missing one. Any other existing setting is
# reported and left as it is.
ensure() {
  local description="$1" code="$2" operation="$3" condition="$4" status=0
  shift 4
  bucket_lookup "${code}" "${operation}" || status=$?
  if ((status == NOT_FOUND)) || [[ -z "${AWS_RESPONSE}" ]]; then
    if [[ "${mode}" == "check" ]]; then
      log "  FAIL  ${description}: not configured"
      problems=$((problems + 1))
    else
      s3api "$@" >/dev/null
      log "  set   ${description}"
    fi
  elif jq -e --arg bucket "arn:${AWS_PARTITION}:s3:::${TF_STATE_BUCKET}" "${condition}" <<<"${AWS_RESPONSE}" >/dev/null; then
    log "  ok    ${description}"
  else
    log "  FAIL  ${description}: the bucket has a different setting, which is not overwritten"
    problems=$((problems + 1))
  fi
}

ensure_settings() {
  local policy lifecycle
  policy="$(jq -cn --arg bucket "arn:${AWS_PARTITION}:s3:::${TF_STATE_BUCKET}" '{
    Version: "2012-10-17",
    Statement: [{
      Sid: "DenyInsecureTransport",
      Effect: "Deny",
      Principal: "*",
      Action: "s3:*",
      Resource: [$bucket, $bucket + "/*"],
      Condition: {Bool: {"aws:SecureTransport": "false"}}
    }]
  }')"
  lifecycle="$(jq -cn --argjson days "${NONCURRENT_VERSION_DAYS}" '{
    Rules: [{
      ID: "expire-noncurrent-state-versions",
      Status: "Enabled",
      Filter: {Prefix: ""},
      NoncurrentVersionExpiration: {NoncurrentDays: $days},
      Expiration: {ExpiredObjectDeleteMarker: true},
      AbortIncompleteMultipartUpload: {DaysAfterInitiation: 7}
    }]
  }')"

  log "Bucket settings"
  # The conditions are jq programs
  # shellcheck disable=SC2016
  {
    ensure "versioning" "" get-bucket-versioning '.Status == "Enabled"' \
      put-bucket-versioning --versioning-configuration Status=Enabled
    ensure "default encryption" ServerSideEncryptionConfigurationNotFoundError get-bucket-encryption \
      '.ServerSideEncryptionConfiguration.Rules
        | any(.ApplyServerSideEncryptionByDefault.SSEAlgorithm | IN("AES256", "aws:kms", "aws:kms:dsse"))' \
      put-bucket-encryption --server-side-encryption-configuration \
      '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
    ensure "public access block" NoSuchPublicAccessBlockConfiguration get-public-access-block \
      '.PublicAccessBlockConfiguration
        | .BlockPublicAcls and .IgnorePublicAcls and .BlockPublicPolicy and .RestrictPublicBuckets' \
      put-public-access-block --public-access-block-configuration \
      BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
    ensure "TLS-only bucket policy" NoSuchBucketPolicy get-bucket-policy \
      '.Policy | fromjson | [.Statement] | flatten
        | any(.Effect == "Deny" and .Action == "s3:*" and .Principal == "*"
            and ([.Resource] | flatten | contains([$bucket, $bucket + "/*"]))
            and (.Condition.Bool["aws:SecureTransport"] | tostring) == "false")' \
      put-bucket-policy --policy "${policy}"
    ensure "expiry of old state versions" NoSuchLifecycleConfiguration get-bucket-lifecycle-configuration \
      '.Rules | any(.Status == "Enabled" and .NoncurrentVersionExpiration.NoncurrentDays > 0)' \
      put-bucket-lifecycle-configuration --lifecycle-configuration "${lifecycle}"
  }
}

main() {
  local status=0
  case "${1:-}" in
    "") ;;
    --check) mode="check" ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac

  require_deployment
  log "Deployment: ${DEPLOYMENT_ID}"
  log "Identity:   ${IDENTITY_ARN}"
  log "State:      s3://${TF_STATE_BUCKET}/$(state_key)"

  find_state_bucket || status=$?
  if ((status == NOT_FOUND)); then
    [[ "${mode}" == "apply" ]] || fail "Bucket ${TF_STATE_BUCKET} does not exist. Run make bootstrap to create it."
    create_bucket
    find_state_bucket || fail "Bucket ${TF_STATE_BUCKET} was created but cannot be read yet. Run make bootstrap again."
  fi

  ensure_settings
  ((problems == 0)) || fail "${problems} bucket setting(s) do not meet the requirements. See docs/operations.md."

  if [[ "${mode}" == "apply" ]]; then
    backend_config >"${BACKEND_CONFIG}"
    log "Wrote terraform/backend.hcl. Initialise Terraform with: make init"
  else
    backend_config_matches || fail "terraform/backend.hcl is missing or was written for another deployment. Run make bootstrap."
    log "terraform/backend.hcl matches the deployment"
  fi
}

main "$@"
