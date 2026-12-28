#!/usr/bin/env bash
# Scenario 10 (alpha): a NodeOverlay lowers the simulated price of m7i instances, and Karpenter
# moves the workload to m7i through consolidation.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="overlay"
readonly SELECTOR="app=overlay-app"
readonly TARGET_FAMILY="m7i"

current_family() {
  local node
  node="$(nodes_for_pods "${SELECTOR}")"
  [[ -n "${node}" ]] || return 0
  node_label "${node}" karpenter.k8s.aws/instance-family
}

on_target_family() {
  [[ "$(current_family)" == "${TARGET_FAMILY}" ]] && pods_running "${SELECTOR}" 1 && nodepool_settled "${NODEPOOL}"
}

overlay_ready() {
  kubectl get nodeoverlay prefer-m7i -o json \
    | jq -e 'any(.status.conditions[]?; (.type == "Ready" or .type == "ValidationSucceeded") and .status == "True")' >/dev/null
}

run_scenario() {
  local since start baseline

  section "Baseline without an overlay"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  apply_manifest nodepool.yaml workload.yaml
  wait_until 600 "pod running" pods_running "${SELECTOR}" 1
  wait_for_stable_nodepool "${NODEPOOL}" 30 300
  baseline="$(nodes_for_pods "${SELECTOR}" | while read -r node; do node_label "${node}" node.kubernetes.io/instance-type; done)"
  show_nodes "${NODEPOOL}"
  record baseline_instance_type "${baseline}"
  if [[ "$(current_family)" == "${TARGET_FAMILY}" ]]; then
    warn "The baseline is already ${TARGET_FAMILY}, so the overlay cannot change the choice"
  fi

  section "Apply a NodeOverlay with a 60% discount for ${TARGET_FAMILY}"
  since="$(now_utc)"
  start="$(date +%s)"
  apply_manifest overlay.yaml
  wait_until 180 "NodeOverlay ready" overlay_ready || true
  kubectl get nodeoverlay prefer-m7i -o json | jq -r '.status.conditions[]? | "\(.type)=\(.status) \(.reason // "")"'

  section "Wait for consolidation to move the pod to ${TARGET_FAMILY}"
  if wait_until 900 "pod running on ${TARGET_FAMILY}" on_target_family; then
    record overlay_to_replacement_seconds "$(elapsed_since "${start}")"
    record replaced_by "consolidation"
  else
    log "Consolidation did not replace the node. Recreating the node to check the launch decision."
    kubectl scale deployment/overlay-app -n "${TEST_NAMESPACE}" --replicas=0
    wait_until 600 "NodePool empty" nodeclaims_equal "${NODEPOOL}" 0
    kubectl scale deployment/overlay-app -n "${TEST_NAMESPACE}" --replicas=1
    wait_until 600 "pod running" pods_running "${SELECTOR}" 1
    record replaced_by "new launch"
  fi
  record final_instance_type "$(nodes_for_pods "${SELECTOR}" | while read -r node; do node_label "${node}" node.kubernetes.io/instance-type; done)"
  show_nodes "${NODEPOOL}"
  check "the pod runs on ${TARGET_FAMILY} after the overlay" on_target_family

  section "Karpenter log"
  karpenter_logs_since "${since}" 'overlay|disrupting node|created nodeclaim|launched nodeclaim'
}

cleanup_scenario() {
  delete_manifest overlay.yaml workload.yaml nodepool.yaml
  wait_for_nodepool_empty "${NODEPOOL}" 600
}

scenario_main "$@"
