# Implementation guide

This guide leads from a prepared AWS account to a validated deployment, and back to an account without any resources of this project. Run all commands from the root of the repository.

## Overview

| Step | Command | Performed by | Result |
|---|---|---|---|
| [1. Prerequisites](#1-prerequisites) | Manual preparation | You | Tools, AWS identity, Spot service-linked role and quotas are ready |
| [2. Configuration](#2-configuration) | `cp config.env.example config.env` | You | `config.env` names the account, the region and the cluster |
| [3. Terraform state](#3-terraform-state) | `make bootstrap` | Script | S3 state bucket and backend configuration |
| [4. Preflight checks](#4-preflight-checks) | `make preflight` | Script | Read-only report on tools, account and quotas |
| [5. Infrastructure](#5-infrastructure) | `make init`, `make plan`, `make apply` | Terraform | Network, EKS cluster, IAM roles, event routing and the Karpenter controller |
| [6. Cluster access](#6-cluster-access) | `make kubeconfig` | Script | Kubeconfig that contains only this cluster |
| [7. Karpenter resources](#7-karpenter-resources) | `make karpenter` | Script | EC2NodeClass, NodePool and test namespace |
| [8. First workload](#8-first-workload) | `kubectl` | You | A node launched by Karpenter |
| [9. Validation scenarios](#9-validation-scenarios) | `make test` | Script | Checks and measured results |
| [10. Monitoring and troubleshooting](#10-monitoring-and-troubleshooting) | `kubectl` | You | Insight into the decisions of Karpenter |
| [11. Cleanup](#11-cleanup) | `make destroy` | Script and Terraform | Deployment removed |
| [12. Post-cleanup verification](#12-post-cleanup-verification) | `make verify-clean` | Script | Proof that no resources remain |

The deployment creates billable AWS resources, which exist until the cleanup is complete.

## 1. Prerequisites

These steps are manual. The scripts check the result, but they do not install tools or change account-wide settings.

### Tools

The scripts need Linux with Bash 4.4 or later and the GNU core utilities.

| Tool | Minimum version | Validated with | Purpose |
|---|---|---|---|
| [Terraform](https://developer.hashicorp.com/terraform/install) | 1.10 | 1.17.3 | Infrastructure and state locking in S3 |
| [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | 2.32 | 2.34.29 | Sign-in, ownership checks and the state bucket |
| [kubectl](https://kubernetes.io/docs/tasks/tools/) | 1.36 | 1.37.1 | Access to the cluster |
| GNU Make | 4.0 | 4.3 | Entry point of all workflows |
| jq | 1.6 | 1.6 | Processing of JSON |
| envsubst from GNU gettext | 0.21 | 0.21 | Rendering of the manifests |
| curl | 7 | 7.81 | Detection of the public IP address |

The command `aws login` requires version 2.32 of the AWS CLI. The tools for the [local checks](operations.md#local-checks-and-ci) are optional.

### AWS identity

Create a named profile that signs in to the target account. The default name in the configuration is `karpenter`.

```bash
aws login --profile karpenter
aws sts get-caller-identity --profile karpenter
```

A profile for IAM Identity Center or an assumed role works in the same way. The scripts refuse credentials from environment variables, because these take precedence over the profile.

The identity must be able to manage the following services. The validated deployment used an identity with administrator access. A more restrictive policy has not been tested.

| Service | Used for |
|---|---|
| Amazon S3 | State bucket and state objects |
| Amazon EC2 | VPC, NAT gateway, security groups, launch templates and checks for remaining instances |
| Amazon EKS | Cluster, node group, add-ons, access entries and Pod Identity association |
| AWS IAM | Roles and policies with the prefix of the cluster name, `iam:PassRole` for these roles |
| AWS KMS | Key for the encryption of Kubernetes secrets |
| Amazon SQS and Amazon EventBridge | Interruption queue and rules |
| Amazon CloudWatch Logs | Log groups for the control plane and the VPC flow logs |
| AWS FIS and AWS Systems Manager | Scenarios 07 and 11 |
| Elastic Load Balancing, Service Quotas and Resource Groups Tagging API | Read access for the preflight and cleanup checks |

### Account settings

**EC2 Spot service-linked role.** Karpenter can launch Spot instances only when this role exists. It belongs to the account, and all workloads share it. Create it only if the first command reports `NoSuchEntity`:

```bash
aws iam get-role --role-name AWSServiceRoleForEC2Spot --profile karpenter
aws iam create-service-linked-role --aws-service-name spot.amazonaws.com --profile karpenter
```

**Service quotas** in the target region:

| Quota | Required | Reason |
|---|---|---|
| All Standard Spot Instance Requests | 64 vCPUs | Limit of the `general` NodePool |
| Running On-Demand Standard instances | 18 vCPUs | System nodes and the largest scenario |
| VPCs per region | One unused | VPC of the cluster |
| EC2-VPC Elastic IPs | One unused | NAT gateway |

## 2. Configuration

```bash
git clone https://github.com/danlix2000/eks-karpenter-terraform.git
cd eks-karpenter-terraform
cp config.env.example config.env
```

Set the values in `config.env`. Git ignores this file.

| Setting | Default | Description |
|---|---|---|
| `AWS_ACCOUNT_ID` | None, required | The only account in which the scripts and Terraform work |
| `AWS_PROFILE` | `karpenter` | Profile that signs in to this account |
| `AWS_REGION` | `us-east-1` | Region of all resources |
| `CLUSTER_NAME` | `eks-karpenter-demo` | Name of the cluster and prefix of related resources |
| `TF_STATE_BUCKET` | `eks-karpenter-tfstate-<account>` | Name of the state bucket |

These values identify the deployment. A different value in the environment stops the scripts, so a variable from another project cannot redirect a command. [Safeguards](operations.md#safeguards) lists all checks.

Other settings are Terraform variables with defaults in [terraform/variables.tf](../terraform/variables.tf), for example the VPC CIDR block, the log retention and the Karpenter feature gates. Set different values in `terraform/terraform.tfvars`, which Git also ignores.

## 3. Terraform state

```bash
make bootstrap
```

The script creates the state bucket in your account, adds the missing security settings and writes `terraform/backend.hcl`. An existing bucket is used only if it carries the ownership tags of this project. Its settings are never overwritten.

The state key contains the region and the cluster name, so several deployments can share the bucket. If an earlier version of this repository created your deployment, [move its state](operations.md#move-a-state-from-the-previous-key) before you continue.

## 4. Preflight checks

```bash
make preflight
```

This read-only check covers the tools, the account, the state backend, the Spot role, the support status of the Kubernetes version and the quotas. Correct every line marked `FAIL`. Lines marked `WARN` concern optional tools, low quotas or an existing cluster of this project.

## 5. Infrastructure

![Terraform workflow: configuration, state bucket, preflight, saved plan with a record, verified apply and the resources in dependency order](images/terraform-workflow.png)

```bash
make init
make plan
make apply
```

1. `make init` selects the state of this deployment and installs the provider versions from the lock file.
2. `make plan` detects your public IP address, allows only this address to reach the Kubernetes API and saves the plan with a record of the deployment.
3. Review the plan. A first deployment only creates resources. The validated deployment created 99 resources.
4. `make apply` verifies the account, the state and the record, and then applies exactly this plan. A plan that deletes or replaces resources needs an additional confirmation.

Terraform also installs the Karpenter controller. The Karpenter resources follow in step 7, because they need the CRDs from this step.

## 6. Cluster access

```bash
make kubeconfig
export KUBECONFIG="$PWD/.kube/eks-karpenter-demo.config"
kubectl get nodes
```

The command writes a kubeconfig that contains only this cluster. Your default kubeconfig is neither read nor changed. The scripts name their kubeconfig and context explicitly, so the `export` matters only for your own `kubectl` commands in this terminal.

The API accepts only the IP address that `make plan` detected. If your address changes, [update it](operations.md#change-the-allowed-ip-address).

## 7. Karpenter resources

```bash
make karpenter
```

The script performs these steps:

1. It renders the manifest templates with the cluster name, the node role and the AMI aliases into `.rendered/`.
2. It applies the EC2NodeClass `default` and the NodePool `general` and waits until both are ready.
3. It creates the namespace `karpenter-tests`.
4. It sends all test manifests to the API server as a dry run. The API server checks the CRD validation rules and the `restricted` Pod Security Standard before any scenario starts.

## 8. First workload

Start one pod that fits on no existing node:

```bash
kubectl apply -f .rendered/kubernetes/workloads/inflate.yaml
kubectl -n karpenter-tests scale deployment inflate --replicas=1
kubectl get nodeclaims --watch
```

Karpenter creates a NodeClaim, and the pod starts when the new node is ready. Check the result and remove the workload:

```bash
kubectl -n karpenter-tests get pods -o wide
kubectl get nodes -L karpenter.sh/nodepool,karpenter.sh/capacity-type,node.kubernetes.io/instance-type
kubectl -n karpenter-tests delete deployment inflate
```

Consolidation then deletes the empty node. [Testing](testing.md#deployment) shows the recorded values of this check.

## 9. Validation scenarios

Run the scenarios one at a time. Each one applies its own manifests, measures the behaviour, checks the result and removes its resources.

| Scenario | Command |
|---|---|
| [Provisioning](testing.md#01-provisioning) | `make test SCENARIO=01-provisioning` |
| [Spot and Graviton](testing.md#02-spot-and-graviton) | `make test SCENARIO=02-spot-and-graviton` |
| [Consolidation](testing.md#03-consolidation) | `make test SCENARIO=03-consolidation` |
| [Disruption budgets](testing.md#04-disruption-budgets) | `make test SCENARIO=04-disruption-budgets` |
| [Drift](testing.md#05-drift) | `make test SCENARIO=05-drift` |
| [Expiration](testing.md#06-expiration) | `make test SCENARIO=06-expiration` |
| [Spot interruption](testing.md#07-spot-interruption) | `make test SCENARIO=07-spot-interruption` |
| [CapacityBuffer](testing.md#08-capacitybuffer-alpha) (alpha) | `make test SCENARIO=08-capacity-buffer` |
| [Static capacity](testing.md#09-static-capacity-alpha) (alpha) | `make test SCENARIO=09-static-capacity` |
| [NodeOverlay](testing.md#10-nodeoverlay-alpha) (alpha) | `make test SCENARIO=10-node-overlay` |
| [Node repair](testing.md#11-node-repair-alpha) (alpha) | `make test SCENARIO=11-node-repair` |

- The output is saved in `tests/results/`, which Git ignores.
- `KEEP_RESOURCES=true` keeps the resources of a scenario for inspection. `make test-cleanup SCENARIO=<name>` removes them later.
- Scenario 11 stops the kubelet of one of its own nodes and then waits for the 30-minute toleration of Karpenter.

[Testing](testing.md) explains the steps, the expected behaviour and the recorded results.

## 10. Monitoring and troubleshooting

Follow the decisions of Karpenter in a second terminal:

```bash
export KUBECONFIG="$PWD/.kube/eks-karpenter-demo.config"
kubectl get nodeclaims --watch
kubectl -n kube-system logs -l app.kubernetes.io/name=karpenter --follow | jq -r '"\(.time) \(.message)"'
kubectl get events --all-namespaces --field-selector source=karpenter
```

[Monitoring](operations.md#monitoring) lists the relevant metrics. [Troubleshooting](troubleshooting.md) explains the messages of the scripts and common faults.

## 11. Cleanup

```bash
make destroy-preview
make destroy
```

The preview changes nothing. It shows the deployment, the Karpenter nodes and all Terraform resources that would be deleted. `make destroy` shows the same list, asks for the cluster name and deletes everything in a safe order. [Cleanup](cleanup.md) describes the order, the safeguards and the recovery from an interrupted run.

> [!IMPORTANT]
> Do not run `terraform destroy` directly. Terraform does not know the instances that Karpenter launched, and these would block the deletion of the VPC.

## 12. Post-cleanup verification

`make destroy` ends with this check. Repeat it at any time:

```bash
make verify-clean
```

| Exit status | Meaning |
|---|---|
| 0 | No resources of the deployment remain |
| 1 | The listed resources remain |
| 2 | At least one check could not be completed, for example because the session expired |

The state bucket, the service-linked roles and, for seven days, the KMS key remain on purpose. [Retained resources](cleanup.md#retained-resources) explains how to remove them safely.
