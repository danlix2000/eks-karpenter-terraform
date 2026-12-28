#!/usr/bin/env bash
# Scenario 05: a new AMI alias on the EC2NodeClass drifts every node, and Karpenter replaces
# them one at a time within the disruption budget.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="drift"
readonly NODECLASS="drift-demo"
readonly NODES=3
OLD_AMIS=""
NEW_AMIS=""

nodeclass_amis() {
  kubectl get "ec2nodeclass/${NODECLASS}" -o json | jq -r '[.status.amis[]?.id] | unique | join(" ")'
}

nodeclaim_images() {
  nodeclaims_json "${NODEPOOL}" | jq -r '.items[] | "\(.metadata.name) \(.status.imageID // "pending")"'
}

nodeclass_amis_changed() {
  local current
  current="$(nodeclass_amis)"
  [[ -n "${current}" && "${current}" != "${OLD_AMIS}" ]]
}

no_old_ami_left() {
  nodeclaims_json "${NODEPOOL}" | jq -e --arg amis "${OLD_AMIS}" '
    ($amis | split(" ")) as $old | all(.items[]; (.status.imageID // "") as $id | all($old[]; . != $id))' >/dev/null
}

drifted_count_at_least() {
  count_matches ge "$1" drifted_nodeclaim_count "${NODEPOOL}" || count_matches ge "$1" disrupting_node_count "${NODEPOOL}"
}

# True when every NodeClaim runs an AMI from the new alias and the pods are back.
all_nodes_on_new_ami() {
  nodeclaims_json "${NODEPOOL}" | jq -e --arg amis "${NEW_AMIS}" '
    ($amis | split(" ")) as $new |
    (.items | length) > 0 and
    all(.items[]; .metadata.deletionTimestamp == null and ((.status.imageID // "") as $id | any($new[]; . == $id)))' >/dev/null \
    && count_matches eq 0 disrupting_node_count "${NODEPOOL}" \
    && pods_running app=drift-app "${NODES}"
}

run_scenario() {
  local since start before after

  section "Create ${NODES} nodes on ${AMI_ALIAS}"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  apply_manifest nodeclass.yaml
  kubectl wait --for=condition=Ready "ec2nodeclass/${NODECLASS}" --timeout=180s
  apply_manifest nodepool.yaml workload.yaml
  wait_until 900 "${NODES} pods running" pods_running app=drift-app "${NODES}"
  wait_for_stable_nodepool "${NODEPOOL}" 30 300
  OLD_AMIS="$(nodeclass_amis)"
  before="$(nodeclaim_images)"
  log "${before}"
  record old_ami_alias "${AMI_ALIAS}"
  record old_amis "${OLD_AMIS}"

  section "Change the AMI alias to ${AMI_ALIAS_DRIFT_TARGET}"
  since="$(now_utc)"
  start="$(date +%s)"
  kubectl patch "ec2nodeclass/${NODECLASS}" --type merge \
    -p "{\"spec\":{\"amiSelectorTerms\":[{\"alias\":\"${AMI_ALIAS_DRIFT_TARGET}\"}]}}"
  wait_until 300 "EC2NodeClass resolves the new AMIs" nodeclass_amis_changed
  NEW_AMIS="$(nodeclass_amis)"
  record new_ami_alias "${AMI_ALIAS_DRIFT_TARGET}"
  record new_amis "${NEW_AMIS}"
  wait_until 600 "first NodeClaim marked as drifted" drifted_count_at_least 1
  record ami_change_to_drift_detection_seconds "$(elapsed_since "${start}")"

  watch_disruption "${NODEPOOL}" 2400 all_nodes_on_new_ami
  record drift_replacement_seconds "$(elapsed_since "${start}")"
  record max_concurrent_disruptions "${MAX_DISRUPTING}"

  section "Result"
  after="$(nodeclaim_images)"
  log "Before:"
  log "${before}"
  log "After:"
  log "${after}"
  show_nodes "${NODEPOOL}"
  check "every node runs an AMI from ${AMI_ALIAS_DRIFT_TARGET}" all_nodes_on_new_ami
  check "no node runs an AMI from ${AMI_ALIAS}" no_old_ami_left
  check "drift replaced at most one node at a time" test "${MAX_DISRUPTING}" -le 1
  check "all ${NODES} pods are running" pods_running app=drift-app "${NODES}"

  section "Karpenter log"
  karpenter_logs_since "${since}" 'drift|disrupting node|launched nodeclaim'
}

cleanup_scenario() {
  delete_manifest workload.yaml nodepool.yaml
  wait_for_nodepool_empty "${NODEPOOL}" 900
  delete_manifest nodeclass.yaml
}

scenario_main "$@"
