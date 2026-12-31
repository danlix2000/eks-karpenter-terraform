provider "aws" {
  region = var.region

  # Any other account stops the run, whichever credentials are active
  allowed_account_ids = [var.aws_account_id]

  default_tags {
    tags = local.tags
  }
}

provider "helm" {
  # A registry config inside the project keeps the chart pulls anonymous, whatever logins
  # ~/.config/helm holds, and stops Terraform from writing to the user's Helm config
  registry_config_path = "${path.root}/.helm/registry-config.json"

  kubernetes = {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region]
    }
  }
}
