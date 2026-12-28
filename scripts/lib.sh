#!/usr/bin/env bash
# Shared settings and helpers. The scripts that source this file use the variables below.
# shellcheck disable=SC2034

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
TF_DIR="${REPO_ROOT}/terraform"
RENDERED_DIR="${REPO_ROOT}/.rendered"
SCHEMA_DIR="${REPO_ROOT}/.schemas"

export AWS_PROFILE="${AWS_PROFILE:-karpenter}"
export AWS_REGION="${AWS_REGION:-us-east-1}"
export CLUSTER_NAME="${CLUSTER_NAME:-eks-karpenter-demo}"
export KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.37}"
export KARPENTER_VERSION="${KARPENTER_VERSION:-1.16.0}"

# AL2023 EKS AMI releases. The drift scenario moves nodes from the first to the second.
export AMI_ALIAS="${AMI_ALIAS:-al2023@v20261216}"
export AMI_ALIAS_DRIFT_TARGET="${AMI_ALIAS_DRIFT_TARGET:-al2023@v20261220}"

export TF_VAR_region="${AWS_REGION}"
export TF_VAR_cluster_name="${CLUSTER_NAME}"

log() {
  printf '%s\n' "$*"
}

info() {
  printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"
}

warn() {
  printf 'Warning: %s\n' "$*" >&2
}

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

now_utc() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

require_tools() {
  local tool
  for tool in "$@"; do
    command -v "${tool}" >/dev/null 2>&1 || fail "${tool} is not installed"
  done
}

check_credential_env() {
  local var
  for var in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN; do
    [[ -z "${!var:-}" ]] || fail "${var} is set and would override the ${AWS_PROFILE} profile. Unset it and run again."
  done
}

check_aws_identity() {
  aws sts get-caller-identity --query Arn --output text 2>/dev/null \
    || fail "No valid credentials for profile ${AWS_PROFILE}. Run: aws login --profile ${AWS_PROFILE}"
}

operator_cidr() {
  local ip
  ip="$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]')" \
    || fail "Cannot detect the public IP address of this workstation"
  [[ "${ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || fail "Unexpected public IP address: ${ip}"
  printf '%s/32\n' "${ip}"
}

cluster_exists() {
  aws eks describe-cluster --name "${CLUSTER_NAME}" --query cluster.status --output text >/dev/null 2>&1
}

check_api_access() {
  local cidr allowed
  cidr="$(operator_cidr)"
  allowed="$(aws eks describe-cluster --name "${CLUSTER_NAME}" \
    --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output json)"
  jq -e --arg cidr "${cidr}" 'any(.[]; . == $cidr)' <<<"${allowed}" >/dev/null \
    || fail "This workstation (${cidr}) is not allowed to reach the EKS API. Run make plan and make apply to update the allowed CIDR."
}

use_cluster_kubeconfig() {
  export KUBECONFIG="${REPO_ROOT}/.kube/${CLUSTER_NAME}.config"
  mkdir -p "$(dirname "${KUBECONFIG}")"
  aws eks update-kubeconfig --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --profile "${AWS_PROFILE}" \
    --alias "${CLUSTER_NAME}" --kubeconfig "${KUBECONFIG}" >/dev/null
}

load_terraform_outputs() {
  local outputs
  outputs="$(terraform -chdir="${TF_DIR}" output -json 2>/dev/null)" \
    || fail "Cannot read the Terraform outputs. Run make init first."
  [[ "$(jq 'length' <<<"${outputs}")" -gt 0 ]] || fail "The Terraform outputs are empty. Run make apply first."
  [[ "$(jq -r '.cluster_name.value' <<<"${outputs}")" == "${CLUSTER_NAME}" ]] \
    || fail "The Terraform state belongs to a cluster other than ${CLUSTER_NAME}"
  KARPENTER_NODE_ROLE="$(jq -r '.karpenter_node_role_name.value' <<<"${outputs}")"
  FIS_TEMPLATE_ID="$(jq -r '.fis_spot_interruption_template_id.value // empty' <<<"${outputs}")"
  export KARPENTER_NODE_ROLE FIS_TEMPLATE_ID
}
