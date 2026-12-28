#!/usr/bin/env bash
# Scenario 02: one NodePool serves Graviton, x86, Spot and on-demand pods based on their node selectors.
set -euo pipefail

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"

readonly NODEPOOL="general"

run_scenario() {
  local since start app

  section "Prepare"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  kubectl wait --for=condition=Ready "nodepool/${NODEPOOL}" --timeout=60s

  section "Deploy arm64, amd64 and on-demand workloads"
  since="$(now_utc)"
  start="$(date +%s)"
  apply_manifest workloads.yaml
  wait_until 600 "all scenario pods running" pods_running scenario=spot-and-graviton 5
  record pending_to_all_pods_running_seconds "$(elapsed_since "${start}")"

  section "Result"
  show_nodes "${NODEPOOL}"
  show_pods scenario=spot-and-graviton
  for app in arm64-app amd64-app on-demand-app; do
    record "${app//-/_}_nodes" "$(nodes_for_pods "app=${app}" | while read -r node; do
      printf '%s/%s/%s ' "$(node_label "${node}" node.kubernetes.io/instance-type)" \
        "$(node_label "${node}" kubernetes.io/arch)" "$(node_label "${node}" karpenter.sh/capacity-type)"
    done)"
  done

  check "arm64-app runs on arm64 (Graviton) nodes" all_pods_on_label app=arm64-app kubernetes.io/arch arm64
  check "amd64-app runs on amd64 nodes" all_pods_on_label app=amd64-app kubernetes.io/arch amd64
  check "on-demand-app runs on an on-demand node" all_pods_on_label app=on-demand-app karpenter.sh/capacity-type on-demand
  if ! all_pods_on_label app=arm64-app karpenter.sh/capacity-type spot; then
    if [[ "$(nodes_for_pods app=arm64-app)" == "$(nodes_for_pods app=on-demand-app)" ]]; then
      log "arm64-app shares the on-demand node of on-demand-app. Karpenter packs pods with compatible requirements onto one NodeClaim."
    else
      warn "arm64-app is not on Spot capacity. Karpenter falls back to on-demand when Spot is unavailable."
    fi
  fi

  section "Karpenter log"
  karpenter_logs_since "${since}" 'created nodeclaim|launched nodeclaim'
}

cleanup_scenario() {
  delete_manifest workloads.yaml
  wait_for_nodepool_empty "${NODEPOOL}" 600
}

scenario_main "$@"
