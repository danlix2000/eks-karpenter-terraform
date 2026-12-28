# scripts/bootstrap-state.sh creates the state bucket and writes backend.hcl.
# Initialise with: terraform init -backend-config=backend.hcl
terraform {
  backend "s3" {
    key          = "eks-karpenter-terraform/terraform.tfstate"
    encrypt      = true
    use_lockfile = true
  }
}
