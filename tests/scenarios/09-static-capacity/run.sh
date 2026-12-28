#!/usr/bin/env bash
# Scenario 09 (alpha): a static NodePool keeps a fixed node count without pods, scales with
# kubectl scale and never exceeds limits.nodes.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="static"
readonly NODE_LIMIT=4

scale_nodepool() {
  kubectl scale "nodepool/${NODEPOOL}" --replicas="$1"
}

run_scenario() {
  local since start

  section "Create a static NodePool with 2 replicas"
  since="$(now_utc)"
  start="$(date +%s)"
  apply_manifest nodepool.yaml
  wait_until 600 "2 Ready nodes" ready_nodes_equal "${NODEPOOL}" 2
  record create_to_2_nodes_seconds "$(elapsed_since "${start}")"
  show_nodes "${NODEPOOL}"

  section "Check that empty static nodes are not consolidated"
  sleep 90
  check "2 empty static nodes remain after 90 seconds" ready_nodes_equal "${NODEPOOL}" 2

  section "Scale to 3 replicas"
  start="$(date +%s)"
  scale_nodepool 3
  wait_until 600 "3 Ready nodes" ready_nodes_equal "${NODEPOOL}" 3
  record scale_2_to_3_seconds "$(elapsed_since "${start}")"

  section "Scale to 5 replicas, above limits.nodes (${NODE_LIMIT})"
  scale_nodepool 5
  wait_until 600 "${NODE_LIMIT} Ready nodes" ready_nodes_equal "${NODEPOOL}" "${NODE_LIMIT}"
  sleep 60
  record nodes_with_5_replicas "$(nodeclaim_count "${NODEPOOL}")"
  check "the NodePool stops at limits.nodes (${NODE_LIMIT})" nodeclaims_equal "${NODEPOOL}" "${NODE_LIMIT}"

  section "Scale to 1 replica"
  start="$(date +%s)"
  scale_nodepool 1
  wait_until 600 "1 Ready node" ready_nodes_equal "${NODEPOOL}" 1
  record scale_to_1_seconds "$(elapsed_since "${start}")"
  show_nodes "${NODEPOOL}"
  check "the NodePool scaled down to 1 node" ready_nodes_equal "${NODEPOOL}" 1
  kubectl get "nodepool/${NODEPOOL}" -o jsonpath='{"replicas="}{.spec.replicas}{" nodes="}{.status.nodes}{"\n"}'

  section "Karpenter log"
  karpenter_logs_since "${since}" 'static|created nodeclaim|deleting|limit'
}

cleanup_scenario() {
  delete_manifest nodepool.yaml
  wait_for_nodepool_empty "${NODEPOOL}" 600
}

scenario_main "$@"
