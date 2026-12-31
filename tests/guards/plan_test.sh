#!/usr/bin/env bash
# A saved plan is applied only when it is unchanged, was made for this deployment and, if it deletes
# resources, is confirmed.

plan_and_save() {
  plan_json "$1"
  run ./scripts/plan.sh
  expect_status 0
  : >"${STUB_DATA}/calls.log"
}

test_plan_names_the_deployment() {
  run ./scripts/plan.sh
  expect_status 0
  expect_call "terraform .* plan .*-var=aws_account_id=${ACCOUNT} -var=region=${REGION} -var=cluster_name=${CLUSTER} .*192.0.2.10/32"
  expect_no_changes
}

# helm_releases_are_tracked: the state also lists the Karpenter release.
helm_releases_are_tracked() {
  state_json | jq '.resources += [{mode: "managed", type: "helm_release", name: "karpenter", instances: [{attributes: {}}]}]' \
    >"${STUB_DATA}/state.json"
}

test_plan_checks_access_to_the_helm_releases() {
  helm_releases_are_tracked
  run ./scripts/plan.sh
  expect_status 0
  expect_order '^kubectl .* get secrets -n kube-system -l owner=helm' '^terraform .* plan '
  refute_call '^terraform .* -target'
  expect_no_changes
}

test_plan_stops_when_the_helm_releases_cannot_be_read() {
  helm_releases_are_tracked
  printf 'Unable to connect to the server\n' >"${STUB_DATA}/kubectl/get.secrets.err"
  expect_refused "Cannot read the Helm releases" ./scripts/plan.sh
  refute_call '^terraform .* plan '
}

test_plan_from_a_new_address_updates_only_the_cluster() {
  helm_releases_are_tracked
  respond eks describe-cluster "$(cluster_json | jq '.cluster.resourcesVpcConfig.publicAccessCidrs = ["198.51.100.7/32"]')"
  run ./scripts/plan.sh
  expect_status 0
  expect_output "This plan only updates the allowed address"
  expect_call '^terraform .* plan .*-target=module\.eks\.aws_eks_cluster\.this\[0\] .*192.0.2.10/32'
  refute_call '^kubectl '
  expect_no_changes
}

test_apply_without_a_plan() {
  expect_refused "No saved plan" ./scripts/apply.sh
}

test_apply_a_plan_without_a_record() {
  plan_and_save '["create"]'
  rm terraform/tfplan.record
  expect_refused "was not made for ${DEPLOYMENT}" ./scripts/apply.sh
}

test_apply_a_changed_plan() {
  plan_and_save '["create"]'
  printf 'changed\n' >>terraform/tfplan
  expect_refused "it has changed since" ./scripts/apply.sh
}

test_apply_a_plan_of_another_deployment() {
  plan_and_save '["create"]'
  sed -i "s|${DEPLOYMENT}|${ACCOUNT}/${OTHER_REGION}/${CLUSTER}|" terraform/tfplan.record
  expect_refused "was not made for ${DEPLOYMENT}" ./scripts/apply.sh
}

test_apply_a_plan_with_other_variables() {
  local variable
  plan_and_save '["create"]'
  for variable in aws_account_id region cluster_name; do
    plan_json '["create"]'
    jq --arg name "${variable}" '.variables[$name].value = "other"' "${STUB_DATA}/plan.json" >"${STUB_DATA}/plan.new"
    mv "${STUB_DATA}/plan.new" "${STUB_DATA}/plan.json"
    expect_refused "variables of the saved plan do not match" ./scripts/apply.sh
  done
}

test_apply_with_expired_credentials() {
  plan_and_save '["create"]'
  respond_error sts get-caller-identity ExpiredToken
  expect_refused "Missing or expired credentials" ./scripts/apply.sh
  [[ -f terraform/tfplan ]] || problem "the saved plan was removed"
}

test_apply_deletions_need_a_confirmation() {
  plan_and_save '["delete", "create"]'
  expect_refused "The confirmation did not match" ./scripts/apply.sh
  expect_output "module.vpc.aws_vpc.this[0]"
  expect_refused "does not match the deployment" ./scripts/apply.sh --confirm "${OTHER_ACCOUNT}/${REGION}/${CLUSTER}"
  run make apply "CONFIRM=${DEPLOYMENT}"
  expect_status 0
  expect_call '^terraform .* apply .*/tfplan$'
}

test_apply_uses_a_plan_once() {
  plan_and_save '["create"]'
  run ./scripts/apply.sh
  expect_status 0
  expect_call '^terraform .* apply .*/tfplan$'
  run ./scripts/apply.sh
  expect_status 1
  expect_output "No saved plan"
}
