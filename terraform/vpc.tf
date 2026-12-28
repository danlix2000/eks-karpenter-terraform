module "vpc" {
  #checkov:skip=CKV_TF_1:Official Terraform Registry module pinned to an exact version
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.cluster_name
  cidr = var.vpc_cidr

  azs             = local.azs
  private_subnets = [for index, az in local.azs : cidrsubnet(var.vpc_cidr, 4, index)]
  public_subnets  = [for index, az in local.azs : cidrsubnet(var.vpc_cidr, 8, index + 48)]
  intra_subnets   = [for index, az in local.azs : cidrsubnet(var.vpc_cidr, 8, index + 52)]

  enable_nat_gateway = true
  single_nat_gateway = true

  enable_flow_log                                 = true
  create_flow_log_cloudwatch_log_group            = true
  create_flow_log_cloudwatch_iam_role             = true
  flow_log_max_aggregation_interval               = 60
  flow_log_cloudwatch_log_group_retention_in_days = var.log_retention_in_days
  flow_log_cloudwatch_log_group_name_suffix       = var.cluster_name
  vpc_flow_log_iam_role_name                      = "${var.cluster_name}-vpc-flow-log"
  vpc_flow_log_iam_role_use_name_prefix           = false
  vpc_flow_log_iam_policy_name                    = "${var.cluster_name}-vpc-flow-log"
  vpc_flow_log_iam_policy_use_name_prefix         = false

  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1
    "karpenter.sh/discovery"          = var.cluster_name
  }
}
