output "region" {
  description = "AWS region of the cluster."
  value       = var.region
}

output "cluster_name" {
  description = "Name of the EKS cluster."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "Endpoint of the EKS API server."
  value       = module.eks.cluster_endpoint
}

output "kubernetes_version" {
  description = "Kubernetes version of the EKS control plane."
  value       = module.eks.cluster_version
}

output "vpc_id" {
  description = "ID of the VPC."
  value       = module.vpc.vpc_id
}

output "node_security_group_id" {
  description = "ID of the node security group that Karpenter discovers by tag."
  value       = module.eks.node_security_group_id
}

output "karpenter_version" {
  description = "Version of the Karpenter Helm charts."
  value       = var.karpenter_version
}

output "karpenter_node_role_name" {
  description = "IAM role name that the EC2NodeClass assigns to Karpenter nodes."
  value       = module.karpenter.node_iam_role_name
}

output "karpenter_controller_role_arn" {
  description = "ARN of the IAM role used by the Karpenter controller through EKS Pod Identity."
  value       = module.karpenter.iam_role_arn
}

output "karpenter_interruption_queue_name" {
  description = "Name of the SQS queue that receives EC2 interruption events."
  value       = module.karpenter.queue_name
}

output "fis_spot_interruption_template_id" {
  description = "ID of the AWS FIS experiment template for the Spot interruption scenario, or null when disabled."
  value       = try(aws_fis_experiment_template.spot_interruption[0].id, null)
}

output "fis_target_nodepool" {
  description = "NodePool whose Spot instances the FIS experiment interrupts."
  value       = local.fis_target_nodepool
}

output "configure_kubectl" {
  description = "Command that adds the cluster to the local kubeconfig."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}
