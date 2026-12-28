#!/usr/bin/env bash
# Scenario 04: disruption budgets limit drift replacement to one node at a time, a scheduled
# budget blocks all disruption, and karpenter.sh/do-not-disrupt protects a single node.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="budgets"
readonly NODES=6
readonly BASE_BUDGETS='[{"nodes":"1","reasons":["Drifted"]},{"nodes":"0","reasons":["Underutilized"]}]'

protected_node() {
  nodes_for_pods app=protected-app
}

only_protected_node_drifted() {
  drifted_nodeclaims_equal "${NODEPOOL}" 1 \
    && count_matches eq 0 disrupting_node_count "${NODEPOOL}" \
    && pods_running group=budgets "${NODES}"
}

run_scenario() {
  local since start window protected

  section "Create ${NODES} nodes"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  apply_manifest nodepool.yaml workloads.yaml
  wait_until 900 "${NODES} pods running on separate nodes" pods_running group=budgets "${NODES}"
  wait_for_stable_nodepool "${NODEPOOL}" 30 300
  protected="$(protected_node)"
  show_nodes "${NODEPOOL}"
  record protected_node "${protected}"

  section "Block all disruption with a scheduled budget"
  # The window starts at the current UTC minute and lasts ten minutes
  window="$(date -u +'%-M %-H') * * *"
  kubectl patch "nodepool/${NODEPOOL}" --type merge -p "$(jq -cn --argjson base "${BASE_BUDGETS}" --arg schedule "${window}" \
    '{spec: {disruption: {budgets: ($base + [{nodes: "0", schedule: $schedule, duration: "10m"}])}}}')"
  kubectl get "nodepool/${NODEPOOL}" -o jsonpath='{.spec.disruption.budgets}{"\n"}'

  section "Trigger drift by changing the NodePool template"
  since="$(now_utc)"
  kubectl patch "nodepool/${NODEPOOL}" --type merge -p '{"spec":{"template":{"metadata":{"labels":{"revision":"2"}}}}}'
  wait_until 300 "all ${NODES} NodeClaims marked as drifted" drifted_nodeclaims_equal "${NODEPOOL}" "${NODES}"
  record drift_detection_seconds "${WAITED_SECONDS}"
  observe_disruption "${NODEPOOL}" 120
  record disruptions_during_blocked_window "${MAX_DISRUPTING}"
  check "the scheduled budget blocks drift replacement" test "${MAX_DISRUPTING}" -eq 0

  section "Remove the scheduled budget"
  start="$(date +%s)"
  kubectl patch "nodepool/${NODEPOOL}" --type merge -p "$(jq -cn --argjson base "${BASE_BUDGETS}" '{spec: {disruption: {budgets: $base}}}')"
  watch_disruption "${NODEPOOL}" 1800 only_protected_node_drifted
  record drift_replacement_seconds "$(elapsed_since "${start}")"
  record max_concurrent_disruptions "${MAX_DISRUPTING}"
  show_nodes "${NODEPOOL}"

  check "drift replaced at most one node at a time" test "${MAX_DISRUPTING}" -le 1
  check "drift replaced at least one node" test "${MAX_DISRUPTING}" -ge 1
  check "the do-not-disrupt node is still running" kubectl get node "${protected}"
  check "the do-not-disrupt node is the only drifted node" only_protected_node_drifted
  check "all ${NODES} pods are running" pods_running group=budgets "${NODES}"

  section "Karpenter log"
  karpenter_logs_since "${since}" 'disrupting node|disrupted node|do-not-disrupt|budget'
  section "Karpenter events"
  karpenter_events_since "${since}" | grep -E 'Disrupt|Blocked|Unconsolidatable|DisruptionBlocked' || true
}

cleanup_scenario() {
  delete_manifest workloads.yaml
  kubectl wait --for=delete pod -l group=budgets -n "${TEST_NAMESPACE}" --timeout=120s 2>/dev/null || true
  delete_manifest nodepool.yaml
  wait_for_nodepool_empty "${NODEPOOL}" 900
}

scenario_main "$@"
