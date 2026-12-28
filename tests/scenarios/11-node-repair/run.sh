#!/usr/bin/env bash
# Scenario 11 (alpha): the kubelet is stopped on one node through SSM. The node reports NotReady,
# and after the 30-minute toleration Karpenter node repair replaces it.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="repair"
readonly SELECTOR="app=repair-app"
readonly NODES=3
readonly TOLERATION_SECONDS=1800

node_not_ready() {
  kubectl get node "$1" -o json \
    | jq -e 'any(.status.conditions[]; .type == "Ready" and .status != "True")' >/dev/null
}

ssm_online() {
  [[ "$(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$1" \
    --query 'InstanceInformationList[0].PingStatus' --output text)" == "Online" ]]
}

run_scenario() {
  local since node nodeclaim instance_id command_id broken_at not_ready_at repair_at not_ready_seconds

  section "Create ${NODES} nodes"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  apply_manifest nodepool.yaml workload.yaml
  wait_until 900 "${NODES} pods running on separate nodes" pods_running "${SELECTOR}" "${NODES}"
  wait_for_stable_nodepool "${NODEPOOL}" 30 300
  show_nodes "${NODEPOOL}"

  node="$(nodes_for_pods "${SELECTOR}" | head -n 1)"
  nodeclaim="$(nodeclaim_for_node "${node}")"
  instance_id="$(kubectl get node "${node}" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}')"
  [[ "${instance_id}" =~ ^i-[0-9a-f]+$ ]] || fail "Cannot read the instance ID of node ${node}"
  record target_node "${node}"
  record target_nodeclaim "${nodeclaim}"
  record target_instance "${instance_id}"

  section "Stop the kubelet on ${node} through SSM Run Command"
  wait_until 300 "SSM Agent online on ${instance_id}" ssm_online "${instance_id}"
  since="$(now_utc)"
  command_id="$(aws ssm send-command --instance-ids "${instance_id}" --document-name AWS-RunShellScript \
    --comment "Karpenter node repair scenario" --parameters 'commands=["systemctl stop kubelet"]' \
    --query Command.CommandId --output text)"
  aws ssm wait command-executed --command-id "${command_id}" --instance-id "${instance_id}" || true
  broken_at="$(date +%s)"
  record ssm_command_status "$(aws ssm get-command-invocation --command-id "${command_id}" \
    --instance-id "${instance_id}" --query Status --output text)"

  wait_until 600 "node ${node} reports NotReady" node_not_ready "${node}"
  not_ready_at="$(date +%s)"
  record kubelet_stop_to_not_ready_seconds "$((not_ready_at - broken_at))"

  section "Wait for node repair (toleration ${TOLERATION_SECONDS}s for Ready=Unknown)"
  wait_until 3000 "Karpenter repairs NodeClaim ${nodeclaim}" nodeclaim_deleting "${nodeclaim}"
  repair_at="$(date +%s)"
  not_ready_seconds=$((repair_at - not_ready_at))
  record not_ready_to_repair_seconds "${not_ready_seconds}"
  wait_until 1200 "NodeClaim ${nodeclaim} removed" nodeclaim_gone "${nodeclaim}"
  record repair_to_node_removed_seconds "$(elapsed_since "${repair_at}")"
  wait_until 900 "${NODES} pods running" pods_running "${SELECTOR}" "${NODES}"

  section "Result"
  show_nodes "${NODEPOOL}"
  check "Karpenter waited for the toleration before the repair" test "${not_ready_seconds}" -ge $((TOLERATION_SECONDS - 60))
  check "the unhealthy node is removed" nodeclaim_gone "${nodeclaim}"
  check "all ${NODES} pods are running" pods_running "${SELECTOR}" "${NODES}"

  section "Karpenter log"
  karpenter_logs_since "${since}" 'repair|unhealthy|disrupting node|deleted node|launched nodeclaim'
  section "Karpenter events"
  karpenter_events_since "${since}"
}

cleanup_scenario() {
  delete_manifest workload.yaml nodepool.yaml
  wait_for_nodepool_empty "${NODEPOOL}" 1200
}

scenario_main "$@"
