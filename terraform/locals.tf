data "aws_availability_zones" "available" {
  #checkov:skip=CKV_AWS_394:Only the first three zones in sorted order are used and new zones sort after existing ones
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 3)

  ssm_managed_instance_policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"

  karpenter_namespace       = "kube-system"
  karpenter_service_account = "karpenter"
  karpenter_node_role_name  = "${var.cluster_name}-karpenter-node"

  # Karpenter tags its instances with karpenter.sh/nodepool, so FIS can target this NodePool only
  fis_target_nodepool = "spot-interruption"

  # The scripts use Project, Cluster and ManagedBy to verify the ownership of a resource
  tags = merge(
    {
      Environment = "demo"
      Repository  = "github.com/danlix2000/eks-karpenter-terraform"
    },
    var.tags,
    {
      Project   = "eks-karpenter-terraform"
      Cluster   = var.cluster_name
      ManagedBy = "terraform"
    },
  )
}
