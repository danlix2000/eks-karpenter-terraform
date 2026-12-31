# scripts/bootstrap-state.sh writes the remaining settings to backend.hcl: the bucket, its region, the
# allowed account and a state key that contains the region and the cluster name of the deployment.
# scripts/init.sh initialises Terraform with them.
terraform {
  backend "s3" {
    encrypt      = true
    use_lockfile = true
  }
}
