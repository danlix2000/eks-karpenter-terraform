variable "aws_account_id" {
  description = "ID of the AWS account that owns the deployment. The AWS provider refuses to work in any other account."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "Provide the 12-digit AWS account ID."
  }
}

variable "region" {
  description = "AWS region for all resources."
  type        = string
  default     = "us-east-1"
}

variable "cluster_name" {
  description = "Name of the EKS cluster. Also used as the prefix for related resources and as the Karpenter discovery tag value."
  type        = string
  default     = "eks-karpenter-demo"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}[a-z0-9]$", var.cluster_name))
    error_message = "Use 3 to 32 lowercase letters, digits or hyphens, starting with a letter and ending with a letter or digit."
  }
}

variable "kubernetes_version" {
  description = "Kubernetes version of the EKS control plane and the system node group."
  type        = string
  default     = "1.37"
}

variable "vpc_cidr" {
  description = "IPv4 CIDR block of the VPC. Must be a /16 because the subnet layout is derived from it."
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0)) && endswith(var.vpc_cidr, "/16")
    error_message = "Provide a valid /16 IPv4 CIDR block."
  }
}

variable "endpoint_public_access_cidrs" {
  description = "CIDR blocks allowed to reach the public EKS API endpoint, normally the operator's public IP address as a /32."
  type        = list(string)

  validation {
    condition = length(var.endpoint_public_access_cidrs) > 0 && alltrue([
      for cidr in var.endpoint_public_access_cidrs : can(cidrhost(cidr, 0)) && cidr != "0.0.0.0/0"
    ])
    error_message = "Provide at least one valid CIDR block. 0.0.0.0/0 is not allowed."
  }
}

variable "system_node_instance_types" {
  description = "Graviton (arm64) instance types for the system node group that runs Karpenter and CoreDNS."
  type        = list(string)
  default     = ["t4g.medium"]
}

variable "karpenter_version" {
  description = "Version of the karpenter-crd and karpenter Helm charts."
  type        = string
  default     = "1.16.0"
}

variable "karpenter_feature_gates" {
  description = "Karpenter feature gates. The alpha gates enabled here support the test scenarios and are not intended for production."
  type        = map(bool)
  default = {
    nodeRepair              = true
    nodeOverlay             = true
    staticCapacity          = true
    capacityBuffer          = true
    spotToSpotConsolidation = true
  }
}

variable "enable_fis_experiment" {
  description = "Create the AWS FIS role and experiment template used by the Spot interruption scenario."
  type        = bool
  default     = true
}

variable "log_retention_in_days" {
  description = "Retention period in days for the EKS control plane and VPC flow log groups."
  type        = number
  default     = 7
}

variable "tags" {
  description = "Additional tags applied to every resource that Terraform creates. They cannot replace the tags that identify the deployment."
  type        = map(string)
  default     = {}
}
