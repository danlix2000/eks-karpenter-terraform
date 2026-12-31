#!/usr/bin/env bash
# Read-only checks that the workstation and the AWS account are ready for the deployment in
# config.env. The quota checks count the VPCs and Elastic IP addresses of the whole region and
# print only the totals.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly MIN_TERRAFORM="1.10.0"
readonly MIN_KUBECTL="1.36.0"
# The limit of the general NodePool
readonly MIN_SPOT_VCPU=64
# Two system nodes and up to seven Karpenter nodes in scenario 04, with two vCPUs each
readonly MIN_ON_DEMAND_VCPU=18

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
  for tool in terraform aws kubectl jq envsubst curl make sha256sum; do
    if type -P "${tool}" >/dev/null; then
      pass "${tool} installed"
    else
      fail_check "${tool} is not installed"
    fi
  done

  if type -P terraform >/dev/null; then
    version="$(terraform version -json | jq -r '.terraform_version')"
    if version_at_least "${version}" "${MIN_TERRAFORM}"; then
      pass "Terraform ${version}"
    else
      fail_check "Terraform ${version} is older than ${MIN_TERRAFORM}"
    fi
  fi

  if type -P aws >/dev/null; then
    version="$(aws --version 2>&1 | sed -E 's|^aws-cli/([0-9.]+).*|\1|')"
    if [[ "${version}" == 2.* ]]; then
      pass "AWS CLI ${version}"
    else
      fail_check "AWS CLI ${version} is not version 2"
    fi
  fi

  if type -P kubectl >/dev/null; then
    version="$(command kubectl version --client -o json | jq -r '.clientVersion.gitVersion' | sed 's/^v//')"
    if version_at_least "${version}" "${MIN_KUBECTL}"; then
      pass "kubectl ${version}"
    else
      fail_check "kubectl ${version} is older than ${MIN_KUBECTL}"
    fi
  fi

  for tool in tflint trivy checkov kubeconform shellcheck helm yq eks-node-viewer; do
    if type -P "${tool}" >/dev/null; then
      pass "${tool} installed (optional)"
    else
      warn_check "${tool} is not installed (optional)"
    fi
  done
}

check_aws() {
  local status=0 support quota used cidr errors

  log "Deployment"
  errors="$( (require_deployment) 2>&1)" || {
    fail_check "${errors#Error: }"
    return
  }
  require_deployment
  pass "Account, profile and region match config.env: ${DEPLOYMENT_ID}"
  pass "Identity ${IDENTITY_ARN}"

  if "${LIB_DIR}/bootstrap-state.sh" --check >/dev/null 2>&1; then
    pass "State backend ready (bootstrap-state.sh --check)"
  else
    fail_check "State backend not ready. Run ./scripts/bootstrap-state.sh --check for the reason, or make bootstrap to create it"
  fi

  if aws iam get-role --role-name AWSServiceRoleForEC2Spot >/dev/null 2>&1; then
    pass "EC2 Spot service-linked role exists"
  else
    fail_check "EC2 Spot service-linked role is missing. Run: aws iam create-service-linked-role --aws-service-name spot.amazonaws.com"
  fi

  support="$(aws eks describe-cluster-versions --cluster-versions "${KUBERNETES_VERSION}" \
    --query 'clusterVersions[0].versionStatus' --output text 2>/dev/null || true)"
  if [[ "${support}" == "STANDARD_SUPPORT" ]]; then
    pass "EKS ${KUBERNETES_VERSION} is in standard support"
  else
    fail_check "EKS ${KUBERNETES_VERSION} is not in standard support (status: ${support:-unknown})"
  fi

  errors="$( (find_cluster) 2>&1)" || status=$?
  if ((status == NOT_FOUND)); then
    pass "No existing cluster named ${CLUSTER_NAME}"
  elif ((status == 0)); then
    warn_check "Cluster ${CLUSTER_NAME} of this project already exists"
  else
    fail_check "${errors#Error: }"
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
    pass "On-Demand vCPU quota ${quota%.*}"
  else
    warn_check "On-Demand vCPU quota ${quota%.*} is below ${MIN_ON_DEMAND_VCPU}"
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
  if type -P aws >/dev/null && type -P jq >/dev/null; then
    check_aws
  fi

  log ""
  log "Preflight finished: ${failures} failed, ${warnings} warnings"
  ((failures == 0)) || exit 1
}

main "$@"
