#!/usr/bin/env bash
# Write a saved Terraform plan for the deployment in config.env, with EKS API access limited to the
# public IP address of this workstation, and record which deployment and state the plan was made for.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/state-lib.sh
source "${LIB_DIR}/state-lib.sh"

# Terraform reads the Helm releases through the Kubernetes API. Without access, the Helm provider
# reports them as deleted instead of failing, and the plan would install Karpenter a second time.
check_helm_access() {
  use_cluster
  kubectl get secrets -n kube-system -l owner=helm -o name >/dev/null \
    || fail "Cannot read the Helm releases of ${CLUSTER_NAME}, so Terraform would take them for deleted. Check the AWS session and cluster access, then run make plan again."
}

main() {
  local cidr arguments
  require_tools terraform kubectl curl sha256sum
  require_deployment
  require_backend
  read_state
  cidr="$(operator_cidr)"
  mapfile -t arguments < <(identity_arguments)
  rm -f "${PLAN_FILE}" "${PLAN_RECORD}"

  if find_cluster; then
    state_tracks aws_eks_cluster \
      || fail "Cluster ${CLUSTER_NAME} exists, but the state at $(state_key) does not track it. Check TF_STATE_BUCKET in config.env."
    if ! api_access_allowed "${cidr}"; then
      warn "The cluster does not accept ${cidr} yet. This plan only updates the allowed address. Run make plan again after make apply."
      arguments+=('-target=module.eks.aws_eks_cluster.this[0]')
    elif state_tracks helm_release; then
      check_helm_access
    fi
  fi

  info "Planning ${DEPLOYMENT_ID} with EKS API access from ${cidr}"
  terraform -chdir="${TF_DIR}" plan -input=false -out="${PLAN_FILE}" "${arguments[@]}" \
    -var="endpoint_public_access_cidrs=[\"${cidr}\"]"
  plan_record >"${PLAN_RECORD}"
  info "Review the plan above, then run make apply"
}

main "$@"
