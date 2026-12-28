# trivy:ignore:AWS-0040 Public endpoint access is limited to the operator IP by endpoint_public_access_cidrs
# trivy:ignore:AWS-0104 Nodes need outbound access through the NAT gateway to pull images and reach AWS APIs
module "eks" {
  #checkov:skip=CKV_TF_1:Official Terraform Registry module pinned to an exact version
  source  = "terraform-aws-modules/eks/aws"
  version = "21.31.0"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true

  endpoint_public_access       = true
  endpoint_private_access      = true
  endpoint_public_access_cidrs = var.endpoint_public_access_cidrs

  # Karpenter and the add-ons use EKS Pod Identity or the node role, so no IAM OIDC provider is needed
  enable_irsa = false

  deletion_protection = false

  upgrade_policy = {
    support_type = "STANDARD"
  }

  enabled_log_types                      = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
  cloudwatch_log_group_retention_in_days = var.log_retention_in_days
  kms_key_deletion_window_in_days        = 7

  vpc_id                   = module.vpc.vpc_id
  subnet_ids               = module.vpc.private_subnets
  control_plane_subnet_ids = module.vpc.intra_subnets

  addons = {
    vpc-cni = {
      before_compute = true
    }
    eks-pod-identity-agent = {
      before_compute = true
    }
    kube-proxy                = {}
    coredns                   = {}
    eks-node-monitoring-agent = {}
  }

  eks_managed_node_groups = {
    system = {
      ami_type       = "AL2023_ARM_64_STANDARD"
      instance_types = var.system_node_instance_types

      min_size     = 2
      max_size     = 3
      desired_size = 2

      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = 20
            volume_type           = "gp3"
            encrypted             = true
            delete_on_termination = true
          }
        }
      }

      labels = {
        "karpenter.sh/controller" = "true"
      }

      taints = {
        critical_addons_only = {
          key    = "CriticalAddonsOnly"
          value  = "true"
          effect = "NO_SCHEDULE"
        }
      }

      iam_role_name            = "${var.cluster_name}-system-node"
      iam_role_use_name_prefix = false
      iam_role_additional_policies = {
        AmazonSSMManagedInstanceCore = local.ssm_managed_instance_policy_arn
      }
    }
  }

  node_security_group_tags = {
    "karpenter.sh/discovery" = var.cluster_name
  }
}
