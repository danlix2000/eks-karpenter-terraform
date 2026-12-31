#!/usr/bin/env bash
# Helpers for the guard tests. Each test runs in its own copy of the scripts with its own HOME, and with
# stubs for aws, kubectl, terraform and curl first on the PATH. The stubs log every call and replay
# prepared responses, so no test can reach AWS or a cluster. The test files, which define one test_
# function per case, use the variables below.
# shellcheck disable=SC2034

GUARDS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_ROOT="$(cd "${GUARDS_DIR}/../.." && pwd)"

# Account IDs and addresses that are reserved for documentation
readonly ACCOUNT="111122223333"
readonly OTHER_ACCOUNT="444455556666"
readonly REGION="us-east-1"
readonly OTHER_REGION="eu-west-1"
readonly CLUSTER="eks-karpenter-demo"
readonly OTHER_CLUSTER="other-cluster"
readonly DEPLOYMENT="${ACCOUNT}/${REGION}/${CLUSTER}"
readonly BUCKET="eks-karpenter-tfstate-${ACCOUNT}"
readonly STATE_KEY="eks-karpenter-terraform/${REGION}/${CLUSTER}/terraform.tfstate"
readonly LEGACY_KEY="eks-karpenter-terraform/terraform.tfstate"
readonly ENDPOINT="https://EXAMPLE.gr7.${REGION}.eks.amazonaws.com"

# Calls that change AWS resources, the Terraform state or cluster objects
readonly CHANGES='^(aws [a-z0-9-]+ (create|put|delete|terminate|start|stop|send|tag|untag|modify|run|attach|detach|remove|associate|disassociate|schedule|update-c)|terraform .* (apply|destroy|import|state (rm|mv|push))|kubectl \[[^]]*\] (apply|create|delete|patch|scale|replace|label|annotate|drain|cordon))'

OUTPUT=""
STATUS=0

# respond <service> <operation> <JSON>
respond() {
  rm -f "${STUB_DATA}/aws/$1.$2.err"
  printf '%s\n' "$3" >"${STUB_DATA}/aws/$1.$2.out"
}

# respond_error <service> <operation> <error code>: fail in the format of the AWS CLI.
respond_error() {
  printf 'aws: [ERROR]: An error occurred (%s) when calling the operation: example message\n' "$3" \
    >"${STUB_DATA}/aws/$1.$2.err"
}

respond_network_error() {
  printf 'aws: [ERROR]: Could not connect to the endpoint URL: "https://example.com/"\n' >"${STUB_DATA}/aws/$1.$2.err"
}

# after <aws|kubectl> <call> <commands>: run commands in the stub after a call, for example to change
# the next response.
after() {
  printf '%s\n' "$3" >"${STUB_DATA}/$1/${2// /.}.then"
}

# objects <kubectl resource> [name...]: prepare the list that kubectl returns for a resource.
objects() {
  local resource="$1"
  shift
  jq -n '{items: [$ARGS.positional[] | {metadata: {name: .}}]}' --args "$@" >"${STUB_DATA}/kubectl/get.${resource}.out"
}

# instances <id...>: the EC2 answer for instances that Karpenter launched.
instances() {
  jq -n '{Reservations: [{Instances: [$ARGS.positional[] | {InstanceId: ., InstanceType: "c7g.large",
    State: {Name: "running"}, Tags: [{Key: "karpenter.sh/nodepool", Value: "general"}]}]}]}' --args "$@"
}

cluster_json() {
  jq -n --arg arn "${1:-arn:aws:eks:${REGION}:${ACCOUNT}:cluster/${CLUSTER}}" --arg project "${2:-eks-karpenter-terraform}" \
    --arg name "${CLUSTER}" --arg endpoint "${ENDPOINT}" '{cluster: {
      name: $name, arn: $arn, status: "ACTIVE", endpoint: $endpoint,
      resourcesVpcConfig: {publicAccessCidrs: ["192.0.2.10/32"]},
      tags: {Project: $project, Cluster: $name, ManagedBy: "terraform"}}}'
}

# state_json [cluster] [region] [account]: a state that tracks a cluster and an IAM role.
state_json() {
  jq -n --arg cluster "${1:-${CLUSTER}}" --arg region "${2:-${REGION}}" --arg account "${3:-${ACCOUNT}}" '
    {Project: "eks-karpenter-terraform", Cluster: $cluster, ManagedBy: "terraform"} as $tags
    | {version: 4, serial: 7, lineage: "example", resources: [
        {mode: "data", type: "aws_partition", name: "current", instances: [{attributes: {partition: "aws"}}]},
        {mode: "managed", type: "aws_eks_cluster", name: "this", instances: [{attributes: {
          arn: "arn:aws:eks:\($region):\($account):cluster/\($cluster)", tags_all: $tags}}]},
        {mode: "managed", type: "aws_iam_role", name: "node", instances: [{attributes: {
          arn: "arn:aws:iam::\($account):role/\($cluster)-node", tags_all: $tags}}]},
        {mode: "managed", type: "aws_iam_role_policy_attachment", name: "node", instances: [{attributes: {
          policy_arn: "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"}}]}]}'
}

empty_state_json() {
  jq -n '{version: 4, serial: 9, lineage: "example", resources: []}'
}

# plan_json <JSON list of actions>: a saved plan of this deployment with one resource change.
plan_json() {
  jq -n --arg account "${ACCOUNT}" --arg region "${REGION}" --arg cluster "${CLUSTER}" --argjson actions "$1" '{
    variables: {aws_account_id: {value: $account}, region: {value: $region}, cluster_name: {value: $cluster}},
    resource_changes: [{address: "module.vpc.aws_vpc.this[0]", type: "aws_vpc", change: {actions: $actions}}]}' \
    >"${STUB_DATA}/plan.json"
}

# store_object <key>: put the standard input into the stubbed state bucket.
store_object() {
  mkdir -p "$(dirname "${STUB_DATA}/objects/$1")"
  cat >"${STUB_DATA}/objects/$1"
}

# initialised_for <bucket> <key>: the record that terraform init keeps of the selected backend.
initialised_for() {
  mkdir -p terraform/.terraform
  jq -n --arg bucket "$1" --arg key "$2" '{backend: {type: "s3", config: {bucket: $bucket, key: $key}}}' \
    >terraform/.terraform/terraform.tfstate
}

# backend_file <bucket> <key>: the file that make bootstrap writes.
backend_file() {
  cat >terraform/backend.hcl <<CONFIG
# Generated by scripts/bootstrap-state.sh. Not committed because it contains the AWS account ID.
bucket              = "$1"
key                 = "$2"
region              = "${REGION}"
allowed_account_ids = ["${ACCOUNT}"]
CONFIG
}

# cluster_is_gone: EKS confirms that the cluster does not exist.
cluster_is_gone() {
  respond_error eks describe-cluster ResourceNotFoundException
}

# nothing_remains: every other query of the cleanup check finds nothing.
nothing_remains() {
  respond ec2 describe-instances '{"Reservations": []}'
  respond ec2 describe-launch-templates '{"LaunchTemplates": []}'
  respond ec2 describe-volumes '{"Volumes": []}'
  respond ec2 describe-network-interfaces '{"NetworkInterfaces": []}'
  respond ec2 describe-security-groups '{"SecurityGroups": []}'
  respond ec2 describe-vpcs '{"Vpcs": []}'
  respond ec2 describe-nat-gateways '{"NatGateways": []}'
  respond ec2 describe-addresses '{"Addresses": []}'
  respond resourcegroupstaggingapi get-resources '{"ResourceTagMappingList": []}'
  respond_error sqs get-queue-url AWS.SimpleQueueService.NonExistentQueue
  respond events list-rule-names-by-target '{"RuleNames": []}'
  respond logs describe-log-groups '{"logGroups": []}'
  respond iam list-roles '[]'
  respond iam list-policies '[]'
  respond iam list-instance-profiles '{"InstanceProfiles": []}'
  respond fis list-experiment-templates '{"experimentTemplates": []}'
  respond_error kms describe-key NotFoundException
}

# enter_sandbox <directory>: use the stubs and files of a sandbox, and drop every setting of the person
# or runner that starts the tests.
enter_sandbox() {
  local name
  while IFS= read -r name; do
    unset "${name}"
  done < <(compgen -e | grep -E '^(AWS_|TF_|KUBE|HELM_|MAKE|MFLAGS$|CLUSTER_NAME$|CONFIRM$|SCENARIO$|KEEP_RESOURCES$)' || true)
  export SANDBOX="$1"
  export STUB_DATA="${SANDBOX}/stub-data" HOME="${SANDBOX}/home" TMPDIR="${SANDBOX}/tmp" PATH="${GUARDS_DIR}/stubs:${PATH}"
  cd "${SANDBOX}/repo" || exit 1
}

# prepare_template <directory>: a sandbox with a healthy deployment whose cluster exists. Every test
# starts from a copy of it and changes single files and responses.
prepare_template() {
  mkdir -p "$1/repo/terraform" "$1/repo/tests" "$1/stub-data/aws" "$1/stub-data/kubectl" "$1/stub-data/objects" \
    "$1/home/.kube" "$1/tmp"
  enter_sandbox "$1"
  cp -R "${SOURCE_ROOT}/scripts" "${SOURCE_ROOT}/kubernetes" "${SOURCE_ROOT}/Makefile" "${SOURCE_ROOT}/config.env.example" .
  cp -R "${SOURCE_ROOT}/tests/scenarios" "${SOURCE_ROOT}/tests/lib.sh" tests/
  ./scripts/render-manifests.sh --offline >/dev/null
  : >"${STUB_DATA}/calls.log"

  cat >config.env <<CONFIG
AWS_ACCOUNT_ID=${ACCOUNT}
AWS_PROFILE=example
AWS_REGION=${REGION}
CLUSTER_NAME=${CLUSTER}
CONFIG
  # The default kubeconfig of the workstation selects a cluster of another project
  printf 'apiVersion: v1\nkind: Config\ncurrent-context: %s\n' "${OTHER_CLUSTER}" >"${HOME}/.kube/config"
  cp "${HOME}/.kube/config" "${SANDBOX}/original-kubeconfig"

  backend_file "${BUCKET}" "${STATE_KEY}"
  initialised_for "${BUCKET}" "${STATE_KEY}"
  state_json >"${STUB_DATA}/state.json"
  state_json | store_object "${STATE_KEY}"
  plan_json '["delete"]'
  jq -n --arg account "${ACCOUNT}" --arg region "${REGION}" --arg cluster "${CLUSTER}" '{
    cluster_name: {value: $cluster}, region: {value: $region},
    karpenter_controller_role_arn: {value: "arn:aws:iam::\($account):role/\($cluster)-karpenter-controller"},
    karpenter_node_role_name: {value: "\($cluster)-karpenter-node"},
    fis_spot_interruption_template_id: {value: "EXT00000000000000"}}' >"${STUB_DATA}/outputs.json"
  printf '%s\n' "${ENDPOINT}" >"${STUB_DATA}/kubeconfig-server"

  respond sts get-caller-identity "{\"Account\": \"${ACCOUNT}\", \"Arn\": \"arn:aws:iam::${ACCOUNT}:user/example\"}"
  respond eks describe-cluster "$(cluster_json)"
  respond ec2 describe-instances '{"Reservations": []}'
  respond s3api head-bucket '{}'
  respond s3api get-bucket-tagging '{"TagSet": [{"Key": "Project", "Value": "eks-karpenter-terraform"},
    {"Key": "ManagedBy", "Value": "scripts/bootstrap-state.sh"}]}'
  respond s3api get-bucket-location '{"LocationConstraint": null}'
  objects services
  objects nodepools general
  objects nodeclaims
  objects ec2nodeclasses default
}

# run <command...>: run a command without a terminal and keep its status and output. The time limit ends
# a command that waits for something that the stubs never report.
run() {
  STATUS=0
  OUTPUT="$(timeout 120 "$@" 2>&1 </dev/null)" || STATUS=$?
}

problem() {
  printf '      %s\n' "$1"
  printf '%s\n' "${OUTPUT}" | tail -n 12 | sed 's/^/      | /'
  exit 1
}

expect_status() {
  [[ "${STATUS}" == "$1" ]] || problem "expected exit status $1, got ${STATUS}"
}

expect_output() {
  [[ "${OUTPUT}" == *"$1"* ]] || problem "expected this text in the output: $1"
}

refute_output() {
  [[ "${OUTPUT}" != *"$1"* ]] || problem "this text must not be in the output: $1"
}

expect_call() {
  grep -qE -- "$1" "${STUB_DATA}/calls.log" || problem "expected a call that matches: $1"
}

refute_call() {
  local call
  call="$(grep -m 1 -E -- "$1" "${STUB_DATA}/calls.log" || true)"
  [[ -z "${call}" ]] || problem "unexpected call: ${call}"
}

# expect_order <pattern...>: the first call that matches each pattern comes after the one before it.
expect_order() {
  local pattern line previous=0
  for pattern in "$@"; do
    line="$(grep -n -m 1 -E -- "${pattern}" "${STUB_DATA}/calls.log" | cut -d: -f1)"
    [[ -n "${line}" ]] || problem "expected a call that matches: ${pattern}"
    ((line > previous)) || problem "this call came too early: ${pattern}"
    previous="${line}"
  done
}

# expect_isolated: every kubectl call named the project kubeconfig and context, no Terraform run
# inherited cluster settings, and the default kubeconfig is untouched.
expect_isolated() {
  local calls
  refute_call '^unscoped'
  refute_call '^terraform inherited'
  calls="$(grep '^kubectl ' "${STUB_DATA}/calls.log" | grep -vF "kubectl [repo/.kube/${CLUSTER}.config ${CLUSTER}] " || true)"
  [[ -z "${calls}" ]] || problem "a kubectl call used another kubeconfig or context: ${calls}"
  cmp -s "${HOME}/.kube/config" "${SANDBOX}/original-kubeconfig" || problem "the default kubeconfig was changed"
}

expect_no_changes() {
  refute_call "${CHANGES}"
  expect_isolated
}

# expect_refused <message> <command...>: the command must stop with the message and change nothing.
expect_refused() {
  local message="$1"
  shift
  run "$@"
  [[ "${STATUS}" != 0 ]] || problem "this command must fail: $*"
  expect_output "${message}"
  expect_no_changes
}
