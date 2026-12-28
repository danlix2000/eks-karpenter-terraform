#!/usr/bin/env bash
# Read-only checks that the workstation and the AWS account are ready for deployment.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly MIN_TERRAFORM="1.10.0"
readonly MIN_KUBECTL="1.36.0"
readonly MIN_SPOT_VCPU=64
readonly MIN_ON_DEMAND_VCPU=16

failures=0
warnings=0

pass() {
  log "  ok    $*"
}

warn_check() {
  log "  WARN  $*"
  warnings=$((warnings + 1))
}

fail_check() {
  log "  FAIL  $*"
  failures=$((failures + 1))
}

version_at_least() {
  [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" == "$2" ]]
}

quota_value() {
  aws service-quotas get-service-quota --service-code "$1" --quota-code "$2" \
    --query 'Quota.Value' --output text 2>/dev/null \
    || aws service-quotas get-aws-default-service-quota --service-code "$1" --quota-code "$2" \
      --query 'Quota.Value' --output text
}

check_tools() {
  local tool version
  log "Tools"
  for tool in terraform aws kubectl jq envsubst curl make; do
    if command -v "${tool}" >/dev/null 2>&1; then
      pass "${tool} installed"
    else
      fail_check "${tool} is not installed"
    fi
  done

  if command -v terraform >/dev/null 2>&1; then
    version="$(terraform version -json | jq -r '.terraform_version')"
    if version_at_least "${version}" "${MIN_TERRAFORM}"; then
      pass "Terraform ${version}"
    else
      fail_check "Terraform ${version} is older than ${MIN_TERRAFORM}"
    fi
  fi

  if command -v aws >/dev/null 2>&1; then
    version="$(aws --version 2>&1 | sed -E 's|^aws-cli/([0-9.]+).*|\1|')"
    if [[ "${version}" == 2.* ]]; then
      pass "AWS CLI ${version}"
    else
      fail_check "AWS CLI ${version} is not version 2"
    fi
  fi

  if command -v kubectl >/dev/null 2>&1; then
    version="$(kubectl version --client -o json | jq -r '.clientVersion.gitVersion' | sed 's/^v//')"
    if version_at_least "${version}" "${MIN_KUBECTL}"; then
      pass "kubectl ${version}"
    else
      fail_check "kubectl ${version} is older than ${MIN_KUBECTL}"
    fi
  fi

  for tool in tflint trivy checkov kubeconform shellcheck helm yq eks-node-viewer; do
    if command -v "${tool}" >/dev/null 2>&1; then
      pass "${tool} installed (optional)"
    else
      warn_check "${tool} is not installed (optional)"
    fi
  done
}

check_aws() {
  local identity status quota used cidr

  log "AWS account"
  if (check_credential_env) 2>/dev/null; then
    pass "No AWS credential environment variables override the ${AWS_PROFILE} profile"
  else
    fail_check "AWS credential environment variables are set and would override the ${AWS_PROFILE} profile"
  fi

  if ! identity="$(aws sts get-caller-identity --query Arn --output text 2>/dev/null)"; then
    fail_check "No valid credentials for profile ${AWS_PROFILE}. Run: aws login --profile ${AWS_PROFILE}"
    return
  fi
  pass "Identity ${identity}"
  pass "Region ${AWS_REGION}"

  if "${LIB_DIR}/bootstrap-state.sh" --check >/dev/null 2>&1; then
    pass "State backend ready (bootstrap-state.sh --check)"
  else
    fail_check "State backend not ready. Run make bootstrap"
  fi

  if aws iam get-role --role-name AWSServiceRoleForEC2Spot >/dev/null 2>&1; then
    pass "EC2 Spot service-linked role exists"
  else
    fail_check "EC2 Spot service-linked role is missing. Run: aws iam create-service-linked-role --aws-service-name spot.amazonaws.com"
  fi

  status="$(aws eks describe-cluster-versions --cluster-versions "${KUBERNETES_VERSION}" \
    --query 'clusterVersions[0].versionStatus' --output text 2>/dev/null || true)"
  if [[ "${status}" == "STANDARD_SUPPORT" ]]; then
    pass "EKS ${KUBERNETES_VERSION} is in standard support"
  else
    fail_check "EKS ${KUBERNETES_VERSION} is not in standard support (status: ${status:-unknown})"
  fi

  if cluster_exists; then
    warn_check "Cluster ${CLUSTER_NAME} already exists"
  else
    pass "No existing cluster named ${CLUSTER_NAME}"
  fi

  log "Quotas in ${AWS_REGION}"
  quota="$(quota_value ec2 L-34B43A08)"
  if (($(printf '%.0f' "${quota}") >= MIN_SPOT_VCPU)); then
    pass "Spot vCPU quota ${quota%.*}"
  else
    warn_check "Spot vCPU quota ${quota%.*} is below ${MIN_SPOT_VCPU}"
  fi

  quota="$(quota_value ec2 L-1216C47A)"
  if (($(printf '%.0f' "${quota}") >= MIN_ON_DEMAND_VCPU)); then
    pass "On-demand vCPU quota ${quota%.*}"
  else
    warn_check "On-demand vCPU quota ${quota%.*} is below ${MIN_ON_DEMAND_VCPU}"
  fi

  quota="$(quota_value vpc L-F678F1CE)"
  used="$(aws ec2 describe-vpcs --query 'length(Vpcs)' --output text)"
  if ((used < $(printf '%.0f' "${quota}"))); then
    pass "VPCs ${used} of ${quota%.*}"
  else
    fail_check "VPC quota reached (${used} of ${quota%.*})"
  fi

  quota="$(quota_value ec2 L-0263D0A3)"
  used="$(aws ec2 describe-addresses --query 'length(Addresses)' --output text)"
  if ((used < $(printf '%.0f' "${quota}"))); then
    pass "Elastic IPs ${used} of ${quota%.*}"
  else
    fail_check "Elastic IP quota reached (${used} of ${quota%.*})"
  fi

  log "Network"
  if cidr="$( (operator_cidr) 2>/dev/null)"; then
    pass "The EKS API endpoint will allow ${cidr}"
  else
    fail_check "Cannot detect the public IP address of this workstation"
  fi
}

main() {
  check_tools
  if command -v aws >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    check_aws
  fi

  log ""
  log "Preflight finished: ${failures} failed, ${warnings} warnings"
  ((failures == 0)) || exit 1
}

main "$@"
