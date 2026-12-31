#!/usr/bin/env bash
# make destroy changes nothing until every check has succeeded and the preview is confirmed. A failed
# AWS or Kubernetes call is never taken for a missing resource.

readonly CONFIRMED_DESTROY=(./scripts/destroy.sh --confirm "${DEPLOYMENT}")

test_aws_failures_are_not_missing_resources() {
  local entry
  for entry in "AccessDeniedException|Access denied" "ExpiredTokenException|Missing or expired credentials" \
    "UnrecognizedClientException|Missing or expired credentials" "ThrottlingException|Network or AWS API failure" \
    "InternalFailure|Network or AWS API failure" "SomethingNewException|Unexpected AWS response"; do
    respond_error eks describe-cluster "${entry%%|*}"
    expect_refused "${entry#*|}" "${CONFIRMED_DESTROY[@]}"
  done
  respond_network_error eks describe-cluster
  expect_refused "Network or AWS API failure" "${CONFIRMED_DESTROY[@]}"
  respond eks describe-cluster ''
  expect_refused "Unexpected AWS response" "${CONFIRMED_DESTROY[@]}"
}

test_instances_cannot_be_listed() {
  respond_error ec2 describe-instances UnauthorizedOperation
  expect_refused "Access denied" "${CONFIRMED_DESTROY[@]}"
  respond ec2 describe-instances 'not JSON'
  expect_refused "Unexpected AWS response" "${CONFIRMED_DESTROY[@]}"
}

test_kubernetes_api_cannot_be_read() {
  local resource
  for resource in services crd nodepools nodeclaims ec2nodeclasses; do
    printf 'Unable to connect to the server\n' >"${STUB_DATA}/kubectl/get.${resource}.err"
    expect_refused "then run make destroy again" "${CONFIRMED_DESTROY[@]}"
    rm "${STUB_DATA}/kubectl/get.${resource}.err"
  done
}

test_preview_changes_nothing() {
  objects nodeclaims general-abcde
  respond ec2 describe-instances "$(instances i-00000000000000001)"
  run make destroy-preview
  expect_status 0
  expect_no_changes
  expect_output "Deployment:  ${DEPLOYMENT}"
  expect_output "NodeClaims:      general-abcde"
  expect_output "i-00000000000000001 c7g.large general"
  expect_output "1 x aws_vpc"
  expect_output "Nothing was changed"
}

test_needs_a_matching_confirmation() {
  expect_refused "The confirmation did not match" make destroy
  expect_refused "does not match the deployment ${DEPLOYMENT}" ./scripts/destroy.sh --confirm "${ACCOUNT}/${REGION}/${OTHER_CLUSTER}"
  expect_refused "does not match the deployment ${DEPLOYMENT}" ./scripts/destroy.sh --confirm "${CLUSTER}"
  expect_refused "Usage" ./scripts/destroy.sh --yes
}

test_order_of_a_complete_destroy() {
  nothing_remains
  # shellcheck disable=SC2016
  printf '%s\n' 'cp "${STUB_DATA}/gone" "${STUB_DATA}/aws/eks.describe-cluster.err"' >"${STUB_DATA}/terraform-apply.then"
  printf 'aws: [ERROR]: An error occurred (ResourceNotFoundException)\n' >"${STUB_DATA}/gone"
  run "${CONFIRMED_DESTROY[@]}"
  expect_status 0
  expect_order '^kubectl .* delete namespace karpenter-tests' '^kubectl .* delete nodeoverlays' \
    '^kubectl .* delete nodepools' '^kubectl .* delete ec2nodeclasses' '^terraform .* apply .*tfplan.destroy$'
  expect_output "Cleanup check finished: 0 with leftovers, 0 not verified"
  expect_isolated
  [[ ! -e ".kube/${CLUSTER}.config" ]] || problem "the project kubeconfig remains"
  [[ ! -e terraform/tfplan.destroy ]] || problem "the destroy plan remains"
}

test_stops_when_nodeclaims_become_unreadable() {
  # shellcheck disable=SC2016
  after kubectl "delete nodepools" 'printf "Unauthorized\n" >"${STUB_DATA}/kubectl/get.nodeclaims.err"'
  run "${CONFIRMED_DESTROY[@]}"
  expect_status 1
  expect_output "Cannot list NodeClaims"
  refute_call '^terraform .* apply'
  refute_call '^kubectl .* delete ec2nodeclasses'
}

test_stops_when_instances_remain_without_nodeclaims() {
  instances i-00000000000000001 >"${STUB_DATA}/remaining"
  # shellcheck disable=SC2016
  after kubectl "delete ec2nodeclasses" 'cp "${STUB_DATA}/remaining" "${STUB_DATA}/aws/ec2.describe-instances.out"'
  run "${CONFIRMED_DESTROY[@]}"
  expect_status 1
  expect_output "Karpenter instances still run although no NodeClaims remain: i-00000000000000001"
  refute_call '^terraform .* apply'
}

test_orphan_instances_without_a_cluster() {
  cluster_is_gone
  respond ec2 describe-instances "$(instances i-00000000000000001)"
  expect_refused "Karpenter instances above still run" "${CONFIRMED_DESTROY[@]}"
}

test_load_balancer_services_come_first() {
  printf '{"items": [{"metadata": {"namespace": "default", "name": "web"}, "spec": {"type": "LoadBalancer"}}]}\n' \
    >"${STUB_DATA}/kubectl/get.services.out"
  expect_refused "Services of type LoadBalancer first, so that AWS removes their load balancers: default/web" "${CONFIRMED_DESTROY[@]}"
}

test_cluster_that_changes_state() {
  respond eks describe-cluster "$(cluster_json | jq '.cluster.status = "DELETING"')"
  expect_refused "is DELETING" "${CONFIRMED_DESTROY[@]}"
}

test_destroy_plan_with_other_changes() {
  plan_json '["delete", "create"]'
  expect_refused "contains changes other than deletions" "${CONFIRMED_DESTROY[@]}"
}

test_helm_releases_without_a_cluster() {
  cluster_is_gone
  state_json | jq '.resources += [{mode: "managed", type: "helm_release", name: "karpenter", instances: [{attributes: {}}]}]' \
    >"${STUB_DATA}/state.json"
  expect_refused "still lists its Helm releases" "${CONFIRMED_DESTROY[@]}"
}

test_continues_a_partial_destroy() {
  cluster_is_gone
  nothing_remains
  state_json | jq 'del(.resources[] | select(.type == "aws_eks_cluster"))' >"${STUB_DATA}/state.json"
  run "${CONFIRMED_DESTROY[@]}"
  expect_status 0
  expect_call '^terraform .* apply .*tfplan.destroy$'
  refute_call '^kubectl '
}

test_nothing_to_destroy() {
  cluster_is_gone
  nothing_remains
  empty_state_json >"${STUB_DATA}/state.json"
  run "${CONFIRMED_DESTROY[@]}"
  expect_status 0
  expect_output "Nothing to destroy"
  expect_output "Cleanup check finished: 0 with leftovers, 0 not verified"
  expect_no_changes
}
