#!/usr/bin/env bash
# Create or verify the S3 bucket that stores the Terraform state and write
# terraform/backend.hcl for terraform init. The bucket is kept outside
# Terraform so that terraform destroy can never delete its own state.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BACKEND_CONFIG="${REPO_ROOT}/terraform/backend.hcl"
readonly SCRIPT_DIR REPO_ROOT BACKEND_CONFIG

export AWS_PROFILE="${AWS_PROFILE:-karpenter}"
export AWS_REGION="${AWS_REGION:-us-east-1}"
readonly NONCURRENT_VERSION_DAYS="${NONCURRENT_VERSION_DAYS:-90}"
readonly POLICY_SID="DenyInsecureTransport"
readonly LIFECYCLE_RULE_ID="expire-noncurrent-state-versions"

account_id=""
bucket=""
problems=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [--check] [--help]

Create the S3 bucket for the Terraform state if it does not exist, enforce its
security settings and write terraform/backend.hcl. Safe to run more than once.

Options:
  --check   Verify the bucket, its settings and terraform/backend.hcl without
            changing anything
  --help    Show this help

Environment:
  AWS_PROFILE               AWS CLI profile (default: karpenter)
  AWS_REGION                Region of the bucket (default: us-east-1)
  TF_STATE_BUCKET           Bucket name (default: eks-karpenter-tfstate-<account-id>)
  NONCURRENT_VERSION_DAYS   Days to keep old state versions (default: 90)
EOF
}

log() {
  printf '%s\n' "$*"
}

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

s3api() {
  local operation="$1"
  shift
  aws s3api "${operation}" --bucket "${bucket}" --expected-bucket-owner "${account_id}" "$@"
}

check_prerequisites() {
  local tool var
  for tool in aws jq; do
    command -v "${tool}" >/dev/null 2>&1 || fail "${tool} is not installed"
  done
  for var in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN; do
    [[ -z "${!var:-}" ]] || fail "${var} is set and would override the ${AWS_PROFILE} profile. Unset it and run again."
  done
}

resolve_identity() {
  local identity
  identity="$(aws sts get-caller-identity --output json 2>/dev/null)" \
    || fail "No valid credentials for profile ${AWS_PROFILE}. Run: aws login --profile ${AWS_PROFILE}"
  account_id="$(jq -r '.Account' <<<"${identity}")"
  bucket="${TF_STATE_BUCKET:-eks-karpenter-tfstate-${account_id}}"
  [[ "${bucket}" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || fail "Invalid bucket name: ${bucket}"

  log "Profile:  ${AWS_PROFILE}"
  log "Identity: $(jq -r '.Arn' <<<"${identity}")"
  log "Region:   ${AWS_REGION}"
  log "Bucket:   ${bucket}"
}

bucket_status() {
  local output
  if output="$(s3api head-bucket 2>&1)"; then
    echo "owned"
  elif grep -q '(404)' <<<"${output}"; then
    echo "missing"
  elif grep -q '(403)' <<<"${output}"; then
    echo "forbidden"
  else
    fail "Cannot check bucket ${bucket}: ${output}"
  fi
}

bucket_region() {
  local region
  region="$(s3api get-bucket-location --query LocationConstraint --output text)"
  if [[ "${region}" == "None" || "${region}" == "null" ]]; then
    region="us-east-1"
  fi
  echo "${region}"
}

create_bucket() {
  log "Creating bucket ${bucket}"
  if [[ "${AWS_REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "${bucket}" --object-ownership BucketOwnerEnforced >/dev/null
  else
    aws s3api create-bucket --bucket "${bucket}" --object-ownership BucketOwnerEnforced \
      --create-bucket-configuration "LocationConstraint=${AWS_REGION}" >/dev/null
  fi
  aws s3api wait bucket-exists --bucket "${bucket}" --expected-bucket-owner "${account_id}"
}

configure_bucket() {
  log "Enabling versioning"
  s3api put-bucket-versioning --versioning-configuration Status=Enabled

  log "Enabling default encryption (SSE-S3)"
  s3api put-bucket-encryption --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

  log "Blocking all public access"
  s3api put-public-access-block --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

  log "Denying requests that do not use TLS"
  s3api put-bucket-policy --policy "$(jq -n --arg bucket "${bucket}" --arg sid "${POLICY_SID}" '{
    Version: "2012-10-17",
    Statement: [{
      Sid: $sid,
      Effect: "Deny",
      Principal: "*",
      Action: "s3:*",
      Resource: ["arn:aws:s3:::\($bucket)", "arn:aws:s3:::\($bucket)/*"],
      Condition: {Bool: {"aws:SecureTransport": "false"}}
    }]
  }')"

  log "Expiring state versions older than ${NONCURRENT_VERSION_DAYS} days"
  s3api put-bucket-lifecycle-configuration --lifecycle-configuration "$(jq -n \
    --arg id "${LIFECYCLE_RULE_ID}" --argjson days "${NONCURRENT_VERSION_DAYS}" '{
    Rules: [{
      ID: $id,
      Status: "Enabled",
      Filter: {Prefix: ""},
      NoncurrentVersionExpiration: {NoncurrentDays: $days},
      Expiration: {ExpiredObjectDeleteMarker: true},
      AbortIncompleteMultipartUpload: {DaysAfterInitiation: 7}
    }]
  }')" >/dev/null

  log "Tagging bucket"
  s3api put-bucket-tagging --tagging \
    '{"TagSet":[{"Key":"Project","Value":"eks-karpenter-terraform"},{"Key":"ManagedBy","Value":"scripts/bootstrap-state.sh"}]}'
}

write_backend_config() {
  cat >"${BACKEND_CONFIG}" <<EOF
# Generated by scripts/bootstrap-state.sh. Not committed because the bucket name contains the AWS account ID.
bucket = "${bucket}"
region = "${AWS_REGION}"
EOF
  log "Wrote ${BACKEND_CONFIG#"${REPO_ROOT}/"}"
}

has_versioning() {
  [[ "$(s3api get-bucket-versioning --query Status --output text)" == "Enabled" ]]
}

has_encryption() {
  s3api get-bucket-encryption --output json \
    | jq -e 'any(.ServerSideEncryptionConfiguration.Rules[]; .ApplyServerSideEncryptionByDefault.SSEAlgorithm | IN("AES256", "aws:kms", "aws:kms:dsse"))'
}

blocks_public_access() {
  s3api get-public-access-block --output json \
    | jq -e '.PublicAccessBlockConfiguration | [.BlockPublicAcls, .IgnorePublicAcls, .BlockPublicPolicy, .RestrictPublicBuckets] | all'
}

denies_insecure_transport() {
  s3api get-bucket-policy --query Policy --output text \
    | jq -e --arg sid "${POLICY_SID}" 'any(.Statement[]; .Sid == $sid and .Effect == "Deny")'
}

has_lifecycle_rule() {
  s3api get-bucket-lifecycle-configuration --output json \
    | jq -e --arg id "${LIFECYCLE_RULE_ID}" 'any(.Rules[]; .ID == $id and .Status == "Enabled")'
}

backend_config_matches() {
  grep -qx "bucket = \"${bucket}\"" "${BACKEND_CONFIG}" \
    && grep -qx "region = \"${AWS_REGION}\"" "${BACKEND_CONFIG}"
}

check() {
  local description="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    log "  ok    ${description}"
  else
    log "  FAIL  ${description}"
    problems=$((problems + 1))
  fi
}

verify() {
  log "Verifying"
  check "versioning enabled" has_versioning
  check "default encryption enabled" has_encryption
  check "public access blocked" blocks_public_access
  check "TLS-only bucket policy" denies_insecure_transport
  check "lifecycle rule for old state versions" has_lifecycle_rule
  check "terraform/backend.hcl points at the bucket" backend_config_matches
  ((problems == 0)) || fail "${problems} check(s) failed. Run $(basename "$0") without --check to fix them."
}

main() {
  local mode="apply" status region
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
  (($# <= 1)) || {
    usage >&2
    exit 2
  }

  check_prerequisites
  resolve_identity

  status="$(bucket_status)" || exit 1
  case "${status}" in
    forbidden)
      fail "Bucket ${bucket} exists but is not owned by account ${account_id}. Set TF_STATE_BUCKET to another name."
      ;;
    missing)
      [[ "${mode}" == "apply" ]] || fail "Bucket ${bucket} does not exist. Run $(basename "$0") to create it."
      create_bucket
      ;;
    owned)
      region="$(bucket_region)"
      [[ "${region}" == "${AWS_REGION}" ]] || fail "Bucket ${bucket} is in ${region}, not ${AWS_REGION}. Set AWS_REGION=${region}."
      log "Bucket ${bucket} already exists in this account"
      ;;
  esac

  if [[ "${mode}" == "apply" ]]; then
    configure_bucket
    write_backend_config
  fi

  verify

  if [[ "${mode}" == "apply" ]]; then
    log "State backend ready. Initialise Terraform with:"
    log "  terraform -chdir=terraform init -backend-config=backend.hcl"
  fi
}

main "$@"
