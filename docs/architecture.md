# Architecture

This document describes the components of the implementation, how they work together and which trade-offs the design accepts.

![Architecture: Terraform state in Amazon S3, the EKS control plane, a VPC with private, public and intra subnets, the system node group with Karpenter, workload nodes launched through Amazon EC2 Fleet, and interruption events that reach Karpenter through Amazon EventBridge and Amazon SQS](images/architecture.png)

## Components

| Layer | Resources | Defined in |
|---|---|---|
| State | S3 bucket with versioning, encryption, TLS-only policy and native state locking | [scripts/bootstrap-state.sh](../scripts/bootstrap-state.sh), [terraform/backend.tf](../terraform/backend.tf) |
| Network | VPC with private, public and intra subnets in three Availability Zones, one NAT gateway, VPC flow logs | [terraform/vpc.tf](../terraform/vpc.tf) |
| Control plane | Amazon EKS 1.37, access entries, KMS encryption of Kubernetes secrets, all five log types | [terraform/eks.tf](../terraform/eks.tf) |
| Add-ons | `vpc-cni`, `eks-pod-identity-agent`, `kube-proxy`, `coredns`, `eks-node-monitoring-agent` | [terraform/eks.tf](../terraform/eks.tf) |
| System capacity | Managed node group with two `t4g.medium` instances, AL2023 for arm64 | [terraform/eks.tf](../terraform/eks.tf) |
| Karpenter access | Controller role, EKS Pod Identity association, node role with access entry, SQS queue, EventBridge rules | [terraform/karpenter.tf](../terraform/karpenter.tf) |
| Karpenter controller | Helm charts `karpenter-crd` and `karpenter` in `kube-system` | [terraform/helm.tf](../terraform/helm.tf) |
| Fault injection | AWS FIS experiment template and role for Spot interruptions | [terraform/fis.tf](../terraform/fis.tf) |
| Node configuration | EC2NodeClass `default` and NodePool `general` | [kubernetes/karpenter/](../kubernetes/karpenter/) |
| Workload capacity | EC2 instances that Karpenter launches and terminates | Not in the Terraform state |

Terraform creates the AWS resources and the two Helm releases. The Karpenter custom resources are applied with `kubectl` after the CRDs exist.

## Network

| Subnet tier | CIDR blocks | Purpose |
|---|---|---|
| Private | `10.0.0.0/20`, `10.0.16.0/20`, `10.0.32.0/20` | System nodes and Karpenter nodes. Tagged `karpenter.sh/discovery` |
| Public | `10.0.48.0/24`, `10.0.49.0/24`, `10.0.50.0/24` | NAT gateway and internet-facing load balancers |
| Intra | `10.0.52.0/24`, `10.0.53.0/24`, `10.0.54.0/24` | Network interfaces of the EKS control plane, without an internet route |

- The Amazon VPC CNI plugin gives every pod an address from the subnet of its node. The private subnets are therefore `/20` blocks with about 4,000 addresses each.
- The data source `aws_availability_zones` provides the zones. The first three zones that need no opt-in are used.
- One NAT gateway serves all three zones. If its zone fails, the nodes in every zone lose outbound access. The Karpenter controller then cannot reach the AWS APIs, and nodes cannot pull images.
- VPC flow logs go to CloudWatch Logs with an aggregation interval of one minute.

## Control plane and access

- **Authentication:** the mode `API` allows cluster access only through EKS access entries. The `aws-auth` ConfigMap is not read. The identity that runs Terraform becomes cluster administrator, and the Karpenter node role has an entry of type `EC2_LINUX`.
- **API endpoint:** nodes use the private endpoint. The public endpoint accepts only the IP address of the operator, which `make plan` detects. Terraform rejects `0.0.0.0/0`.
- **Encryption:** a customer managed KMS key encrypts Kubernetes secrets. AWS deletes the key seven days after the cluster is destroyed.
- **Logs:** the `api`, `audit`, `authenticator`, `controllerManager` and `scheduler` logs go to CloudWatch Logs and are kept for seven days.
- **Support policy:** `STANDARD`. EKS upgrades the control plane automatically when standard support for its Kubernetes version ends.

## System node group

Karpenter must not run on nodes that it manages, because it could disrupt itself. A managed node group with two Graviton instances therefore hosts the controller and CoreDNS:

- The label `karpenter.sh/controller=true` attracts the controller. The taint `CriticalAddonsOnly=true:NoSchedule` keeps other workloads away.
- The Karpenter chart places its two replicas on different nodes, spreads them across zones, adds a PodDisruptionBudget and excludes nodes that belong to a NodePool.
- The nodes require IMDSv2 with a hop limit of 1, use encrypted gp3 volumes and are reachable through AWS Systems Manager. There are no SSH keys.

## Karpenter controller

| Setting | Value | Reason |
|---|---|---|
| Version | 1.16.0 | Kubernetes 1.37 requires Karpenter 1.15 or later |
| Namespace | `kube-system` | Follows the Karpenter installation guide for EKS |
| Replicas | 2 | One active controller, elected by leader election |
| Credentials | EKS Pod Identity | No IAM OIDC provider and no stored keys |
| `AWS_REGION` | Set explicitly | The hop limit of 1 keeps the pod from reading the region from the instance metadata |
| `dnsPolicy` | `Default` | Karpenter can start before CoreDNS runs |
| Resources | 250m CPU and 512 MiB requested, limit of 1 GiB memory | Two replicas fit on the system nodes beside CoreDNS |
| Feature gates | Five alpha gates | Required by scenarios 03 and 08 to 11 |

The CRDs are a separate Helm release that is installed first, which makes a CRD upgrade an explicit step. [karpenter-configuration.md](karpenter-configuration.md) describes the NodePools, the EC2NodeClass and the feature gates.

## IAM roles

| Role | Trusted service | Purpose |
|---|---|---|
| `<cluster>-karpenter-controller` | EKS Pod Identity | Launches and terminates instances, manages instance profiles, reads the interruption queue, prices and SSM parameters |
| `<cluster>-karpenter-node` | Amazon EC2 | Role of the Karpenter nodes, with the AWS managed policies for worker nodes, the VPC CNI plugin, image pulls and Systems Manager |
| `<cluster>-system-node` | Amazon EC2 | Role of the system node group |
| `<cluster>-vpc-flow-log` | VPC flow logs | Writes the flow logs |
| `<cluster>-fis` | AWS FIS in this account | Sends Spot interruption notices to instances of this cluster only |

- The controller policy is attached as an inline policy, because it is longer than the 6,144 characters that a managed policy allows.
- The policy limits `iam:PassRole` to the node role, and actions on instances to resources that carry the tags of this cluster.
- The EC2NodeClass refers to the node role by name, so the role name has no random suffix.

## Interruption events

Five EventBridge rules forward Spot interruption warnings, rebalance recommendations, instance state changes, capacity reservation warnings and AWS Health events to one SQS queue. The queue uses SQS managed encryption, accepts messages only from EventBridge and SQS, and denies requests without TLS. [Interruption handling](karpenter-configuration.md#interruption-handling) explains how Karpenter reacts.

The rules match the events of all instances in the region. Karpenter ignores messages about instances that it does not manage.

## Deployment identity

An AWS account can hold several deployments and unrelated projects. The account, the region and the cluster name identify a deployment:

| Element | Value |
|---|---|
| Deployment ID | `<account>/<region>/<cluster>`, shown by every preview |
| Configuration | `config.env`, the only source for the account, the profile, the region and the cluster name |
| State bucket | `eks-karpenter-tfstate-<account>`, with the ownership tags `Project` and `ManagedBy` |
| State key | `eks-karpenter-terraform/<region>/<cluster>/terraform.tfstate` |
| Kubeconfig | `.kube/<cluster>.config` in the repository, with a context named after the cluster |
| Resource tags | `Project`, `Cluster` and `ManagedBy` on every resource that Terraform creates |
| Karpenter tags | `kubernetes.io/cluster/<cluster>=owned` and `karpenter.sh/nodepool` on every instance that Karpenter launches |

The scripts verify these elements before they change or delete anything. [Operations](operations.md#safeguards) lists the checks.

A cluster name can be used only once in an account, also across regions, because the names of the IAM roles contain it and IAM is a global service.

## Test isolation

Scenarios 04 to 11 create a NodePool each, with the taint `scenario=<name>:NoSchedule` and a matching label. Their pods tolerate the taint and select the label, so the nodes of two scenarios never mix. All test pods run in the namespace `karpenter-tests`, which enforces the `restricted` Pod Security Standard.

## Design decisions

| Decision | Alternative | Reason |
|---|---|---|
| Self-managed Karpenter | EKS Auto Mode | Gives access to the controller version, the feature gates, the IAM configuration and the node AMI |
| Custom resources applied with `kubectl` | Terraform `kubernetes_manifest` | `kubernetes_manifest` needs the CRDs during the plan, which rules out a single apply |
| EKS Pod Identity | IAM roles for service accounts | No OIDC provider and a simpler trust policy |
| State bucket created by a script | Bucket in the same Terraform configuration | The bucket must exist before `terraform init`, and a destroy must never delete its own state |
| S3 native state locking | DynamoDB lock table | One resource less. Available since Terraform 1.10 |
| Modules pinned to exact versions | Version ranges | The provider lock file does not cover modules |
| One NAT gateway | One NAT gateway per zone | Keeps the footprint small. The network then depends on one zone |
| Public API endpoint for one address | Private endpoint only | Needs no VPN or bastion host. [Production considerations](production.md#limitations) describe the consequences |
