#!/usr/bin/env bash
# Scenario 03: Karpenter consolidates underutilised and empty nodes after the workload scales down.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="general"
readonly SELECTOR="app=inflate"

run_scenario() {
  local since start initial_names initial_cpu

  section "Scale inflate to 10 replicas"
  apply_shared_workloads
  kubectl scale deployment/inflate -n "${TEST_NAMESPACE}" --replicas=10
  wait_until 600 "10 inflate pods running" pods_running "${SELECTOR}" 10
  wait_for_stable_nodepool "${NODEPOOL}" 30 300
  initial_names="$(nodeclaim_names "${NODEPOOL}" | tr '\n' ' ')"
  initial_cpu="$(nodepool_cpu "${NODEPOOL}")"
  show_nodes "${NODEPOOL}"
  record nodes_for_10_replicas "$(nodeclaim_count "${NODEPOOL}")"
  record vcpus_for_10_replicas "${initial_cpu}"
  record instance_types_for_10_replicas "$(label_summary "${NODEPOOL}" node.kubernetes.io/instance-type)"

  section "Scale inflate to 3 replicas (underutilised consolidation)"
  since="$(now_utc)"
  start="$(date +%s)"
  kubectl scale deployment/inflate -n "${TEST_NAMESPACE}" --replicas=3
  # Ten pods can fit on one node, so consolidation may replace nodes instead of deleting them
  wait_until 600 "first consolidation action" nodeclaims_changed "${NODEPOOL}" "${initial_names}"
  record scale_down_to_first_consolidation_seconds "${WAITED_SECONDS}"
  wait_for_stable_nodepool "${NODEPOOL}" 120 900
  record scale_down_to_stable_seconds "$(elapsed_since "${start}")"
  show_nodes "${NODEPOOL}"
  record nodes_for_3_replicas "$(nodeclaim_count "${NODEPOOL}")"
  record vcpus_for_3_replicas "$(nodepool_cpu "${NODEPOOL}")"
  record instance_types_for_3_replicas "$(label_summary "${NODEPOOL}" node.kubernetes.io/instance-type)"
  check "NodePool vCPU capacity went down after scaling to 3 replicas" nodepool_cpu_below "${NODEPOOL}" "${initial_cpu}"
  check "3 inflate pods are running" pods_running "${SELECTOR}" 3

  section "Consolidation decisions"
  karpenter_logs_since "${since}" 'disrupting node|disrupted node|deleted node'

  section "Scale inflate to 0 replicas (empty node consolidation)"
  since="$(now_utc)"
  start="$(date +%s)"
  kubectl scale deployment/inflate -n "${TEST_NAMESPACE}" --replicas=0
  wait_until 600 "no NodeClaims left" nodeclaims_equal "${NODEPOOL}" 0
  record scale_to_zero_until_no_nodes_seconds "${WAITED_SECONDS}"
  check "all nodes in NodePool ${NODEPOOL} are removed" nodeclaims_equal "${NODEPOOL}" 0
  karpenter_logs_since "${since}" 'disrupting node'
}

cleanup_scenario() {
  kubectl delete deployment/inflate -n "${TEST_NAMESPACE}" --ignore-not-found
  wait_for_nodepool_empty "${NODEPOOL}" 600
}

scenario_main "$@"
