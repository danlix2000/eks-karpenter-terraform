#!/usr/bin/env bash
# Scenario 07: AWS FIS sends a Spot interruption notice. Karpenter reads it from the SQS queue,
# launches a replacement node and drains the interrupted node before EC2 reclaims it.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="spot-interruption"
readonly SELECTOR="app=interruption-app"
readonly REPLICAS=2
INTERRUPTED_NODECLAIM=""
ORIGINAL_NODECLAIMS=""

# Finds the original NodeClaim that Karpenter started to delete.
find_interrupted_nodeclaim() {
  local nodeclaim
  for nodeclaim in ${ORIGINAL_NODECLAIMS}; do
    if nodeclaim_deleting "${nodeclaim}"; then
      INTERRUPTED_NODECLAIM="${nodeclaim}"
      return 0
    fi
  done
  return 1
}

# True when a NodeClaim that did not exist before the interruption is Ready. The conditions are
# read directly, because a kubectl call spends about two seconds on authentication.
replacement_ready() {
  nodeclaims_json "${NODEPOOL}" | jq -e --arg original "${ORIGINAL_NODECLAIMS}" '
    ($original | split(" ")) as $old
    | any(.items[];
        .metadata.name as $name
        | (any($old[]; . == $name) | not)
          and any(.status.conditions[]?; .type == "Ready" and .status == "True"))' >/dev/null
}

pods_rescheduled() {
  local node nodeclaim
  pods_running "${SELECTOR}" "${REPLICAS}" || return 1
  while IFS= read -r node; do
    nodeclaim="$(nodeclaim_for_node "${node}")"
    [[ "${nodeclaim}" != "${INTERRUPTED_NODECLAIM}" ]] || return 1
  done < <(nodes_for_pods "${SELECTOR}")
}

experiment_status() {
  aws fis get-experiment --id "$1" --query experiment.state.status --output text
}

experiment_finished() {
  [[ "$(experiment_status "$1")" =~ ^(completed|stopped|failed)$ ]]
}

run_scenario() {
  local since start experiment_id rescheduled

  [[ -n "${FIS_TEMPLATE_ID:-}" ]] || fail "No FIS experiment template in the Terraform outputs. Set enable_fis_experiment = true."

  section "Run the workload on Spot capacity"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  apply_manifest nodepool.yaml workload.yaml
  wait_until 600 "${REPLICAS} pods running" pods_running "${SELECTOR}" "${REPLICAS}"
  wait_for_stable_nodepool "${NODEPOOL}" 30 300
  ORIGINAL_NODECLAIMS="$(nodeclaim_names "${NODEPOOL}" | tr '\n' ' ')"
  show_nodes "${NODEPOOL}"
  check "the workload runs on Spot capacity" all_pods_on_label "${SELECTOR}" karpenter.sh/capacity-type spot

  section "Start the AWS FIS Spot interruption experiment"
  since="$(now_utc)"
  start="$(date +%s)"
  experiment_id="$(aws fis start-experiment --experiment-template-id "${FIS_TEMPLATE_ID}" \
    --tags "Scenario=${SCENARIO_NAME}" --query experiment.id --output text)"
  record fis_experiment_id "${experiment_id}"

  wait_until 300 "Karpenter starts to drain the interrupted node" find_interrupted_nodeclaim
  record notice_to_drain_seconds "${WAITED_SECONDS}"
  record interrupted_nodeclaim "${INTERRUPTED_NODECLAIM}"
  wait_until 300 "replacement NodeClaim ready" replacement_ready
  record notice_to_replacement_ready_seconds "$(elapsed_since "${start}")"
  wait_until 300 "pods running on the replacement capacity" pods_rescheduled
  rescheduled="$(elapsed_since "${start}")"
  record notice_to_pods_rescheduled_seconds "${rescheduled}"
  wait_until 300 "interrupted NodeClaim removed" nodeclaim_gone "${INTERRUPTED_NODECLAIM}"
  record notice_to_interrupted_node_removed_seconds "$(elapsed_since "${start}")"
  wait_until 300 "FIS experiment finished" experiment_finished "${experiment_id}" || true
  record fis_experiment_status "$(experiment_status "${experiment_id}")"

  section "Result"
  show_nodes "${NODEPOOL}"
  show_pods "${SELECTOR}"
  check "Karpenter drained the interrupted node" nodeclaim_gone "${INTERRUPTED_NODECLAIM}"
  check "all pods run on replacement capacity" pods_rescheduled
  check "pods were rescheduled within the two-minute notice period" test "${rescheduled}" -le 120

  section "Karpenter log"
  karpenter_logs_since "${since}" 'interrupt|spot|disrupting node|launched nodeclaim'
  section "Karpenter events"
  karpenter_events_since "${since}"
}

cleanup_scenario() {
  delete_manifest workload.yaml nodepool.yaml
  wait_for_nodepool_empty "${NODEPOOL}" 600
}

scenario_main "$@"
