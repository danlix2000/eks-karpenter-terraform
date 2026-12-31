data "aws_iam_policy_document" "fis_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["fis.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_iam_policy_document" "fis" {
  statement {
    sid       = "SendSpotInterruptionsToClusterInstances"
    actions   = ["ec2:SendSpotInstanceInterruptions"]
    resources = ["arn:${data.aws_partition.current.partition}:ec2:${var.region}:${data.aws_caller_identity.current.account_id}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/kubernetes.io/cluster/${var.cluster_name}"
      values   = ["owned"]
    }
  }

  statement {
    sid       = "ResolveTargets"
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "fis" {
  count = var.enable_fis_experiment ? 1 : 0

  name               = "${var.cluster_name}-fis"
  description        = "Allows AWS FIS to send Spot interruption notices to instances in ${var.cluster_name}"
  assume_role_policy = data.aws_iam_policy_document.fis_assume_role.json
}

resource "aws_iam_role_policy" "fis" {
  count = var.enable_fis_experiment ? 1 : 0

  name   = "spot-interruption"
  role   = aws_iam_role.fis[0].id
  policy = data.aws_iam_policy_document.fis.json
}

resource "aws_fis_experiment_template" "spot_interruption" {
  count = var.enable_fis_experiment ? 1 : 0

  description = "Send a Spot interruption notice to one running Spot instance of the ${local.fis_target_nodepool} NodePool in ${var.cluster_name}"
  role_arn    = aws_iam_role.fis[0].arn

  action {
    name      = "interrupt-spot-instance"
    action_id = "aws:ec2:send-spot-instance-interruptions"

    parameter {
      key   = "durationBeforeInterruption"
      value = "PT2M"
    }

    target {
      key   = "SpotInstances"
      value = "karpenter-spot-instances"
    }
  }

  target {
    name           = "karpenter-spot-instances"
    resource_type  = "aws:ec2:spot-instance"
    selection_mode = "COUNT(1)"

    # FIS selects only instances that carry both tags, so the experiment stays inside this cluster
    resource_tag {
      key   = "kubernetes.io/cluster/${var.cluster_name}"
      value = "owned"
    }

    resource_tag {
      key   = "karpenter.sh/nodepool"
      value = local.fis_target_nodepool
    }

    filter {
      path   = "State.Name"
      values = ["running"]
    }
  }

  stop_condition {
    source = "none"
  }

  tags = {
    Name = "${var.cluster_name}-spot-interruption"
  }
}
