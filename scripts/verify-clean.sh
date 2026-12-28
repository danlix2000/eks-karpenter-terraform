#!/usr/bin/env bash
# Read-only check that no resources of the environment remain after a destroy.
# The S3 state bucket is kept on purpose and is not checked.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly CLUSTER_TAG="kubernetes.io/cluster/${CLUSTER_NAME}"
readonly QUEUE_NAME="${CLUSTER_NAME}-karpenter"
# EC2 resources carry at least one of these: the Kubernetes cluster tag, the project tag from the
# provider default_tags, or the tag that EKS adds to the node group volumes.
readonly EC2_FILTERS=(
  "Name=tag-key,Values=${CLUSTER_TAG}"
  "Name=tag:Cluster,Values=${CLUSTER_NAME}"
  "Name=tag:eks:cluster-name,Values=${CLUSTER_NAME}"
)

failures=0
warnings=0

# expect_none <description> <command printing one line per remaining resource>
# Any error output fails the check, so that an expired session or a missing permission is never
# reported as a clean result.
expect_none() {
  local description="$1" found errors
  shift
  errors="$(mktemp)"
  if ! found="$("$@" 2>"${errors}")" || [[ -s "${errors}" ]]; then
    log "  FAIL  ${description}: check failed: $(tr '\n' ' ' <"${errors}")"
    failures=$((failures + 1))
  elif [[ -z "${found//[[:space:]]/}" ]]; then
    log "  ok    ${description}"
  else
    log "  FAIL  ${description}:"
    indent <<<"${found}"
    failures=$((failures + 1))
  fi
  rm -f "${errors}"
}

indent() {
  local line
  while IFS= read -r line; do
    printf '          %s\n' "${line}"
  done
}

text_lines() {
  tr '\t' '\n' | sed '/^\s*$/d; /^None$/d'
}

# allow_not_found <error code> <command...>: prints the command output. The given "not found" error
# code means that the resource is gone. Any other error fails the check.
allow_not_found() {
  local code="$1" output
  shift
  if output="$("$@" 2>&1)"; then
    printf '%s\n' "${output}"
  elif [[ "${output}" != *"${code}"* ]]; then
    printf '%s\n' "${output}" >&2
    return 1
  fi
}

eks_cluster() {
  allow_not_found ResourceNotFoundException \
    aws eks describe-cluster --name "${CLUSTER_NAME}" --query cluster.arn --output text
}

ec2_instances() {
  local filter
  for filter in "${EC2_FILTERS[@]}"; do
    aws ec2 describe-instances --filters "${filter}" \
      "Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped" \
      --query 'Reservations[].Instances[].InstanceId' --output text
  done | text_lines | sort -u
}

ec2_by_tags() {
  local command="$1" query="$2" filter
  for filter in "${EC2_FILTERS[@]}"; do
    aws ec2 "${command}" --filters "${filter}" --query "${query}" --output text
  done | text_lines | sort -u
}

launch_templates() {
  ec2_by_tags describe-launch-templates 'LaunchTemplates[].LaunchTemplateName'
}

ebs_volumes() {
  ec2_by_tags describe-volumes 'Volumes[].VolumeId'
}

security_groups() {
  ec2_by_tags describe-security-groups 'SecurityGroups[].GroupId'
}

network_interfaces() {
  {
    aws ec2 describe-network-interfaces --filters "Name=tag:cluster.k8s.amazonaws.com/name,Values=${CLUSTER_NAME}" \
      --query 'NetworkInterfaces[].NetworkInterfaceId' --output text
    ec2_by_tags describe-network-interfaces 'NetworkInterfaces[].NetworkInterfaceId'
  } | text_lines | sort -u
}

vpcs() {
  aws ec2 describe-vpcs --filters "Name=tag:Cluster,Values=${CLUSTER_NAME}" --query 'Vpcs[].VpcId' --output text | text_lines
}

nat_gateways() {
  aws ec2 describe-nat-gateways --filter "Name=tag:Cluster,Values=${CLUSTER_NAME}" "Name=state,Values=pending,available" \
    --query 'NatGateways[].NatGatewayId' --output text | text_lines
}

elastic_ips() {
  aws ec2 describe-addresses --filters "Name=tag:Cluster,Values=${CLUSTER_NAME}" \
    --query 'Addresses[].AllocationId' --output text | text_lines
}

load_balancers() {
  local arns arn_batch
  arns="$(aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerArn' --output text | text_lines)"
  if [[ -n "${arns}" ]]; then
    while IFS= read -r arn_batch; do
      # shellcheck disable=SC2086
      aws elbv2 describe-tags --resource-arns ${arn_batch} --output json \
        | jq -r --arg tag "${CLUSTER_TAG}" --arg cluster "${CLUSTER_NAME}" \
          '.TagDescriptions[] | select(any(.Tags[]; .Key == $tag or (.Key == "Cluster" and .Value == $cluster))) | .ResourceArn'
    done < <(xargs -n 20 <<<"${arns}")
  fi
  aws elb describe-load-balancers --query 'LoadBalancerDescriptions[].LoadBalancerName' --output text | text_lines \
    | while IFS= read -r name; do
      aws elb describe-tags --load-balancer-names "${name}" --output json \
        | jq -r --arg tag "${CLUSTER_TAG}" '.TagDescriptions[] | select(any(.Tags[]; .Key == $tag)) | .LoadBalancerName'
    done
}

sqs_queue() {
  allow_not_found NonExistentQueue \
    aws sqs get-queue-url --queue-name "${QUEUE_NAME}" --query QueueUrl --output text
}

eventbridge_rules() {
  local targets
  aws events list-rules --name-prefix Karpenter --query 'Rules[].Name' --output text | text_lines \
    | while IFS= read -r rule; do
      targets="$(aws events list-targets-by-rule --rule "${rule}" --query 'Targets[].Arn' --output text | text_lines)"
      if grep -q ":${QUEUE_NAME}$" <<<"${targets}"; then
        echo "${rule}"
      fi
    done
}

log_groups() {
  local prefix
  for prefix in "/aws/eks/${CLUSTER_NAME}/" "/aws/vpc-flow-log/${CLUSTER_NAME}"; do
    aws logs describe-log-groups --log-group-name-prefix "${prefix}" --query 'logGroups[].logGroupName' --output text
  done | text_lines
}

iam_roles() {
  aws iam list-roles --query "Roles[?contains(RoleName, '${CLUSTER_NAME}')].RoleName" --output text | text_lines
}

iam_policies() {
  aws iam list-policies --scope Local --query "Policies[?contains(PolicyName, '${CLUSTER_NAME}')].PolicyName" \
    --output text | text_lines
}

instance_profiles() {
  aws iam list-instance-profiles \
    --query "InstanceProfiles[?contains(InstanceProfileName, '${CLUSTER_NAME}')].InstanceProfileName" \
    --output text | text_lines
}

fis_templates() {
  aws fis list-experiment-templates --output json \
    | jq -r --arg cluster "${CLUSTER_NAME}" '.experimentTemplates[] | select(.tags.Cluster == $cluster) | .id'
}

kms_keys() {
  local arn state
  aws resourcegroupstaggingapi get-resources --resource-type-filters kms:key \
    --tag-filters "Key=Cluster,Values=${CLUSTER_NAME}" --query 'ResourceTagMappingList[].ResourceARN' --output text \
    | text_lines | while IFS= read -r arn; do
      state="$(aws kms describe-key --key-id "${arn}" --query KeyMetadata.KeyState --output text 2>/dev/null || echo Unknown)"
      if [[ "${state}" != "PendingDeletion" ]]; then
        echo "${arn} (${state})"
      fi
    done
  aws kms list-aliases --query "Aliases[?AliasName=='alias/eks/${CLUSTER_NAME}'].AliasName" --output text | text_lines
}

tagged_resources() {
  aws resourcegroupstaggingapi get-resources --tag-filters "Key=Cluster,Values=${CLUSTER_NAME}" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text | text_lines | { grep -v ':kms:' || true; }
}

main() {
  local tagged errors
  require_tools aws jq
  check_credential_env
  log "Account identity: $(check_aws_identity)"
  log "Checking for leftover resources of ${CLUSTER_NAME} in ${AWS_REGION}"

  expect_none "EKS cluster" eks_cluster
  expect_none "EC2 instances" ec2_instances
  expect_none "Launch templates" launch_templates
  expect_none "EBS volumes" ebs_volumes
  expect_none "Network interfaces" network_interfaces
  expect_none "Security groups" security_groups
  expect_none "VPCs" vpcs
  expect_none "NAT gateways" nat_gateways
  expect_none "Elastic IPs" elastic_ips
  expect_none "Load balancers" load_balancers
  expect_none "SQS interruption queue" sqs_queue
  expect_none "EventBridge rules targeting the queue" eventbridge_rules
  expect_none "CloudWatch log groups" log_groups
  expect_none "IAM roles" iam_roles
  expect_none "IAM customer managed policies" iam_policies
  expect_none "IAM instance profiles" instance_profiles
  expect_none "FIS experiment templates" fis_templates
  expect_none "KMS keys not scheduled for deletion" kms_keys

  errors="$(mktemp)"
  if ! tagged="$(tagged_resources 2>"${errors}")" || [[ -s "${errors}" ]]; then
    log "  FAIL  Tagging API: check failed: $(tr '\n' ' ' <"${errors}")"
    failures=$((failures + 1))
  elif [[ -n "${tagged}" ]]; then
    log "  WARN  The tagging API still lists these resources. It can keep listing deleted resources for hours:"
    indent <<<"${tagged}"
    warnings=$((warnings + 1))
  else
    log "  ok    No other tagged resources reported by the tagging API"
  fi
  rm -f "${errors}"

  log "  info  The S3 state bucket is kept on purpose. See README.md to delete it."
  log ""
  log "Clean-up check finished: ${failures} failed, ${warnings} warnings"
  ((failures == 0)) || exit 1
}

main "$@"
