# Architecture

This document explains how the environment is built and why. The README gives the overview diagram.

## Components

| Layer | Resource | Defined in |
|---|---|---|
| State | S3 bucket with versioning, SSE-S3, TLS-only policy and native lockfile | `scripts/bootstrap-state.sh`, `terraform/backend.tf` |
| Network | VPC with private, public and intra subnets in three zones, one NAT gateway, VPC flow logs | `terraform/vpc.tf` |
| Control plane | EKS 1.37, authentication mode `API`, KMS envelope encryption, all five log types | `terraform/eks.tf` |
| Add-ons | `vpc-cni`, `eks-pod-identity-agent`, `kube-proxy`, `coredns`, `eks-node-monitoring-agent` | `terraform/eks.tf` |
| System capacity | Managed node group, 2 x `t4g.medium`, AL2023 arm64 | `terraform/eks.tf` |
| Karpenter AWS resources | Controller IAM role and policy, Pod Identity association, node IAM role, access entry, SQS queue, EventBridge rules | `terraform/karpenter.tf` |
| Karpenter controller | `karpenter-crd` and `karpenter` Helm charts in `kube-system` | `terraform/helm.tf` |
| Fault injection | FIS experiment template and role for Spot interruptions | `terraform/fis.tf` |
| Karpenter configuration | `default` EC2NodeClass and `general` NodePool | `kubernetes/karpenter/` |
| Test resources | Scenario NodePools, workloads and alpha resources | `tests/scenarios/` |

## Network

| Subnet tier | CIDR blocks | Purpose |
|---|---|---|
| Private | `10.0.0.0/20`, `10.0.16.0/20`, `10.0.32.0/20` | System nodes and Karpenter nodes. Tagged `karpenter.sh/discovery` |
| Public | `10.0.48.0/24`, `10.0.49.0/24`, `10.0.50.0/24` | NAT gateway and internet-facing load balancers |
| Intra | `10.0.52.0/24`, `10.0.53.0/24`, `10.0.54.0/24` | EKS control plane network interfaces, no internet route |

- The private subnets are `/20` because the VPC CNI gives every pod an IP address from the node subnet. Each subnet has about 4,000 addresses, enough for the largest scenario.
- Availability Zones come from the `aws_availability_zones` data source. The first three zones that need no opt-in are used. No zone name is hard-coded.
- One NAT gateway serves all three zones, so outbound traffic depends on one zone. This is acceptable for a short-lived demonstration. A production cluster uses one NAT gateway per zone, see [production.md](production.md#changes-from-this-demonstration).
- VPC flow logs go to CloudWatch Logs with a one-minute aggregation interval and 7-day retention.

## Control plane and access

- **Authentication mode `API`:** cluster access uses EKS access entries only. The `aws-auth` ConfigMap is not read. The identity that runs Terraform receives cluster admin through `enable_cluster_creator_admin_permissions`. The Karpenter node role has an `EC2_LINUX` access entry created by the Karpenter submodule.
- **Endpoint:** both the public and the private endpoint are enabled. The public endpoint accepts only the operator's `/32`, which `make plan` detects from `checkip.amazonaws.com`. `0.0.0.0/0` is rejected by variable validation. Nodes reach the API through the private endpoint.
- **Encryption:** Kubernetes secrets are envelope-encrypted with a customer managed KMS key. Its deletion window is 7 days instead of the module default of 30.
- **Logs:** `api`, `audit`, `authenticator`, `controllerManager` and `scheduler` logs go to CloudWatch Logs with 7-day retention instead of the module default of 90.
- **Upgrade policy:** `STANDARD`, so the cluster never enters paid extended support without a deliberate change.

## System node group

Karpenter must not run on capacity it manages, because it could then consolidate the node it runs on. A small managed node group therefore hosts the controller and CoreDNS:

- 2 x `t4g.medium` (Graviton), minimum 2, maximum 3.
- Label `karpenter.sh/controller=true`, which the Karpenter Helm values use as a node selector.
- Taint `CriticalAddonsOnly=true:NoSchedule`, so test workloads never land here. CoreDNS and the Karpenter controller tolerate it.
- IMDSv2 required with a hop limit of 1, encrypted gp3 root volume, SSM managed instance policy.

## Karpenter controller

| Setting | Value | Reason |
|---|---|---|
| Version | 1.16.0 | Latest stable release. Kubernetes 1.37 needs Karpenter 1.15 or later |
| Namespace | `kube-system` | Follows the Karpenter getting started guide for EKS |
| Replicas | 2 (chart default) | Leader election, one active controller |
| Credentials | EKS Pod Identity | No OIDC provider or IRSA annotations. IRSA is disabled in the EKS module |
| `AWS_REGION` environment variable | Set explicitly | The hop limit of 1 blocks pod access to instance metadata, so the region cannot be discovered there |
| `dnsPolicy` | `Default` | Karpenter can start before CoreDNS is available |
| Resources | 250m CPU and 512 MiB requested, 1 GiB memory limit | Fits two replicas on the system nodes with room for CoreDNS |
| Feature gates | `nodeRepair`, `nodeOverlay`, `staticCapacity`, `capacityBuffer`, `spotToSpotConsolidation` | Alpha features shown by scenarios 03 and 08 to 11 |

The CRD chart is a separate Helm release, installed first, so CRD upgrades are explicit. The controller release skips CRDs.

## IAM

| Role | Trusted by | Purpose |
|---|---|---|
| `<cluster>-karpenter-controller` | EKS Pod Identity (`pods.eks.amazonaws.com`) | Launch and terminate instances, manage instance profiles, read the SQS queue, read pricing and SSM parameters. Attached as an inline policy because it exceeds the 6,144-character limit of a customer managed policy |
| `<cluster>-karpenter-node` | EC2 | Node role for Karpenter instances, with the `AmazonEKSWorkerNodePolicy`, `AmazonEKS_CNI_Policy`, `AmazonEC2ContainerRegistryPullOnly` and `AmazonSSMManagedInstanceCore` policies |
| `<cluster>-system-node` | EC2 | Node role for the system node group |
| `<cluster>-vpc-flow-log` | VPC flow logs | Write flow logs to CloudWatch Logs |
| `<cluster>-fis` | AWS FIS, limited to this account | Send Spot interruption notices, only to instances tagged `kubernetes.io/cluster/<cluster>=owned` |

The node role name is fixed (no random suffix) because the EC2NodeClass references it by name. The controller policy from the Karpenter submodule scopes `iam:PassRole` to the node role and scopes instance actions to resources tagged for this cluster.

## Interruption handling

![Interruption handling sequence: EC2 sends a Spot interruption warning to EventBridge, a rule forwards it to the SQS queue, Karpenter receives it by long polling, taints and drains the node, launches replacement capacity and terminates the interrupted instance after the pods are rescheduled](images/interruption-handling.png)

EventBridge rules forward five event types to the queue: Spot interruption warnings, EC2 instance rebalance recommendations, instance state changes, Capacity Reservation interruption warnings and AWS Health events. The queue uses SQS managed encryption and a policy that accepts messages only from EventBridge and SQS. Scenario 07 triggers the flow with AWS FIS.

## Node configuration

The `default` EC2NodeClass:

- AMI: AL2023 pinned with an alias such as `al2023@v20261216`. Using `al2023@latest` would roll every node whenever AWS publishes an AMI. A pinned alias makes AMI changes deliberate, and scenario 05 shows how a change rolls out through drift.
- Subnets and security groups: selected by the tag `karpenter.sh/discovery=<cluster>`.
- Metadata: IMDSv2 required, hop limit 1, so pods cannot use the node role credentials.
- Storage: 20 GiB encrypted gp3 root volume.
- Tags: `Project`, `Environment`, `ManagedBy` and `Cluster`. Karpenter adds its own tags, including `karpenter.sh/nodepool` and `kubernetes.io/cluster/<cluster>`.

The `general` NodePool:

- amd64 and arm64, Spot and on-demand, instance categories c, m and r, generation 6 or newer, up to 16 vCPUs.
- At least five instance families in every launch request (`minValues`), which keeps Spot diversity high. The broad requirements also give single-node Spot-to-Spot consolidation (alpha) the 15 cheaper instance types it needs.
- `expireAfter: 168h` and `terminationGracePeriod: 1h`.
- Consolidation `WhenEmptyOrUnderutilized` after 1 minute, with a budget of 20% of nodes.
- Limits of 64 vCPUs and 256 GiB memory to cap spend.

## Test isolation

Every scenario except 01 to 03 creates its own NodePool with a taint `scenario=<name>:NoSchedule` and a matching label. Test pods tolerate the taint and select the label. This keeps each scenario's nodes separate, so a scenario cannot move pods of another one, and the clean-up of one NodePool cannot affect the rest. All test pods run in the `karpenter-tests` namespace, which enforces the `restricted` Pod Security Standards profile.

## Naming and tagging

- Resource names start with the cluster name, so several environments can share an account.
- The AWS provider applies `Project`, `Cluster`, `Environment`, `ManagedBy` and `Repository` tags to every resource Terraform creates.
- Karpenter-launched instances, volumes and launch templates carry `kubernetes.io/cluster/<cluster>=owned`. The root volumes of the system node group do not inherit the provider tags, and EKS tags them with `eks:cluster-name` instead. `make verify-clean` uses all three tags to find leftovers.

## Design decisions

| Decision | Alternative | Reason |
|---|---|---|
| Self-managed Karpenter | EKS Auto Mode | Shows controller configuration, IAM, interruption handling and alpha features that Auto Mode does not expose |
| Karpenter custom resources applied with `kubectl` | Terraform `kubernetes_manifest` | `kubernetes_manifest` needs the CRDs at plan time, which breaks a single-apply build. Scenarios also need to change these resources during tests |
| EKS Pod Identity | IRSA | No OIDC provider to manage, simpler trust policy, recommended by AWS for new clusters |
| S3 native lockfile | DynamoDB lock table | Supported since Terraform 1.10, one fewer resource |
| State bucket created by a script | Bucket in the same Terraform root | The bucket must exist before `terraform init`, and `terraform destroy` must never delete its own state |
| Modules pinned to exact versions | `~>` constraints | The lock file pins providers but not modules |
| Single NAT gateway | One per Availability Zone | Enough for a short-lived test environment, see [Network](#network) |
| Short-lived environment | Long-running cluster | The goal is to test Karpenter features, then remove every resource |
