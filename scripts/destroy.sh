#!/usr/bin/env bash
# Tear down the deployment in config.env in an order that leaves no Karpenter capacity behind:
# workloads, then NodePools (wait for zero NodeClaims), then EC2NodeClasses while the controller
# still runs, then the Terraform resources, then the cleanup check. Everything before the
# confirmation is read-only, and a check that cannot be completed stops the script.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/state-lib.sh
source "${LIB_DIR}/state-lib.sh"

readonly TEST_NAMESPACE="karpenter-tests"
readonly NODECLAIM_TIMEOUT=900

cluster_present=false
instances=""
destroy_plan=""

usage() {
  cat <<USAGE
Usage: $(basename "$0") [--preview] [--confirm <account>/<region>/<cluster>] [--help]

Destroy the deployment in config.env. Shows what will be deleted and asks for
the cluster name before it changes anything.

Options:
  --preview        Show what would be deleted and stop
  --confirm <id>   Confirm without a prompt. The ID must match the deployment
                   that the preview shows
  --help           Show this help
USAGE
}

# Instances that Karpenter launched for this cluster, one "ID type NodePool" line each. Karpenter
# adds both tags to every instance, and cluster names are unique in an account and region.
read_karpenter_instances() {
  aws_lookup "" ec2 describe-instances --filters \
    "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned" \
    "Name=tag-key,Values=karpenter.sh/nodepool" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped"
  instances="$(jq -r '.Reservations[].Instances[]
    | "\(.InstanceId) \(.InstanceType) \(.Tags[] | select(.Key == "karpenter.sh/nodepool") | .Value)"' \
    <<<"${AWS_RESPONSE}")" || fail "Unexpected AWS response for the instances of ${CLUSTER_NAME}"
}

# names <kubectl resource>: names of all objects of a cluster-scoped resource on one line.
names() {
  local list
  list="$(kubectl get "$1" -o json)" || fail "Cannot list $1. Check the AWS session and cluster access, then run make destroy again."
  jq -r '[.items[].metadata.name] | if length == 0 then "none" else join(", ") end' <<<"${list}"
}

# crd_installed <name>: stops the script when the API cannot be read, so that a failed call is never
# taken for a missing CRD, which would skip the Karpenter cleanup.
crd_installed() {
  local found
  found="$(kubectl get crd "$1" --ignore-not-found -o name)" \
    || fail "Cannot read CRD $1. Check the AWS session and cluster access, then run make destroy again."
  [[ -n "${found}" ]]
}

# Load balancers of Services are created outside Terraform and block the deletion of the VPC.
check_load_balancer_services() {
  local services
  services="$(kubectl get services --all-namespaces -o json)" \
    || fail "Cannot list Services. Check the AWS session and cluster access, then run make destroy again."
  services="$(jq -r '.items[] | select(.spec.type == "LoadBalancer") | "\(.metadata.namespace)/\(.metadata.name)"' <<<"${services}")"
  [[ -z "${services}" ]] \
    || fail "Delete these Services of type LoadBalancer first, so that AWS removes their load balancers: ${services//$'\n'/, }"
}

inspect_deployment() {
  local cluster_status
  read_state
  read_karpenter_instances
  if find_cluster; then
    cluster_present=true
    state_tracks aws_eks_cluster \
      || fail "Cluster ${CLUSTER_NAME} exists, but the state at $(state_key) does not track it. Check TF_STATE_BUCKET in config.env."
    cluster_status="$(jq -r '.cluster.status' <<<"${CLUSTER_JSON}")"
    [[ "${cluster_status}" == "ACTIVE" ]] \
      || fail "Cluster ${CLUSTER_NAME} is ${cluster_status}. Run make destroy again when it is ACTIVE or gone."
    use_cluster
    check_load_balancer_services
  else
    [[ -z "${instances}" ]] || {
      log "${instances}" >&2
      fail "Cluster ${CLUSTER_NAME} no longer exists, but the Karpenter instances above still run and block the VPC deletion. See docs/cleanup.md."
    }
    ! state_tracks helm_release \
      || fail "Cluster ${CLUSTER_NAME} no longer exists, but the state still lists its Helm releases. See docs/cleanup.md."
  fi
}

write_destroy_plan() {
  local arguments
  mapfile -t arguments < <(identity_arguments)
  # The variable has no default, but its value is not used when resources are destroyed
  terraform -chdir="${TF_DIR}" plan -destroy -input=false -out="${DESTROY_PLAN_FILE}" "${arguments[@]}" \
    -var='endpoint_public_access_cidrs=["192.0.2.1/32"]' >/dev/null
  destroy_plan="$(terraform -chdir="${TF_DIR}" show -json "${DESTROY_PLAN_FILE}")"
  jq -e '[.resource_changes[]?.change.actions - ["delete", "no-op", "read"]] | flatten == []' \
    <<<"${destroy_plan}" >/dev/null || fail "The destroy plan contains changes other than deletions"
}

print_preview() {
  local nodepools nodeclaims nodeclasses
  log ""
  log "Deployment:  ${DEPLOYMENT_ID}"
  log "Identity:    ${IDENTITY_ARN}"
  log "State:       s3://${TF_STATE_BUCKET}/$(state_key)"
  log ""
  log "To be deleted:"
  if [[ "${cluster_present}" == true ]]; then
    log "  Namespace:       ${TEST_NAMESPACE} with all workloads in it"
    if crd_installed nodepools.karpenter.sh; then
      nodepools="$(names nodepools)"
      nodeclaims="$(names nodeclaims)"
      nodeclasses="$(names ec2nodeclasses)"
      log "  NodePools:       ${nodepools}"
      log "  NodeClaims:      ${nodeclaims}"
      log "  EC2NodeClasses:  ${nodeclasses}"
    fi
    log "  EC2 instances launched by Karpenter:"
    log "    ${instances:+${instances//$'\n'/$'\n'    }}${instances:-none}"
  else
    log "  Cluster ${CLUSTER_NAME} does not exist, so there is no Kubernetes cleanup"
  fi
  log "  Terraform resources:"
  jq -r '[.resource_changes[]? | select(.change.actions == ["delete"]) | .type] | group_by(.)
    | (.[] | "    \(length) x \(.[0])"), "    \(flatten | length) in total"' <<<"${destroy_plan}"
  log ""
  log "To be kept: the state bucket ${TF_STATE_BUCKET}, the EC2 Spot and EKS service-linked roles, and the"
  log "KMS key, which AWS deletes after its 7-day waiting period."
  log ""
}

remove_karpenter_capacity() {
  local start list count

  info "Deleting test workloads in namespace ${TEST_NAMESPACE}"
  kubectl delete namespace "${TEST_NAMESPACE}" --ignore-not-found --wait=false

  if ! crd_installed nodepools.karpenter.sh; then
    info "Karpenter CRDs are not installed. Skipping Karpenter cleanup."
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
    if ! list="$(kubectl get nodeclaims -o json)" || ! count="$(jq -e '.items | length' <<<"${list}")"; then
      fail "Cannot list NodeClaims. Check the AWS session and cluster access, then run make destroy again."
    fi
    ((count > 0)) || break
    if (($(date +%s) - start >= NODECLAIM_TIMEOUT)); then
      kubectl get nodeclaims
      fail "NodeClaims still exist after ${NODECLAIM_TIMEOUT}s. The Terraform resources were not touched. See docs/cleanup.md."
    fi
    info "${count} NodeClaims remaining"
    sleep 15
  done

  info "Deleting EC2NodeClasses so that Karpenter removes its instance profiles"
  kubectl delete ec2nodeclasses --all --ignore-not-found --timeout=5m \
    || fail "The EC2NodeClasses were not deleted. The Terraform resources were not touched. See docs/cleanup.md."

  read_karpenter_instances
  [[ -z "${instances}" ]] \
    || fail "Karpenter instances still run although no NodeClaims remain: ${instances//$'\n'/, }. See docs/cleanup.md."
}

main() {
  local preview=false confirmation=""
  while (($# > 0)); do
    case "$1" in
      --preview) preview=true ;;
      --confirm)
        confirmation="${2:?--confirm needs a deployment ID}"
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        exit 2
        ;;
    esac
    shift
  done

  require_tools kubectl terraform curl
  require_deployment
  require_backend
  info "Inspecting ${DEPLOYMENT_ID}, nothing is changed yet"
  inspect_deployment
  if [[ "${cluster_present}" == false ]] && ((STATE_RESOURCES == 0)); then
    log "The cluster does not exist and the Terraform state tracks no resources. Nothing to destroy."
    [[ "${preview}" == true ]] || "${LIB_DIR}/verify-clean.sh"
    exit 0
  fi
  trap 'rm -f "${DESTROY_PLAN_FILE}"' EXIT
  write_destroy_plan
  print_preview
  if [[ "${preview}" == true ]]; then
    log "Preview only. Nothing was changed."
    exit 0
  fi
  confirm_deployment "${confirmation}"

  [[ "${cluster_present}" == false ]] || remove_karpenter_capacity
  info "Destroying the Terraform resources"
  terraform -chdir="${TF_DIR}" apply -input=false "${DESTROY_PLAN_FILE}"
  rm -f "${KUBECONFIG}"

  info "Checking for leftover resources"
  "${LIB_DIR}/verify-clean.sh"
}

main "$@"
