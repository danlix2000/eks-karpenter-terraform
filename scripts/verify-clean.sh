#!/usr/bin/env bash
# Read-only check that no resources of the deployment in config.env remain after a destroy. Queries
# are limited to the names, tags and paths of this deployment where the AWS API allows it. IAM and
# FIS can only be listed as a whole, so their results are filtered by name and ownership tag.
#
# Exit status: 0 nothing remains, 1 resources remain, 2 at least one check could not be completed.
#
# The single-quoted jq programs use jq variables:
# shellcheck disable=SC2016
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

leftovers=0
unverified=0
warnings=0

# expect_none <description> <function printing one line per remaining resource>
# A function that fails or reports an error leaves the result open, so that an expired session or a
# missing permission is never reported as a clean account.
expect_none() {
  local description="$1" errors found status=0
  errors="$(mktemp)"
  found="$("$2" 2>"${errors}")" || status=$?
  if ((status != 0)) || [[ -s "${errors}" ]]; then
    log "  ERR   ${description}: not verified. $(tr '\n' ' ' <"${errors}")"
    unverified=$((unverified + 1))
  elif [[ -z "${found}" ]]; then
    log "  ok    ${description}"
  else
    log "  LEFT  ${description}:"
    indent <<<"${found}"
    leftovers=$((leftovers + 1))
  fi
  rm -f "${errors}"
}

indent() {
  sed 's/^/          /'
}

# show <jq program> [jq options]: print the matching values of the last AWS response.
show() {
  local program="$1"
  shift
  [[ -n "${AWS_RESPONSE}" ]] || fail "Unexpected empty AWS response"
  jq -r --arg cluster "${CLUSTER_NAME}" --arg project "${PROJECT}" "$@" "${program}" <<<"${AWS_RESPONSE}"
}

eks_cluster() {
  aws_lookup ResourceNotFoundException eks describe-cluster --name "${CLUSTER_NAME}" || return 0
  show '.cluster | "\(.name) (\(.status))"'
}

# ec2_by_tag <describe operation> <jq program> [filters...]: EC2 resources carry the Kubernetes
# cluster tag, the Cluster tag of the provider and the EC2NodeClass, or the tag that EKS adds to the
# resources of a node group.
ec2_by_tag() {
  local operation="$1" program="$2" filter
  shift 2
  for filter in "tag-key,Values=kubernetes.io/cluster/${CLUSTER_NAME}" "tag:Cluster,Values=${CLUSTER_NAME}" \
    "tag:eks:cluster-name,Values=${CLUSTER_NAME}"; do
    aws_lookup "" ec2 "${operation}" --filters "Name=${filter}" "$@"
    show "${program}"
  done | sort -u
}

ec2_instances() {
  ec2_by_tag describe-instances '.Reservations[].Instances[] | "\(.InstanceId) (\(.State.Name))"' \
    "Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped"
}

launch_templates() {
  ec2_by_tag describe-launch-templates '.LaunchTemplates[].LaunchTemplateName'
}

ebs_volumes() {
  ec2_by_tag describe-volumes '.Volumes[].VolumeId'
}

security_groups() {
  ec2_by_tag describe-security-groups '.SecurityGroups[].GroupId'
}

# The VPC CNI plugin marks its network interfaces with a tag of its own.
network_interfaces() {
  {
    ec2_by_tag describe-network-interfaces '.NetworkInterfaces[].NetworkInterfaceId'
    aws_lookup "" ec2 describe-network-interfaces \
      --filters "Name=tag:cluster.k8s.amazonaws.com/name,Values=${CLUSTER_NAME}"
    show '.NetworkInterfaces[].NetworkInterfaceId'
  } | sort -u
}

vpcs() {
  aws_lookup "" ec2 describe-vpcs --filters "Name=tag:Cluster,Values=${CLUSTER_NAME}"
  show '.Vpcs[].VpcId'
}

nat_gateways() {
  aws_lookup "" ec2 describe-nat-gateways --filter "Name=tag:Cluster,Values=${CLUSTER_NAME}" \
    "Name=state,Values=pending,available,deleting"
  show '.NatGateways[] | "\(.NatGatewayId) (\(.State))"'
}

elastic_ips() {
  aws_lookup "" ec2 describe-addresses --filters "Name=tag:Cluster,Values=${CLUSTER_NAME}"
  show '.Addresses[].AllocationId'
}

# tagged_arns <resource type> <tag filter>: ARNs from the tagging API, which can still list a deleted
# resource for hours. The caller confirms each one with the API of its service.
tagged_arns() {
  aws_lookup "" resourcegroupstaggingapi get-resources --resource-type-filters "$1" --tag-filters "$2"
  show '.ResourceTagMappingList[].ResourceARN'
}

load_balancers() {
  local arns arn
  arns="$(tagged_arns elasticloadbalancing:loadbalancer "Key=kubernetes.io/cluster/${CLUSTER_NAME}"
    tagged_arns elasticloadbalancing:loadbalancer "Key=elbv2.k8s.aws/cluster,Values=${CLUSTER_NAME}")" || return
  while IFS= read -r arn; do
    case "${arn}" in
      "") ;;
      */app/* | */net/* | */gwy/*)
        aws_lookup LoadBalancerNotFound elbv2 describe-load-balancers --load-balancer-arns "${arn}" || continue
        printf '%s\n' "${arn}"
        ;;
      *)
        aws_lookup LoadBalancerNotFound elb describe-load-balancers --load-balancer-names "${arn##*/}" || continue
        printf '%s\n' "${arn}"
        ;;
    esac
  done <<<"${arns}"
}

sqs_queue() {
  aws_lookup "AWS.SimpleQueueService.NonExistentQueue|QueueDoesNotExist" \
    sqs get-queue-url --queue-name "${CLUSTER_NAME}-karpenter" || return 0
  show '.QueueUrl'
}

eventbridge_rules() {
  aws_lookup "" events list-rule-names-by-target \
    --target-arn "arn:${AWS_PARTITION}:sqs:${AWS_REGION}:${AWS_ACCOUNT_ID}:${CLUSTER_NAME}-karpenter"
  show '.RuleNames[]'
}

log_groups() {
  local prefix
  for prefix in "/aws/eks/${CLUSTER_NAME}/" "/aws/vpc-flow-log/${CLUSTER_NAME}"; do
    aws_lookup "" logs describe-log-groups --log-group-name-prefix "${prefix}"
    show '.logGroups[].logGroupName
      | select(startswith("/aws/eks/\($cluster)/") or . == "/aws/vpc-flow-log/\($cluster)")'
  done
}

iam_roles() {
  local names name
  aws_lookup "" iam list-roles --query "Roles[?starts_with(RoleName, '${CLUSTER_NAME}-')].RoleName"
  names="$(show '.[]')"
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    aws_lookup NoSuchEntity iam list-role-tags --role-name "${name}" || continue
    show '.Tags | from_entries | select(.Cluster == $cluster and .Project == $project) | $name' --arg name "${name}"
  done <<<"${names}"
}

iam_policies() {
  local arns arn
  aws_lookup "" iam list-policies --scope Local --query "Policies[?starts_with(PolicyName, '${CLUSTER_NAME}-')].Arn"
  arns="$(show '.[]')"
  while IFS= read -r arn; do
    [[ -n "${arn}" ]] || continue
    aws_lookup NoSuchEntity iam list-policy-tags --policy-arn "${arn}" || continue
    show '.Tags | from_entries | select(.Cluster == $cluster and .Project == $project) | $name' --arg name "${arn##*/}"
  done <<<"${arns}"
}

# Karpenter creates its instance profiles under a path that names the region and the cluster.
instance_profiles() {
  aws_lookup "" iam list-instance-profiles --path-prefix "/karpenter/${AWS_REGION}/${CLUSTER_NAME}/"
  show '.InstanceProfiles[].InstanceProfileName'
}

fis_templates() {
  aws_lookup "" fis list-experiment-templates
  show '.experimentTemplates[] | select(.tags.Cluster == $cluster and .tags.Project == $project) | .id'
}

kms_keys() {
  local arns arn
  arns="$(tagged_arns kms:key "Key=Cluster,Values=${CLUSTER_NAME}")" || return
  while IFS= read -r arn; do
    [[ -n "${arn}" ]] || continue
    aws_lookup NotFoundException kms describe-key --key-id "${arn}" || continue
    show '.KeyMetadata | select(.KeyState != "PendingDeletion") | "\(.KeyId) (\(.KeyState))"'
  done <<<"${arns}"
  aws_lookup NotFoundException kms describe-key --key-id "alias/eks/${CLUSTER_NAME}" || return 0
  printf 'alias/eks/%s\n' "${CLUSTER_NAME}"
}

# The tagging API also covers resource types without a check of their own. It can list deleted
# resources for hours, so an entry is a warning rather than a failure.
check_tagging_api() {
  local errors found status=0
  errors="$(mktemp)"
  found="$(other_tagged_resources 2>"${errors}")" || status=$?
  if ((status != 0)) || [[ -s "${errors}" ]]; then
    log "  ERR   Tagging API: not verified. $(tr '\n' ' ' <"${errors}")"
    unverified=$((unverified + 1))
  elif [[ -n "${found}" ]]; then
    log "  WARN  The tagging API still lists these resources. It can list deleted resources for hours:"
    indent <<<"${found}"
    warnings=$((warnings + 1))
  else
    log "  ok    No other resources in the tagging API"
  fi
  rm -f "${errors}"
}

other_tagged_resources() {
  aws_lookup "" resourcegroupstaggingapi get-resources --tag-filters "Key=Cluster,Values=${CLUSTER_NAME}" \
    "Key=Project,Values=${PROJECT}"
  show '.ResourceTagMappingList[].ResourceARN | select(contains(":kms:") | not)'
}

main() {
  require_deployment
  log "Deployment: ${DEPLOYMENT_ID}"
  log "Identity:   ${IDENTITY_ARN}"
  log "Checking for leftover resources"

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
  check_tagging_api

  log ""
  log "Kept on purpose: the state bucket ${TF_STATE_BUCKET} (see docs/cleanup.md), the service-linked"
  log "roles for EC2 Spot and EKS, and the KMS key until its 7-day waiting period ends."
  log "Cleanup check finished: ${leftovers} with leftovers, ${unverified} not verified, ${warnings} warnings"
  ((leftovers == 0)) || exit 1
  ((unverified == 0)) || exit 2
}

main "$@"
