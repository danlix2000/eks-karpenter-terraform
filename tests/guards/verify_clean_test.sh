#!/usr/bin/env bash
# make verify-clean reports an account as clean only when every query succeeded, and only looks at
# resources of this deployment.

deployment_is_gone() {
  cluster_is_gone
  nothing_remains
}

test_clean_deployment() {
  deployment_is_gone
  run make verify-clean
  expect_status 0
  expect_output "0 with leftovers, 0 not verified, 0 warnings"
  expect_no_changes
}

test_leftovers() {
  deployment_is_gone
  respond ec2 describe-instances "$(instances i-00000000000000001)"
  respond ec2 describe-vpcs '{"Vpcs": [{"VpcId": "vpc-00000000000000001"}]}'
  run ./scripts/verify-clean.sh
  expect_status 1
  expect_output "i-00000000000000001 (running)"
  expect_output "vpc-00000000000000001"
  expect_output "2 with leftovers, 0 not verified"
}

test_failed_queries_are_not_clean() {
  local response name
  deployment_is_gone
  for response in "${STUB_DATA}"/aws/*.*; do
    name="$(basename "${response}")"
    name="${name%.*}"
    [[ "${name}" == sts.* ]] || respond_error "${name%%.*}" "${name#*.}" AccessDenied
  done
  run ./scripts/verify-clean.sh
  expect_status 2
  refute_output "  ok "
  expect_output "0 with leftovers, 19 not verified"
}

test_failed_follow_up_queries_are_not_clean() {
  deployment_is_gone
  respond iam list-roles "[\"${CLUSTER}-fis\"]"
  respond iam list-policies "[\"arn:aws:iam::${ACCOUNT}:policy/${CLUSTER}-example\"]"
  respond resourcegroupstaggingapi get-resources "{\"ResourceTagMappingList\": [
    {\"ResourceARN\": \"arn:aws:elasticloadbalancing:${REGION}:${ACCOUNT}:loadbalancer/net/example/0000000000000001\"}]}"
  respond_error iam list-role-tags AccessDenied
  respond_error iam list-policy-tags AccessDenied
  respond_error elbv2 describe-load-balancers AccessDenied
  respond_error kms describe-key AccessDeniedException
  run ./scripts/verify-clean.sh
  expect_status 2
  expect_output "4 not verified"
}

test_empty_answers_are_not_clean() {
  deployment_is_gone
  respond ec2 describe-vpcs ''
  run ./scripts/verify-clean.sh
  expect_status 2
  expect_output "ERR   VPCs"
}

test_resources_of_other_projects() {
  deployment_is_gone
  respond iam list-roles "[\"${CLUSTER}-fis\"]"
  respond iam list-role-tags '{"Tags": [{"Key": "Project", "Value": "another-project"}, {"Key": "Cluster", "Value": "eks-karpenter-demo"}]}'
  respond fis list-experiment-templates '{"experimentTemplates": [{"id": "EXT1", "tags": {"Cluster": "other-cluster"}}]}'
  respond logs describe-log-groups "{\"logGroups\": [{\"logGroupName\": \"/aws/vpc-flow-log/${CLUSTER}-two\"}]}"
  run ./scripts/verify-clean.sh
  expect_status 0
  refute_output "LEFT"
}

# Only IAM and FIS have no filter in their list calls. Every other query names the deployment.
test_queries_are_limited_to_the_deployment() {
  local calls
  deployment_is_gone
  run ./scripts/verify-clean.sh
  expect_status 0
  calls="$(grep '^aws ' "${STUB_DATA}/calls.log" | grep -v "${CLUSTER}" | grep -vE '^aws (sts get-caller-identity|fis list-experiment-templates)$' || true)"
  [[ -z "${calls}" ]] || problem "queries that do not name the deployment: ${calls}"
  refute_call '^aws elb'
}
