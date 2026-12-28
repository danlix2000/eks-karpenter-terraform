#!/usr/bin/env bash
# Scenario 06: expireAfter replaces a node after ten minutes, and terminationGracePeriod
# finishes the drain even though a PodDisruptionBudget blocks the eviction.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="expiring"
readonly EXPIRE_AFTER_SECONDS=600
readonly GRACE_PERIOD_SECONDS=300

pod_moved_from() {
  local node
  node="$(nodes_for_pods app=expiring-app)"
  [[ -n "${node}" && "${node}" != "$1" ]] && pods_running app=expiring-app 1
}

run_scenario() {
  local since nodeclaim node created created_epoch deleted expired_age drain_seconds

  section "Create one node with a pod that cannot be evicted"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  apply_manifest nodepool.yaml workload.yaml
  wait_until 600 "pod running" pods_running app=expiring-app 1
  since="$(now_utc)"
  node="$(nodes_for_pods app=expiring-app)"
  nodeclaim="$(nodeclaim_for_node "${node}")"
  [[ -n "${nodeclaim}" ]] || fail "No NodeClaim found for node ${node}"
  created="$(kubectl get nodeclaim "${nodeclaim}" -o jsonpath='{.metadata.creationTimestamp}')"
  created_epoch="$(date -u -d "${created}" +%s)"
  show_nodes "${NODEPOOL}"
  record nodeclaim "${nodeclaim}"
  record nodeclaim_created "${created}"

  section "Wait for expiration (expireAfter 10m)"
  wait_until 1200 "NodeClaim ${nodeclaim} expires" nodeclaim_deleting "${nodeclaim}"
  # Both timestamps come from the API server, so the local clock does not affect the age
  deleted="$(kubectl get nodeclaim "${nodeclaim}" -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null || true)"
  if [[ -n "${deleted}" ]]; then
    expired_age=$(($(date -u -d "${deleted}" +%s) - created_epoch))
  else
    expired_age=$(($(date +%s) - created_epoch))
  fi
  record nodeclaim_age_at_expiry_seconds "${expired_age}"

  section "Wait for the drain to finish (terminationGracePeriod 5m)"
  kubectl get pdb -n "${TEST_NAMESPACE}" expiring-app
  wait_until 900 "NodeClaim ${nodeclaim} removed" nodeclaim_gone "${nodeclaim}"
  drain_seconds="${WAITED_SECONDS}"
  record expiry_to_node_removed_seconds "${drain_seconds}"
  wait_until 600 "pod running on a new node" pod_moved_from "${node}"
  record expiry_to_pod_running_on_new_node_seconds "$(($(date +%s) - created_epoch - expired_age))"
  show_nodes "${NODEPOOL}"
  show_pods app=expiring-app

  check "the node expired after expireAfter" test "${expired_age}" -ge "${EXPIRE_AFTER_SECONDS}"
  check "the node expired within two minutes of expireAfter" test "${expired_age}" -le $((EXPIRE_AFTER_SECONDS + 120))
  check "terminationGracePeriod bounded the blocked drain" test "${drain_seconds}" -le $((GRACE_PERIOD_SECONDS + 180))
  check "the pod runs on a new node" pod_moved_from "${node}"

  section "Karpenter log"
  karpenter_logs_since "${since}" 'expir|disrupting node|grace|deleted node|launched nodeclaim'
  section "Karpenter events"
  karpenter_events_since "${since}"
}

cleanup_scenario() {
  delete_manifest workload.yaml
  kubectl wait --for=delete pod -l app=expiring-app -n "${TEST_NAMESPACE}" --timeout=120s 2>/dev/null || true
  delete_manifest nodepool.yaml
  wait_for_nodepool_empty "${NODEPOOL}" 900
}

scenario_main "$@"
