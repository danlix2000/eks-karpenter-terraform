# Offline tests of the root module with mocked providers. No AWS or Kubernetes API is called.
mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b", "us-east-1c", "us-east-1d"]
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111122223333"
      arn        = "arn:aws:iam::111122223333:user/example"
    }
  }

  mock_data "aws_iam_session_context" {
    defaults = {
      issuer_arn = "arn:aws:iam::111122223333:user/example"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition  = "aws"
      dns_suffix = "amazonaws.com"
    }
  }

  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }

  mock_data "aws_eks_addon_version" {
    defaults = {
      version = "v1.0.0-eksbuild.1"
    }
  }

  mock_resource "aws_eks_cluster" {
    defaults = {
      arn                   = "arn:aws:eks:us-east-1:111122223333:cluster/eks-karpenter-demo"
      certificate_authority = [{ data = "ZXhhbXBsZQ==" }]
      endpoint              = "https://eks-karpenter-demo.example.com"
    }
  }

  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::111122223333:role/example"
    }
  }

  mock_resource "aws_iam_policy" {
    defaults = {
      arn = "arn:aws:iam::111122223333:policy/example"
    }
  }

  mock_resource "aws_kms_key" {
    defaults = {
      arn = "arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000000"
    }
  }

  mock_resource "aws_cloudwatch_log_group" {
    defaults = {
      arn = "arn:aws:logs:us-east-1:111122223333:log-group:example"
    }
  }

  mock_resource "aws_sqs_queue" {
    defaults = {
      arn = "arn:aws:sqs:us-east-1:111122223333:eks-karpenter-demo-karpenter"
      url = "https://sqs.us-east-1.amazonaws.com/111122223333/eks-karpenter-demo-karpenter"
    }
  }

  mock_resource "aws_launch_template" {
    defaults = {
      id             = "lt-00000000000000000"
      latest_version = 1
    }
  }
}

mock_provider "helm" {}

variables {
  aws_account_id               = "111122223333"
  region                       = "us-east-1"
  cluster_name                 = "eks-karpenter-demo"
  endpoint_public_access_cidrs = ["192.0.2.1/32"]
}

run "deployment" {
  assert {
    condition     = yamldecode(helm_release.karpenter.values[0]) == yamldecode(file("tests/karpenter-values.yaml"))
    error_message = "The Helm values differ from tests/karpenter-values.yaml. Update the file together with helm.tf."
  }

  assert {
    condition = { for tag in one(aws_fis_experiment_template.spot_interruption[0].target).resource_tag : tag.key => tag.value } == {
      "kubernetes.io/cluster/eks-karpenter-demo" = "owned"
      "karpenter.sh/nodepool"                    = "spot-interruption"
    }
    error_message = "The FIS experiment must target only instances of this cluster and of the scenario NodePool."
  }

  assert {
    condition     = output.karpenter_node_role_name == "eks-karpenter-demo-karpenter-node"
    error_message = "scripts/render-manifests.sh --offline expects this node role name."
  }
}

run "ownership_tags_cannot_be_replaced" {
  command = plan

  variables {
    tags = {
      Project    = "another-project"
      Cluster    = "another-cluster"
      ManagedBy  = "another-tool"
      CostCentre = "example"
    }
  }

  assert {
    condition = (
      local.tags.Project == "eks-karpenter-terraform"
      && local.tags.Cluster == "eks-karpenter-demo"
      && local.tags.ManagedBy == "terraform"
      && local.tags.CostCentre == "example"
    )
    error_message = "var.tags must not replace the tags that the scripts use to verify ownership."
  }
}

run "invalid_account_id_is_rejected" {
  command = plan

  variables {
    aws_account_id = "1111-2222-3333"
  }

  expect_failures = [var.aws_account_id]
}

run "open_api_endpoint_is_rejected" {
  command = plan

  variables {
    endpoint_public_access_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.endpoint_public_access_cidrs]
}

# scripts/plan.sh uses this target to update the allowed IP address without the Helm releases
run "cluster_can_be_planned_alone" {
  command = plan

  plan_options {
    target = [module.eks.aws_eks_cluster.this[0]]
  }

  assert {
    condition     = output.kubernetes_version == var.kubernetes_version
    error_message = "The target in scripts/plan.sh does not select the cluster of the EKS module."
  }
}
