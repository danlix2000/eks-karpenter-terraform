#!/usr/bin/env bash
# Scenario 01: Karpenter provisions right-sized nodes for pending pods in the general NodePool.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="general"
readonly SELECTOR="app=inflate"
readonly REPLICAS=10

run_scenario() {
  local since start

  section "Prepare"
  apply_shared_workloads
  kubectl wait --for=condition=Ready "nodepool/${NODEPOOL}" --timeout=60s
  check "NodePool ${NODEPOOL} has no nodes before the test" nodeclaims_equal "${NODEPOOL}" 0

  section "Scale inflate to ${REPLICAS} replicas"
  since="$(now_utc)"
  start="$(date +%s)"
  kubectl scale deployment/inflate -n "${TEST_NAMESPACE}" --replicas="${REPLICAS}"

  wait_until 120 "first NodeClaim created" nodeclaims_at_least "${NODEPOOL}" 1
  record pending_to_first_nodeclaim_seconds "${WAITED_SECONDS}"
  wait_until 600 "${REPLICAS} inflate pods running" pods_running "${SELECTOR}" "${REPLICAS}"
  record pending_to_all_pods_running_seconds "$(elapsed_since "${start}")"

  section "Result"
  show_nodeclaims "${NODEPOOL}"
  show_nodes "${NODEPOOL}"
  record nodeclaims "$(nodeclaim_count "${NODEPOOL}")"
  record instance_types "$(label_summary "${NODEPOOL}" node.kubernetes.io/instance-type)"
  record capacity_types "$(label_summary "${NODEPOOL}" karpenter.sh/capacity-type)"
  record architectures "$(label_summary "${NODEPOOL}" kubernetes.io/arch)"

  check "all ${REPLICAS} pods are running" pods_running "${SELECTOR}" "${REPLICAS}"
  check "all pods run on nodes from NodePool ${NODEPOOL}" all_pods_on_label "${SELECTOR}" karpenter.sh/nodepool "${NODEPOOL}"

  section "Karpenter log"
  karpenter_logs_since "${since}" 'found provisionable|computed new nodeclaim|created nodeclaim|launched nodeclaim|registered nodeclaim|initialized nodeclaim'
}

cleanup_scenario() {
  kubectl delete deployment/inflate -n "${TEST_NAMESPACE}" --ignore-not-found
  wait_for_nodepool_empty "${NODEPOOL}" 600
}

scenario_main "$@"
