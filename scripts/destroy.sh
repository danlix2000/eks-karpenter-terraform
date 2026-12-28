#!/usr/bin/env bash
# Tear down the environment in an order that leaves no Karpenter capacity behind:
# workloads, then NodePools (wait for zero NodeClaims), then EC2NodeClasses while
# the controller still runs, then terraform destroy, then the kubeconfig entries
# and the clean-up check.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly TEST_NAMESPACE="karpenter-tests"
readonly NODECLAIM_TIMEOUT=900

usage() {
  cat <<USAGE
Usage: $(basename "$0") [--yes] [--help]

Destroy the ${CLUSTER_NAME} environment. Asks for the cluster name as
confirmation unless --yes is given.
USAGE
}

confirm() {
  local answer
  log "This destroys every resource of ${CLUSTER_NAME} in ${AWS_REGION} (account identity: $(check_aws_identity))."
  read -r -p "Type the cluster name to continue: " answer
  [[ "${answer}" == "${CLUSTER_NAME}" ]] || fail "Confirmation did not match. Nothing was destroyed."
}

nodeclaim_count() {
  kubectl get nodeclaims -o json | jq '.items | length'
}

# crd_installed <name>: stops the destroy when the API cannot be read, so that a failed call is
# never taken for a missing CRD, which would skip the Karpenter clean-up.
crd_installed() {
  local found
  found="$(kubectl get crd "$1" --ignore-not-found -o name)" \
    || fail "Cannot read CRD $1. Check the AWS session and cluster access, then run make destroy again."
  [[ -n "${found}" ]]
}

remove_karpenter_capacity() {
  local start count

  info "Deleting test workloads in namespace ${TEST_NAMESPACE}"
  kubectl delete namespace "${TEST_NAMESPACE}" --ignore-not-found --wait=false

  if ! crd_installed nodepools.karpenter.sh; then
    info "Karpenter CRDs are not installed. Skipping Karpenter clean-up."
    return
  fi

  if crd_installed nodeoverlays.karpenter.sh; then
    info "Deleting NodeOverlays"
    kubectl delete nodeoverlays --all --ignore-not-found --timeout=2m
  fi

  info "Deleting NodePools"
  kubectl delete nodepools --all --ignore-not-found --wait=false

  info "Waiting for Karpenter to terminate its nodes"
  start="$(date +%s)"
  while true; do
    if ! count="$(nodeclaim_count)" || [[ ! "${count}" =~ ^[0-9]+$ ]]; then
      fail "Cannot list NodeClaims. Check the AWS session and cluster access, then run make destroy again."
    fi
    ((count > 0)) || break
    if (($(date +%s) - start >= NODECLAIM_TIMEOUT)); then
      kubectl get nodeclaims
      fail "NodeClaims still exist after ${NODECLAIM_TIMEOUT}s. Investigate before running terraform destroy."
    fi
    info "${count} NodeClaims remaining"
    sleep 15
  done

  info "Deleting EC2NodeClasses so that Karpenter removes its instance profiles"
  kubectl delete ec2nodeclasses --all --ignore-not-found --timeout=5m
}

# make kubeconfig added the cluster to ~/.kube/config. Remove its context, cluster and user
# entries, but only when the context points at this EKS cluster.
remove_kubeconfig_entries() {
  local config="${HOME}/.kube/config" cluster user
  [[ -f "${config}" ]] || return 0
  cluster="$(kubectl config view --kubeconfig "${config}" \
    -o jsonpath="{.contexts[?(@.name==\"${CLUSTER_NAME}\")].context.cluster}")"
  [[ "${cluster}" == arn:aws:eks:"${AWS_REGION}":*:cluster/"${CLUSTER_NAME}" ]] || return 0
  user="$(kubectl config view --kubeconfig "${config}" \
    -o jsonpath="{.contexts[?(@.name==\"${CLUSTER_NAME}\")].context.user}")"
  info "Removing ${CLUSTER_NAME} from ${config}"
  if [[ "$(kubectl config current-context --kubeconfig "${config}" 2>/dev/null)" == "${CLUSTER_NAME}" ]]; then
    kubectl config unset current-context --kubeconfig "${config}" >/dev/null
  fi
  kubectl config delete-context "${CLUSTER_NAME}" --kubeconfig "${config}" >/dev/null
  kubectl config delete-cluster "${cluster}" --kubeconfig "${config}" >/dev/null
  if [[ -n "${user}" ]]; then
    kubectl config delete-user "${user}" --kubeconfig "${config}" >/dev/null
  fi
}

terraform_destroy() {
  local cidr
  [[ -f "${TF_DIR}/backend.hcl" ]] || fail "terraform/backend.hcl is missing. Run make bootstrap first."
  cidr="$(operator_cidr)"
  terraform -chdir="${TF_DIR}" init -backend-config=backend.hcl -input=false >/dev/null
  info "Running terraform destroy"
  TF_VAR_endpoint_public_access_cidrs="[\"${cidr}\"]" terraform -chdir="${TF_DIR}" destroy -auto-approve -input=false
}

main() {
  local assume_yes=false
  case "${1:-}" in
    "") ;;
    --yes) assume_yes=true ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac

  require_tools aws kubectl terraform jq curl
  check_credential_env
  check_aws_identity >/dev/null
  [[ "${assume_yes}" == true ]] || confirm

  if cluster_exists; then
    check_api_access
    use_cluster_kubeconfig
    remove_karpenter_capacity
  else
    info "Cluster ${CLUSTER_NAME} not found. Skipping Kubernetes clean-up."
  fi

  terraform_destroy
  rm -f "${REPO_ROOT}/.kube/${CLUSTER_NAME}.config"
  remove_kubeconfig_entries

  info "Checking for leftover resources"
  "${LIB_DIR}/verify-clean.sh"
}

main "$@"
