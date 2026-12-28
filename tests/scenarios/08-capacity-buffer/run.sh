#!/usr/bin/env bash
# Scenario 08 (alpha): a CapacityBuffer keeps spare nodes ready, new pods start on them without
# waiting for a launch, and Karpenter refills the buffer afterwards.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="buffer"
readonly SELECTOR="app=buffer-consumer"
readonly CHUNKS=3
readonly BUFFER="capacitybuffers.autoscaling.x-k8s.io/buffer"

buffer_condition() {
  kubectl get "${BUFFER}" -n "${TEST_NAMESPACE}" -o json \
    | jq -r --arg type "$1" '.status.conditions[]? | select(.type == $type) | .status'
}

buffer_fits_existing_capacity() {
  [[ "$(buffer_condition ReadyForProvisioning)" == "True" ]] && [[ "$(buffer_condition Provisioning)" == "True" ]]
}

buffer_refilled() {
  buffer_fits_existing_capacity && nodepool_settled "${NODEPOOL}" \
    && count_matches gt "$1" nodeclaim_count "${NODEPOOL}"
}

show_buffer() {
  kubectl get "${BUFFER}" -n "${TEST_NAMESPACE}" -o json \
    | jq -r '"replicas=\(.status.replicas // 0)", (.status.conditions[]? | "\(.type)=\(.status) \(.reason): \(.message)")'
}

# True when every consumer pod runs on a node that existed before the scale-up.
pods_on_buffer_nodes() {
  local node
  while IFS= read -r node; do
    grep -qw "$(nodeclaim_for_node "${node}")" <<<"$1" || return 1
  done < <(nodes_for_pods "${SELECTOR}")
}

run_scenario() {
  local since start buffer_nodes buffer_count scheduled

  section "Create the CapacityBuffer"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  since="$(now_utc)"
  start="$(date +%s)"
  apply_manifest nodepool.yaml buffer.yaml workload.yaml
  wait_until 600 "buffer capacity provisioned" buffer_fits_existing_capacity
  wait_for_stable_nodepool "${NODEPOOL}" 30 300
  record buffer_provisioned_seconds "$(elapsed_since "${start}")"
  buffer_nodes="$(nodeclaim_names "${NODEPOOL}" | tr '\n' ' ')"
  buffer_count="$(nodeclaim_count "${NODEPOOL}")"
  show_buffer
  show_nodes "${NODEPOOL}"
  record buffer_nodes "${buffer_count}"

  section "Check that empty consolidation keeps the buffer nodes"
  sleep 120
  check "buffer nodes survive consolidateAfter (1m) with no real pods" test "$(nodeclaim_names "${NODEPOOL}" | tr '\n' ' ')" == "${buffer_nodes}"

  section "Scale the consumer to ${CHUNKS} replicas"
  start="$(date +%s)"
  kubectl scale deployment/buffer-consumer -n "${TEST_NAMESPACE}" --replicas="${CHUNKS}"
  wait_until 300 "${CHUNKS} consumer pods running" pods_running "${SELECTOR}" "${CHUNKS}"
  scheduled="$(elapsed_since "${start}")"
  record scale_up_to_pods_running_seconds "${scheduled}"
  show_pods "${SELECTOR}"
  check "consumer pods run on the pre-provisioned buffer nodes" pods_on_buffer_nodes "${buffer_nodes}"
  check "consumer pods started within 30 seconds" test "${scheduled}" -le 30

  section "Wait for Karpenter to refill the buffer"
  wait_until 600 "buffer refilled with new nodes" buffer_refilled "${buffer_count}"
  record buffer_refill_seconds "$(elapsed_since "${start}")"
  show_buffer
  show_nodes "${NODEPOOL}"
  record nodes_after_refill "$(nodeclaim_count "${NODEPOOL}")"
  check "the buffer fits existing capacity again" buffer_fits_existing_capacity

  section "Karpenter log"
  karpenter_logs_since "${since}" 'buffer|created nodeclaim|Unconsolidatable'
}

cleanup_scenario() {
  delete_manifest workload.yaml buffer.yaml nodepool.yaml
  wait_for_nodepool_empty "${NODEPOOL}" 600
}

scenario_main "$@"
