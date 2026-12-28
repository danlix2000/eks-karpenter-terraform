# Destroy and clean-up

The environment exists only for the tests. This page explains how `make destroy` removes it, how `make verify-clean` checks the result and what is left afterwards. The commands are in the [README](../README.md#destroy-the-environment).

## Teardown order

| Step | What happens | Why |
|---|---|---|
| 1 | Delete the `karpenter-tests` namespace and all NodeOverlays | No test pod keeps a node in use |
| 2 | Delete all NodePools and wait until no NodeClaims remain | Karpenter drains and terminates its instances. They are not in Terraform state, and a running instance blocks the deletion of its subnets, security groups and VPC |
| 3 | Delete the EC2NodeClasses while the controller still runs | The EC2NodeClass finalizer deletes the instance profiles and launch templates that Karpenter created. Without the controller they stay behind, and an instance profile blocks the deletion of the node IAM role |
| 4 | `terraform destroy` | Uninstalls the Karpenter Helm releases through the API endpoint, then deletes the node group, cluster, IAM, SQS, EventBridge, FIS, KMS and network resources |
| 5 | Remove the kubeconfig entries | `make kubeconfig` wrote `.kube/<cluster>.config` and added the cluster to `~/.kube/config`. Only entries that point at this EKS cluster are removed |
| 6 | `make verify-clean` | Confirms that nothing of the environment remains |

## Safeguards

- The script asks for the cluster name before it deletes anything.
- It checks that the API endpoint accepts the current IP address, because Terraform uninstalls the Helm releases through it.
- It stops when it cannot read the Kubernetes API, instead of taking a failed call for a cluster without Karpenter nodes and moving on to `terraform destroy`.
- It stops if NodeClaims still exist after 15 minutes.
- The clean-up check counts every AWS CLI error as a failed check, so an expired session cannot produce a clean result.

## What the clean-up check covers

| Resource | How it is found |
|---|---|
| EKS cluster | By name |
| EC2 instances, launch templates, EBS volumes, network interfaces, security groups | The `kubernetes.io/cluster/<cluster>`, `Cluster` or `eks:cluster-name` tag |
| VPC, NAT gateways, Elastic IPs | The `Cluster` tag |
| Load balancers | The `kubernetes.io/cluster/<cluster>` or `Cluster` tag |
| SQS interruption queue | By name |
| EventBridge rules | Rules named `Karpenter*` that target the queue |
| CloudWatch log groups | The prefixes `/aws/eks/<cluster>/` and `/aws/vpc-flow-log/<cluster>` |
| IAM roles, customer managed policies and instance profiles | Names that contain the cluster name |
| FIS experiment templates | The `Cluster` tag |
| KMS keys | The `Cluster` tag or the `alias/eks/<cluster>` alias, unless the key is pending deletion |
| Any other resource | The Resource Groups Tagging API with the `Cluster` tag. A finding is a warning, because the API can keep listing deleted resources for hours |

## What remains afterwards

| Item | Reason | Removal |
|---|---|---|
| S3 state bucket `eks-karpenter-tfstate-<account-id>` | Kept on purpose, outside Terraform | Optional, see the [README](../README.md#delete-the-state-bucket-optional) |
| KMS key for secrets encryption | Pending deletion for 7 days | Automatic |
| Local files that git ignores | Rendered manifests, schemas, any saved plan, scenario logs, the provider cache and `terraform/backend.hcl` | `make clean` removes the manifests, schemas and saved plan, and `rm -rf tests/results` removes the logs. The provider cache and `terraform/backend.hcl` are needed to deploy again |

The IAM identity behind the `karpenter` profile is not part of the project and stays as it is.

## Recorded teardown

The environment was destroyed after all eleven scenarios had passed. Each scenario had already removed its nodes, so no Karpenter instances were running.

| Elapsed time | Step |
|---|---|
| 0:00 | `make destroy` started and the cluster name was confirmed |
| 0:12 | Test workloads, NodeOverlays and NodePools deleted. No NodeClaims remained |
| 0:24 | EC2NodeClasses deleted, and Karpenter removed its instance profile |
| 0:39 | `terraform destroy` started |
| 14:26 | `terraform destroy` finished with 99 resources destroyed. The kubeconfig entries were removed |
| 15:51 | The clean-up check finished with 0 failed checks and 1 warning |

The teardown took 16 minutes. The slowest deletions were the system node group (8 minutes 34 seconds), the EKS cluster (3 minutes 40 seconds) and the NAT gateway (1 minute 13 seconds).

All 18 checks of `make verify-clean` passed. The warning came from the Resource Groups Tagging API, which still listed 183 resources with the `Cluster` tag. Each was checked with the EC2 API:

| Listed by the tagging API | State in the EC2 API |
|---|---|
| 60 instances | None running: 4 shown as `terminated`, the others no longer listed |
| 49 network interfaces, 8 EBS volumes, 1 security group, 1 VPC flow log | Not found |
| 1 NAT gateway | `deleted` |
| 22 Spot requests | `closed` |
| 41 EC2 Fleet requests | Type `instant`: records of the launch requests that Karpenter makes, with no capacity attached |

One listed instance had been terminated during the test scenarios, long before the teardown.

After the teardown:

- The KMS key was in the `PendingDeletion` state with no alias left. AWS deletes it at the end of the 7-day waiting period.
- `~/.kube/config` no longer contained the context, cluster or user of `eks-karpenter-demo`. The other contexts were unchanged, and the current context was unset because it had pointed at this cluster.
- The state bucket held an empty state (no resources or outputs) and its earlier versions, 4.5 MB in total.
