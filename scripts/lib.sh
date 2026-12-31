#!/usr/bin/env bash
# Shared settings and guards. Scripts that reach AWS call require_deployment first, and use_cluster
# before the first kubectl call. Both stop the script unless the account, region and cluster are
# the ones in config.env. The scripts that source this file use the variables below.
# shellcheck disable=SC2034

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
TF_DIR="${REPO_ROOT}/terraform"
RENDERED_DIR="${REPO_ROOT}/.rendered"
SCHEMA_DIR="${REPO_ROOT}/.schemas"
CONFIG_FILE="${REPO_ROOT}/config.env"

PROJECT="eks-karpenter-terraform"
DEFAULT_CLUSTER_NAME="eks-karpenter-demo"
CONFIG_KEYS=(AWS_ACCOUNT_ID AWS_PROFILE AWS_REGION CLUSTER_NAME TF_STATE_BUCKET)

export KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.37}"
export KARPENTER_VERSION="${KARPENTER_VERSION:-1.16.0}"

# AL2023 EKS AMI releases. The drift scenario moves nodes from the first to the second.
export AMI_ALIAS="${AMI_ALIAS:-al2023@v20261216}"
export AMI_ALIAS_DRIFT_TARGET="${AMI_ALIAS_DRIFT_TARGET:-al2023@v20261220}"

# Status that lookup functions return when AWS confirms that a resource does not exist. Status 1
# always means that the lookup itself failed.
NOT_FOUND=44

DEPLOYMENT_ID=""
IDENTITY_ARN=""
AWS_PARTITION=""
AWS_RESPONSE=""
CLUSTER_JSON=""
VERIFIED_CONTEXT=""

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
    type -P "${tool}" >/dev/null || fail "${tool} is not installed"
  done
}

# load_config: read config.env without executing it. A different value in the environment or on the
# make command line stops the script, so that nothing can redirect a command to another deployment.
load_config() {
  local line key value name number=0
  [[ -f "${CONFIG_FILE}" ]] \
    || fail "config.env not found. Copy config.env.example to config.env and set AWS_ACCOUNT_ID."

  for key in "${CONFIG_KEYS[@]}"; do
    unset "CONFIG_${key}"
  done
  while IFS= read -r line || [[ -n "${line}" ]]; do
    number=$((number + 1))
    [[ ! "${line}" =~ ^[[:space:]]*(#.*)?$ ]] || continue
    [[ "${line}" =~ ^([A-Z_]+)=([A-Za-z0-9_./@+-]*)$ ]] \
      || fail "config.env line ${number}: use KEY=VALUE without quotes, spaces or shell syntax"
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    name="CONFIG_${key}"
    [[ " ${CONFIG_KEYS[*]} " == *" ${key} "* ]] || fail "config.env line ${number}: unknown setting ${key}"
    [[ -z "${!name+set}" ]] || fail "config.env line ${number}: ${key} is set twice"
    printf -v "${name}" '%s' "${value}"
  done <"${CONFIG_FILE}"

  [[ "${CONFIG_AWS_ACCOUNT_ID:-}" =~ ^[0-9]{12}$ ]] || fail "config.env: set AWS_ACCOUNT_ID to the 12-digit account ID"
  [[ -n "${CONFIG_AWS_PROFILE:-}" ]] || fail "config.env: set AWS_PROFILE"
  [[ "${CONFIG_AWS_REGION:-}" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || fail "config.env: set AWS_REGION to an AWS region"
  [[ "${CONFIG_CLUSTER_NAME:-}" =~ ^[a-z][a-z0-9-]{1,30}[a-z0-9]$ ]] \
    || fail "config.env: set CLUSTER_NAME to 3 to 32 lowercase letters, digits or hyphens"
  CONFIG_TF_STATE_BUCKET="${CONFIG_TF_STATE_BUCKET:-eks-karpenter-tfstate-${CONFIG_AWS_ACCOUNT_ID}}"
  [[ "${CONFIG_TF_STATE_BUCKET}" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || fail "config.env: invalid TF_STATE_BUCKET"

  for key in "${CONFIG_KEYS[@]}"; do
    name="CONFIG_${key}"
    reject_conflict "${key}" "${!name}"
    export "${key}=${!name}"
  done
  reject_conflict AWS_DEFAULT_REGION "${AWS_REGION}"
  reject_conflict AWS_DEFAULT_PROFILE "${AWS_PROFILE}"
  export AWS_DEFAULT_REGION="${AWS_REGION}" AWS_DEFAULT_OUTPUT=json AWS_PAGER=""
  # Endpoints set in ~/.aws/config, for example for a local AWS emulator, are not used
  export AWS_IGNORE_CONFIGURED_ENDPOINT_URLS=true

  DEPLOYMENT_ID="${AWS_ACCOUNT_ID}/${AWS_REGION}/${CLUSTER_NAME}"
  export KUBECONFIG="${REPO_ROOT}/.kube/${CLUSTER_NAME}.config"
}

reject_conflict() {
  local name="$1" expected="$2"
  [[ -z "${!name:-}" || "${!name}" == "${expected}" ]] \
    || fail "${name} is ${!name} in the environment, but config.env gives ${expected}. Unset ${name} or change config.env."
}

# reject_overrides: stop when the environment replaces the credentials of the profile, the AWS
# endpoints or the Terraform working data. Settings that point Helm or the Terraform Helm provider
# at a cluster are removed, because every cluster call gets its target from use_cluster or Terraform.
reject_overrides() {
  local name
  while IFS= read -r name; do
    case "${name}" in
      AWS_ACCESS_KEY_ID | AWS_SECRET_ACCESS_KEY | AWS_SESSION_TOKEN | AWS_SECURITY_TOKEN | \
        AWS_ROLE_ARN | AWS_WEB_IDENTITY_TOKEN_FILE | AWS_CONTAINER_CREDENTIALS_* | \
        AWS_ENDPOINT_URL | AWS_ENDPOINT_URL_* | \
        TF_CLI_ARGS | TF_CLI_ARGS_* | TF_WORKSPACE | TF_DATA_DIR)
        [[ -z "${!name}" ]] || fail "${name} is set and would override the deployment in config.env. Unset it and run again."
        ;;
      KUBE_* | HELM_* | KUBERNETES_MASTER)
        unset "${name}"
        ;;
    esac
  done < <(compgen -e)
}

# aws_error_kind <error output of the AWS CLI>: name the class of a failed call.
aws_error_kind() {
  case "$1" in
    *"(AccessDenied"* | *"(UnauthorizedOperation)"* | *"(AuthorizationError"* | *"(403)"*)
      echo "Access denied"
      ;;
    *"(ExpiredToken"* | *"(RequestExpired)"* | *"(InvalidClientTokenId)"* | *"(UnrecognizedClientException)"* | \
      *"(AuthFailure)"* | *"(InvalidAccessKeyId)"* | *"(NoCredentials)"* | *"Unable to locate credentials"* | \
      *"has expired"* | *"config profile"*"could not be found"*)
      echo "Missing or expired credentials"
      ;;
    *"Could not connect"* | *"Connection was closed"* | *"timeout on endpoint"* | *"SSL validation failed"* | \
      *"(Throttl"* | *"(RequestLimitExceeded)"* | *"(TooManyRequests"* | *"(SlowDown)"* | *"(ServiceUnavailable"* | \
      *"(InternalError"* | *"(InternalFailure)"* | *"(ServerException)"* | *"(50"[0-9]")"*)
      echo "Network or AWS API failure"
      ;;
    *)
      echo "Unexpected AWS response"
      ;;
  esac
}

# aws_lookup <not-found error code> <aws arguments>: read one resource into AWS_RESPONSE. Returns
# NOT_FOUND only when AWS answers with the given error code, or with one of several codes separated
# by a bar. Every other failure stops the script, because it does not show whether the resource
# exists.
aws_lookup() {
  local code="$1" errors message kind hint=""
  shift
  errors="$(mktemp)"
  if AWS_RESPONSE="$(aws "$@" 2>"${errors}")"; then
    rm -f "${errors}"
    return 0
  fi
  message="$(tr -s '\n' ' ' <"${errors}")"
  rm -f "${errors}"
  [[ -z "${code}" || ! "${message}" =~ \((${code})\) ]] || return "${NOT_FOUND}"
  kind="$(aws_error_kind "${message}")"
  [[ "${kind}" != *credentials ]] || hint=" Sign in again, for example with: aws login --profile ${AWS_PROFILE}"
  fail "${kind} for 'aws $*': ${message}${hint}"
}

verify_identity() {
  local account
  aws_lookup "" sts get-caller-identity
  account="$(jq -r '.Account // empty' <<<"${AWS_RESPONSE}" 2>/dev/null || true)"
  IDENTITY_ARN="$(jq -r '.Arn // empty' <<<"${AWS_RESPONSE}" 2>/dev/null || true)"
  [[ "${account}" =~ ^[0-9]{12}$ && "${IDENTITY_ARN}" == arn:* ]] \
    || fail "Unexpected AWS response for 'aws sts get-caller-identity'. The account cannot be verified."
  [[ "${account}" == "${AWS_ACCOUNT_ID}" ]] \
    || fail "Profile ${AWS_PROFILE} signs in to account ${account}, but config.env expects ${AWS_ACCOUNT_ID}."
  AWS_PARTITION="$(cut -d: -f2 <<<"${IDENTITY_ARN}")"
}

# require_deployment: the entry check of every script that reaches AWS.
require_deployment() {
  require_tools aws jq
  load_config
  reject_overrides
  verify_identity
}

# confirm_deployment <value of --confirm>: ask for the cluster name, or compare the value given for
# an unattended run with the full deployment ID.
confirm_deployment() {
  local given="${1:-}" answer=""
  if [[ -n "${given}" ]]; then
    [[ "${given}" == "${DEPLOYMENT_ID}" ]] \
      || fail "--confirm ${given} does not match the deployment ${DEPLOYMENT_ID}. Nothing was changed."
    return 0
  fi
  read -r -p "Type the cluster name (${CLUSTER_NAME}) to continue: " answer || true
  [[ "${answer}" == "${CLUSTER_NAME}" ]] || fail "The confirmation did not match. Nothing was changed."
}

operator_cidr() {
  local ip
  ip="$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]')" \
    || fail "Cannot detect the public IP address of this workstation"
  [[ "${ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || fail "Unexpected public IP address: ${ip}"
  printf '%s/32\n' "${ip}"
}

# find_cluster: read the cluster into CLUSTER_JSON. Returns NOT_FOUND when EKS confirms that it does
# not exist. A cluster with the same name that lacks the ownership tags stops the script.
find_cluster() {
  local arn
  aws_lookup ResourceNotFoundException eks describe-cluster --name "${CLUSTER_NAME}" || return
  CLUSTER_JSON="${AWS_RESPONSE}"
  arn="$(jq -r '.cluster.arn // empty' <<<"${CLUSTER_JSON}" 2>/dev/null || true)"
  [[ "${arn}" == "arn:${AWS_PARTITION}:eks:${AWS_REGION}:${AWS_ACCOUNT_ID}:cluster/${CLUSTER_NAME}" ]] \
    || fail "Unexpected AWS response for cluster ${CLUSTER_NAME}: its ARN is '${arn}', not one of ${DEPLOYMENT_ID}."
  jq -e --arg project "${PROJECT}" --arg cluster "${CLUSTER_NAME}" \
    '.cluster.tags | .Project == $project and .Cluster == $cluster and .ManagedBy == "terraform"' \
    <<<"${CLUSTER_JSON}" >/dev/null \
    || fail "Cluster ${CLUSTER_NAME} exists but lacks the ownership tags of ${PROJECT}. It may belong to another project."
}

# api_access_allowed <CIDR block>: true when the endpoint of the verified cluster accepts the block.
api_access_allowed() {
  jq -e --arg cidr "$1" '.cluster.resourcesVpcConfig.publicAccessCidrs | any(. == $cidr)' <<<"${CLUSTER_JSON}" >/dev/null
}

check_api_access() {
  local cidr
  cidr="$(operator_cidr)"
  api_access_allowed "${cidr}" \
    || fail "This workstation (${cidr}) is not allowed to reach the EKS API. Run make plan and make apply to update the allowed address."
}

# use_cluster: verify the cluster, write a kubeconfig that holds only this cluster and check that its
# context leads to the verified endpoint. The default kubeconfig is never read or changed.
use_cluster() {
  local directory server
  VERIFIED_CONTEXT=""
  require_tools kubectl curl
  find_cluster || fail "Cluster ${CLUSTER_NAME} does not exist in ${AWS_REGION}. Run make apply first."
  check_api_access

  mkdir -p "$(dirname "${KUBECONFIG}")"
  directory="$(mktemp -d)"
  aws eks update-kubeconfig --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --profile "${AWS_PROFILE}" \
    --alias "${CLUSTER_NAME}" --kubeconfig "${directory}/config" >/dev/null \
    || fail "Cannot write the kubeconfig for ${CLUSTER_NAME}"
  mv "${directory}/config" "${KUBECONFIG}"
  rmdir "${directory}"
  chmod 600 "${KUBECONFIG}"

  server="$(command kubectl config view --kubeconfig "${KUBECONFIG}" --context "${CLUSTER_NAME}" --minify \
    -o jsonpath='{.clusters[0].cluster.server}')" || fail "Cannot read ${KUBECONFIG}"
  [[ -n "${server}" && "${server}" == "$(jq -r '.cluster.endpoint' <<<"${CLUSTER_JSON}")" ]] \
    || fail "The context ${CLUSTER_NAME} does not lead to the endpoint of the verified cluster"
  VERIFIED_CONTEXT="${CLUSTER_NAME}"
}

# Every kubectl call in the scripts and scenarios runs through this function, which names the
# kubeconfig and the context explicitly and refuses to run before use_cluster.
kubectl() {
  [[ -n "${VERIFIED_CONTEXT}" ]] || fail "kubectl was called before the cluster was verified"
  command kubectl --kubeconfig "${KUBECONFIG}" --context "${VERIFIED_CONTEXT}" "$@"
}

# helm_offline <arguments>: run helm without any cluster or registry login. The kubeconfig and the
# registry config do not exist, so charts are pulled anonymously and no context can be used.
helm_offline() {
  helm --kubeconfig "${SCHEMA_DIR}/no-cluster" --registry-config "${SCHEMA_DIR}/no-registry.json" "$@"
}
