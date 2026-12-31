#!/usr/bin/env bash
# Helpers for the test scenarios. Each tests/scenarios/<name>/run.sh sources this file,
# defines run_scenario and cleanup_scenario, then calls scenario_main "$@", which verifies the
# deployment and the cluster before any kubectl call, also when run.sh is started directly.
# scripts/run-scenario.sh renders the manifests and exports the Terraform values.
# Predicates return API_ERROR when a kubectl call fails, so that an API error never satisfies
# a wait or a check. The variables below are used by the scenarios that source this file.
# shellcheck disable=SC2034

# shellcheck source=scripts/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/lib.sh"

readonly TEST_NAMESPACE="karpenter-tests"
readonly KARPENTER_NAMESPACE="kube-system"
readonly POLL_SECONDS=5
readonly API_ERROR=2
readonly MAX_API_ERRORS=3

SCENARIO_NAME="${SCENARIO_NAME:-$(basename "$(cd "$(dirname "${BASH_SOURCE[1]}")" && pwd)")}"
SCENARIO_MANIFESTS="${RENDERED_DIR}/tests/scenarios/${SCENARIO_NAME}"
SCENARIO_STARTED_AT=""
WAITED_SECONDS=0
MAX_DISRUPTING=0
FAILED_READINGS=0
CHECK_FAILURES=0
RESULTS=()

section() {
  printf '\n== %s\n' "$*"
}

# Apply files from the rendered manifests of the current scenario.
apply_manifest() {
  local file
  for file in "$@"; do
    kubectl apply -f "${SCENARIO_MANIFESTS}/${file}"
  done
}

delete_manifest() {
  local file
  for file in "$@"; do
    [[ -f "${SCENARIO_MANIFESTS}/${file}" ]] || continue
    kubectl delete -f "${SCENARIO_MANIFESTS}/${file}" --ignore-not-found --wait=false
  done
}

apply_shared_workloads() {
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/inflate.yaml"
}

# wait_until <timeout seconds> <description> <command...>
# Runs the command every POLL_SECONDS until it succeeds and stores the elapsed time in WAITED_SECONDS.
# Stops early when the command reports API_ERROR MAX_API_ERRORS times in a row.
wait_until() {
  local timeout="$1" description="$2" start status api_errors=0
  shift 2
  start="$(date +%s)"
  info "Waiting up to ${timeout}s: ${description}"
  while true; do
    status=0
    "$@" >/dev/null 2>&1 || status=$?
    ((status != 0)) || break
    if ((status == API_ERROR)); then
      api_errors=$((api_errors + 1))
      if ((api_errors >= MAX_API_ERRORS)); then
        warn "Stopped waiting for ${description}: the Kubernetes API could not be read ${api_errors} times in a row. Check the AWS session and cluster access."
        return "${API_ERROR}"
      fi
    else
      api_errors=0
    fi
    if (($(date +%s) - start >= timeout)); then
      WAITED_SECONDS=$(($(date +%s) - start))
      warn "Timed out after ${WAITED_SECONDS}s: ${description}"
      return 1
    fi
    sleep "${POLL_SECONDS}"
  done
  WAITED_SECONDS=$(($(date +%s) - start))
  info "Done after ${WAITED_SECONDS}s: ${description}"
}

nodeclaims_json() {
  kubectl get nodeclaims -l "karpenter.sh/nodepool=$1" -o json
}

nodeclaim_count() {
  nodeclaims_json "$1" | jq '.items | length'
}

ready_node_count() {
  kubectl get nodes -l "karpenter.sh/nodepool=$1" -o json \
    | jq '[.items[] | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))] | length'
}

running_pod_count() {
  kubectl get pods -n "${TEST_NAMESPACE}" -l "$1" -o json \
    | jq '[.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running")] | length'
}

# Number of nodes in a NodePool that count against its disruption budgets: NodeClaims that are
# being deleted or whose node has the disrupted taint. As in Karpenter's budget calculation,
# NodeClaims whose instance is already terminating are not counted.
disrupting_node_count() {
  local tainted
  tainted="$(kubectl get nodes -l "karpenter.sh/nodepool=$1" -o json \
    | jq -c '[.items[] | select(any(.spec.taints[]?; .key == "karpenter.sh/disrupted")) | .metadata.name]')"
  nodeclaims_json "$1" | jq --argjson tainted "${tainted}" '
    [.items[]
     | select(any(.status.conditions[]?; .type == "InstanceTerminating" and .status == "True") | not)
     | select(.metadata.deletionTimestamp != null or (.status.nodeName as $node | $tainted | any(. == $node)))]
    | length'
}

# count_matches <eq|lt|gt|ge> <number> <count helper> [args...]: compares the count a helper prints.
# Returns API_ERROR when the helper fails or prints no number, because bash arithmetic reads the
# empty output of a failed kubectl call as 0.
count_matches() {
  local operator="$1" expected="$2" count
  shift 2
  if ! count="$("$@")" || [[ ! "${count}" =~ ^[0-9]+$ ]]; then
    return "${API_ERROR}"
  fi
  case "${operator}" in
    eq) ((count == expected)) ;;
    lt) ((count < expected)) ;;
    gt) ((count > expected)) ;;
    ge) ((count >= expected)) ;;
    *) fail "Unknown operator ${operator}" ;;
  esac
}

nodeclaims_equal() {
  count_matches eq "$2" nodeclaim_count "$1"
}

nodeclaims_below() {
  count_matches lt "$2" nodeclaim_count "$1"
}

nodeclaims_at_least() {
  count_matches ge "$2" nodeclaim_count "$1"
}

nodeclaim_names() {
  local json
  json="$(nodeclaims_json "$1")" || return "${API_ERROR}"
  jq -r '.items[].metadata.name' <<<"${json}" | sort
}

# nodeclaims_changed <nodepool> <names>: true when the NodeClaims differ from a space-separated list.
nodeclaims_changed() {
  local names
  names="$(nodeclaim_names "$1")" || return "${API_ERROR}"
  [[ -z "${names}" ]] || names="$(tr '\n' ' ' <<<"${names}")"
  [[ "${names}" != "$2" ]]
}

# Total vCPU capacity of the NodeClaims in a NodePool.
nodepool_cpu() {
  nodeclaims_json "$1" | jq '
    [.items[].status.capacity.cpu // "0" | if endswith("m") then (.[:-1] | tonumber) / 1000 else tonumber end]
    | add // 0 | floor'
}

nodepool_cpu_below() {
  count_matches lt "$2" nodepool_cpu "$1"
}

nodeclaim_for_node() {
  kubectl get nodeclaims -o json | jq -r --arg node "$1" '.items[] | select(.status.nodeName == $node) | .metadata.name'
}

# True when the API reports that the NodeClaim does not exist.
nodeclaim_gone() {
  local found
  found="$(kubectl get nodeclaim "$1" --ignore-not-found -o name)" || return "${API_ERROR}"
  [[ -z "${found}" ]]
}

# True when a NodeClaim is being deleted or already gone.
nodeclaim_deleting() {
  local state
  state="$(kubectl get nodeclaim "$1" --ignore-not-found \
    -o jsonpath='{.metadata.name}|{.metadata.deletionTimestamp}')" || return "${API_ERROR}"
  [[ -z "${state}" || -n "${state#*|}" ]]
}

drifted_nodeclaim_count() {
  nodeclaims_json "$1" \
    | jq '[.items[] | select(any(.status.conditions[]?; .type == "Drifted" and .status == "True"))] | length'
}

drifted_nodeclaims_equal() {
  count_matches eq "$2" drifted_nodeclaim_count "$1"
}

# True when every NodeClaim in the NodePool is Ready and none is being deleted.
nodepool_settled() {
  local json
  json="$(nodeclaims_json "$1")" || return "${API_ERROR}"
  jq -e '
    (.items | length > 0) and
    all(.items[]; .metadata.deletionTimestamp == null and
      any(.status.conditions[]?; .type == "Ready" and .status == "True"))' <<<"${json}" >/dev/null
}

# wait_for_stable_nodepool <nodepool> <stable seconds> <timeout seconds>
# Waits until the NodeClaims of a NodePool stay settled and unchanged for the given time.
wait_for_stable_nodepool() {
  local nodepool="$1" stable="$2" timeout="$3" start since_change current previous=""
  start="$(date +%s)"
  since_change="${start}"
  info "Waiting up to ${timeout}s for NodePool ${nodepool} to stay unchanged for ${stable}s"
  while true; do
    current="$(nodeclaim_names "${nodepool}" | tr '\n' ' ')"
    if [[ "${current}" != "${previous}" ]] || ! nodepool_settled "${nodepool}"; then
      previous="${current}"
      since_change="$(date +%s)"
    elif (($(date +%s) - since_change >= stable)); then
      WAITED_SECONDS=$(($(date +%s) - start))
      info "NodePool ${nodepool} is stable after ${WAITED_SECONDS}s: ${current}"
      return 0
    fi
    if (($(date +%s) - start >= timeout)); then
      WAITED_SECONDS=$(($(date +%s) - start))
      warn "NodePool ${nodepool} did not settle within ${timeout}s"
      return 1
    fi
    sleep "${POLL_SECONDS}"
  done
}

ready_nodes_equal() {
  count_matches eq "$2" ready_node_count "$1" && nodeclaims_equal "$1" "$2"
}

pods_running() {
  count_matches eq "$2" running_pod_count "$1"
}

# Nodes that run the pods matching a label selector, one per line.
nodes_for_pods() {
  kubectl get pods -n "${TEST_NAMESPACE}" -l "$1" -o json \
    | jq -r '[.items[].spec.nodeName | select(. != null)] | unique | .[]'
}

node_label() {
  kubectl get node "$1" -o json | jq -r --arg key "$2" '.metadata.labels[$key] // ""'
}

# all_pods_on_label <pod selector> <node label key> <value>: true when every pod runs on a matching node.
all_pods_on_label() {
  local node
  [[ -n "$(nodes_for_pods "$1")" ]] || return 1
  while IFS= read -r node; do
    [[ "$(node_label "${node}" "$2")" == "$3" ]] || return 1
  done < <(nodes_for_pods "$1")
}

# label_summary <nodepool> <node label key>: for example "c7g.xlarge x2, m7g.large x1".
label_summary() {
  kubectl get nodes -l "karpenter.sh/nodepool=$1" -o json \
    | jq -r --arg key "$2" '[.items[].metadata.labels[$key]] | group_by(.) | map("\(.[0]) x\(length)") | join(", ")'
}

elapsed_since() {
  printf '%s\n' "$(($(date +%s) - $1))"
}

show_nodes() {
  kubectl get nodes -l "karpenter.sh/nodepool=$1" \
    -L node.kubernetes.io/instance-type,karpenter.sh/capacity-type,kubernetes.io/arch,topology.kubernetes.io/zone
}

show_nodeclaims() {
  kubectl get nodeclaims -l "karpenter.sh/nodepool=$1" -o wide
}

show_pods() {
  kubectl get pods -n "${TEST_NAMESPACE}" -l "$1" -o wide
}

# Print the Karpenter controller log entries since a UTC timestamp, optionally filtered by a pattern.
karpenter_logs_since() {
  local since="$1" pattern="${2:-.}"
  kubectl logs -n "${KARPENTER_NAMESPACE}" -l app.kubernetes.io/name=karpenter \
    --since-time="${since}" --tail=-1 --max-log-requests=4 2>/dev/null \
    | jq -R -r --arg pattern "${pattern}" '
        fromjson? | select(tostring | test($pattern)) |
        [.time, .level, .message,
         (.NodePool.name // empty | "nodepool=\(.)"),
         (.NodeClaim.name // empty | "nodeclaim=\(.)"),
         (.Node.name // empty | "node=\(.)"),
         (.reason // empty | "reason=\(.)"),
         (.decision // empty | "decision=\(.)"),
         (."instance-type" // empty | "instance-type=\(.)"),
         (.command // empty | "command=\(.)")] | join(" ")' \
    | sort
}

# Print the Kubernetes events emitted by Karpenter since a UTC timestamp.
karpenter_events_since() {
  local since="$1"
  kubectl get events -A -o json \
    | jq -r --arg since "${since}" '
        .items[]
        | select(.reportingComponent == "karpenter" or .source.component == "karpenter")
        | (.lastTimestamp // .eventTime // .metadata.creationTimestamp) as $time
        | select($time >= $since)
        | [$time, .involvedObject.kind, .involvedObject.name, .reason, .message] | join(" ")' \
    | sort
}

# check <description> <command...>: report PASS or FAIL without stopping the scenario.
check() {
  local description="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    log "PASS ${description}"
  else
    log "FAIL ${description}"
    CHECK_FAILURES=$((CHECK_FAILURES + 1))
  fi
}

# record <name> <value>: keep a measured value for the summary and docs/testing.md.
record() {
  RESULTS+=("$1=$2")
  log "RESULT $1=$2"
}

wait_for_nodepool_empty() {
  local nodepool="$1" timeout="${2:-900}"
  wait_until "${timeout}" "no NodeClaims left in NodePool ${nodepool}" nodeclaims_equal "${nodepool}" 0 \
    || warn "NodePool ${nodepool} still has NodeClaims. Check them with: kubectl get nodeclaims"
}

# sample_disruption <nodepool>: reads the number of disrupted nodes once and keeps the highest
# value in MAX_DISRUPTING. Returns API_ERROR after MAX_API_ERRORS failed readings in a row,
# because missed readings could hide concurrent disruptions.
sample_disruption() {
  local current
  if current="$(disrupting_node_count "$1")" && [[ "${current}" =~ ^[0-9]+$ ]]; then
    FAILED_READINGS=0
    if ((current > MAX_DISRUPTING)); then
      MAX_DISRUPTING="${current}"
      info "Nodes disrupted at the same time: ${current}"
    fi
    return 0
  fi
  FAILED_READINGS=$((FAILED_READINGS + 1))
  if ((FAILED_READINGS >= MAX_API_ERRORS)); then
    warn "Stopped watching NodePool $1: the Kubernetes API could not be read ${FAILED_READINGS} times in a row. Check the AWS session and cluster access."
    return "${API_ERROR}"
  fi
}

# watch_disruption <nodepool> <timeout seconds> <command...>
# Runs the command every POLL_SECONDS until it succeeds and stores the highest number of
# nodes that Karpenter disrupted at the same time in MAX_DISRUPTING.
watch_disruption() {
  local nodepool="$1" timeout="$2" start
  shift 2
  start="$(date +%s)"
  MAX_DISRUPTING=0
  FAILED_READINGS=0
  info "Watching disruptions in NodePool ${nodepool} for up to ${timeout}s"
  until "$@" >/dev/null 2>&1; do
    sample_disruption "${nodepool}" || return
    if (($(date +%s) - start >= timeout)); then
      WAITED_SECONDS=$(($(date +%s) - start))
      warn "Timed out after ${WAITED_SECONDS}s while watching NodePool ${nodepool}"
      return 1
    fi
    sleep "${POLL_SECONDS}"
  done
  WAITED_SECONDS=$(($(date +%s) - start))
  info "Done after ${WAITED_SECONDS}s, highest concurrent disruptions: ${MAX_DISRUPTING}"
}

# observe_disruption <nodepool> <seconds>: track concurrent disruptions for a fixed time.
observe_disruption() {
  local nodepool="$1" seconds="$2" end
  end=$(($(date +%s) + seconds))
  MAX_DISRUPTING=0
  FAILED_READINGS=0
  info "Observing disruptions in NodePool ${nodepool} for ${seconds}s"
  while (($(date +%s) < end)); do
    sample_disruption "${nodepool}" || return
    sleep "${POLL_SECONDS}"
  done
  info "Highest concurrent disruptions: ${MAX_DISRUPTING}"
}

print_summary() {
  local result
  section "Summary for ${SCENARIO_NAME}"
  log "Started: ${SCENARIO_STARTED_AT}"
  log "Finished: $(now_utc)"
  for result in "${RESULTS[@]}"; do
    log "  ${result}"
  done
  if ((CHECK_FAILURES > 0)); then
    log "Checks failed: ${CHECK_FAILURES}"
  else
    log "All checks passed"
  fi
}

run_cleanup() {
  if [[ "${KEEP_RESOURCES:-false}" == "true" ]]; then
    warn "KEEP_RESOURCES=true: the scenario resources stay in place. Remove them with: make test-cleanup SCENARIO=${SCENARIO_NAME}"
    return 0
  fi
  section "Cleanup"
  cleanup_scenario
}

on_exit() {
  local status=$?
  trap - EXIT
  run_cleanup || warn "Cleanup did not finish. Run: make test-cleanup SCENARIO=${SCENARIO_NAME}"
  exit "${status}"
}

scenario_main() {
  local action="${1:-run}"
  [[ -d "${RENDERED_DIR}/kubernetes" ]] || fail "Rendered manifests not found in ${RENDERED_DIR}. Run the scenario with make test."
  require_deployment
  use_cluster

  case "${action}" in
    run)
      SCENARIO_STARTED_AT="$(now_utc)"
      trap on_exit EXIT
      trap 'exit 130' INT TERM
      run_scenario
      print_summary
      ((CHECK_FAILURES == 0))
      ;;
    cleanup)
      section "Cleanup"
      cleanup_scenario
      ;;
    *)
      fail "Unknown action ${action}. Use run or cleanup."
      ;;
  esac
}
