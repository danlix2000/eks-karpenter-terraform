# trivy:ignore:AWS-0342 Karpenter must pass the node role to EC2. The module scopes iam:PassRole to that role ARN
module "karpenter" {
  #checkov:skip=CKV_TF_1:Official Terraform Registry module pinned to an exact version
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.31.0"

  cluster_name = module.eks.cluster_name

  iam_role_name              = "${var.cluster_name}-karpenter-controller"
  iam_role_use_name_prefix   = false
  iam_policy_name            = "${var.cluster_name}-karpenter-controller"
  iam_policy_use_name_prefix = false
  # The controller policy exceeds the 6,144-character limit of a managed policy.
  # An inline role policy allows 10,240 characters.
  enable_inline_policy = true

  create_pod_identity_association = true
  namespace                       = local.karpenter_namespace
  service_account                 = local.karpenter_service_account

  # The EC2NodeClass references this role by name, so it must be stable
  node_iam_role_name            = local.karpenter_node_role_name
  node_iam_role_use_name_prefix = false
  node_iam_role_additional_policies = {
    AmazonSSMManagedInstanceCore = local.ssm_managed_instance_policy_arn
  }

  enable_spot_termination = true
  queue_name              = "${var.cluster_name}-karpenter"
}
