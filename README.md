<p align="center">
  <img src="docs/images/technologies.png" alt="Amazon EKS, Karpenter, Terraform, Kubernetes, Helm and GitHub Actions">
</p>

<h1 align="center">Amazon EKS Autoscaling with Karpenter and Terraform</h1>

<p align="center">
  <a href="https://github.com/danlix2000/eks-karpenter-terraform/actions/workflows/ci.yaml"><img src="https://github.com/danlix2000/eks-karpenter-terraform/actions/workflows/ci.yaml/badge.svg" alt="CI"></a>
  <a href="https://docs.aws.amazon.com/eks/"><img src="https://img.shields.io/badge/Amazon%20EKS-1.37-FF9900" alt="Amazon EKS 1.37"></a>
  <a href="https://karpenter.sh"><img src="https://img.shields.io/badge/Karpenter-v1.16.0-5C61AE" alt="Karpenter v1.16.0"></a>
  <a href="https://developer.hashicorp.com/terraform"><img src="https://img.shields.io/badge/Terraform-%3E%3D%201.10-7B42BC" alt="Terraform 1.10 or later"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/Licence-MIT-blue" alt="Licence: MIT"></a>
</p>

**A reference implementation of dynamic Kubernetes node provisioning and intelligent workload capacity management on Amazon EKS using Karpenter and Terraform.** The project demonstrates automated AWS infrastructure provisioning, flexible instance selection, Spot and On-Demand capacity management, Graviton workloads, node consolidation, disruption management and automated node lifecycle operations.

Eleven scenarios validated on AWS demonstrate Karpenter's provisioning, scaling, workload scheduling and resilience capabilities.

## Contents

- [Objectives](#objectives)
- [Architecture](#architecture)
- [Technology stack](#technology-stack)
- [Infrastructure design](#infrastructure-design)
- [Karpenter capabilities](#karpenter-capabilities)
- [Validated test results](#validated-test-results)
- [Getting started](#getting-started)
- [Repository structure](#repository-structure)
- [Documentation](#documentation)
- [Cleanup](#cleanup)
- [Production considerations](#production-considerations)
- [Licence](#licence)

## Objectives

- **Match capacity to demand.** Karpenter launches nodes that fit the waiting pods and removes nodes that are no longer needed. No workload node group has to be sized in advance.
- **Use Amazon EC2 flexibly.** One NodePool covers Spot and On-Demand capacity, Graviton and AMD64 processors, and many instance families.
- **Control the node lifecycle.** Consolidation, AMI updates, expiration and interruptions follow defined rules with known effects on the workloads.
- **Protect shared AWS accounts.** Every command verifies the account, the region, the Terraform state and the cluster before it changes anything.
- **Measure the behaviour.** Each capability has a repeatable scenario with checks and recorded results.

## Architecture

![Architecture: Terraform state in Amazon S3, the EKS control plane, a VPC with a system node group that runs Karpenter, workload nodes launched through Amazon EC2 Fleet, and interruption events delivered through Amazon EventBridge and Amazon SQS](docs/images/architecture.png)

A managed node group with two small Graviton instances runs the Karpenter controller and CoreDNS. Karpenter launches all other nodes directly through Amazon EC2 Fleet. These nodes belong to no Auto Scaling group and are not part of the Terraform state. The [architecture guide](docs/architecture.md) explains the components, the network, the IAM roles and the design decisions.

> [!IMPORTANT]
> One NAT gateway serves all three Availability Zones, and the public Kubernetes API endpoint accepts a single IP address. These choices suit a small environment with one operator. Review the [production considerations](#production-considerations) before you reuse the design.

## Technology stack

| Responsibility | Technologies |
|---|---|
| Container platform | Amazon EKS, managed node group, EKS add-ons |
| Node provisioning | Karpenter, Amazon EC2 Fleet, Amazon Linux 2023 |
| Infrastructure as code | Terraform, Helm, `terraform-aws-modules` for Amazon EKS and Amazon VPC |
| Identity and encryption | AWS IAM, EKS Pod Identity, EKS access entries, AWS KMS |
| Interruption events and fault injection | Amazon EventBridge, Amazon SQS, AWS FIS |
| Terraform state | Amazon S3 with native state locking |
| Logs and node access | Amazon CloudWatch Logs, AWS Systems Manager |
| Workflow automation | GNU Make, Bash, AWS CLI, `kubectl` |
| Continuous integration | GitHub Actions, TFLint, Trivy, Checkov, Gitleaks, ShellCheck, kubeconform |

## Infrastructure design

| Area | Design |
|---|---|
| Network | VPC with private, public and intra subnets in three Availability Zones, one NAT gateway and VPC flow logs |
| Control plane | Kubernetes 1.37, private endpoint for the nodes, restricted public endpoint for the operator, KMS encryption of Kubernetes secrets, all five log types |
| Access | EKS access entries for the cluster, AWS Systems Manager for the nodes. No `aws-auth` ConfigMap and no SSH keys |
| System nodes | Two `t4g.medium` instances with the taint `CriticalAddonsOnly` for Karpenter and CoreDNS |
| Workload nodes | Launched only by Karpenter, with a pinned AL2023 release, IMDSv2 and encrypted volumes |
| Karpenter permissions | EKS Pod Identity with a policy that is limited to the resources of this cluster |
| Terraform state | Versioned, encrypted and reachable only over TLS, with a separate key for each region and cluster |

Terraform creates the AWS resources and installs the Karpenter controller. The EC2NodeClass and the NodePool follow in a separate step, because they need the CRDs of the controller.

![Workflow of provisioning and cleanup: state bucket, initialisation, saved plan, verified apply, Karpenter resources and scenarios, followed by the ordered removal of nodes and infrastructure](docs/images/terraform-workflow.png)

Several deployments and unrelated projects can share an AWS account. The scripts therefore read their target from `config.env`, verify the ownership of the state, the cluster and the plan, and stop when a check fails or cannot be completed. The [operations guide](docs/operations.md#safeguards) lists all safeguards.

## Karpenter capabilities

### Provisioning

![Node provisioning workflow: unschedulable pods, scheduling simulation, NodeClaim, Amazon EC2 Fleet, new node and running pods](docs/images/provisioning-workflow.png)

- **Dynamic NodePools** have no node count. Karpenter creates a NodeClaim, and with it an instance, when pods do not fit on the existing nodes.
- **Instance selection** follows the resource requests and scheduling rules of the pods. Every launch request contains at least five instance families, which increases the chance of available capacity.
- **Spot and On-Demand** capacity share one NodePool. Karpenter prefers Spot where the pod allows it, and a pod can require On-Demand.
- **Graviton and AMD64** workloads share one NodePool and one EC2NodeClass. Karpenter launches the architecture that the pod selects.

### Node lifecycle and disruption

![Voluntary disruption waits for pod protections, budgets and replacement nodes, while forceful disruption starts to drain the node at once](docs/images/disruption-lifecycle.png)

| Capability | Behaviour | Class |
|---|---|---|
| Consolidation | Removes empty nodes and moves pods to less or lower-priced capacity | Voluntary |
| Drift | Replaces nodes after a change to the AMI or the node configuration | Voluntary |
| Node repair (alpha) | Replaces nodes that stay unhealthy | Voluntary |
| Expiration | Drains nodes that have reached their maximum age | Forceful |
| Interruption handling | Drains nodes after a Spot interruption warning or an AWS Health event | Forceful |

Disruption budgets limit how many nodes are disrupted voluntarily at the same time. Neither they nor PodDisruptionBudgets nor the annotation `karpenter.sh/do-not-disrupt` protect a pod from every event. The [configuration guide](docs/karpenter-configuration.md#disruption) explains which protection applies in which case.

### Experimental features

Five alpha features are enabled for their scenarios: Spot-to-Spot consolidation, CapacityBuffer, static NodePools, NodeOverlay and node repair. Their API and behaviour can change in every minor release. They need a separate [evaluation](docs/production.md#experimental-features) before production use.

### Self-managed Karpenter and EKS Auto Mode

EKS Auto Mode also uses Karpenter, but AWS operates it as part of the service. This implementation installs Karpenter itself to control its version, features and node configuration.

| Aspect | <img src="docs/images/amazon-eks.png" alt="" height="36"><br>EKS Auto Mode | <img src="docs/images/karpenter-logo.png" alt="" height="36"><br>Self-managed Karpenter |
|---|---|---|
| Controller | Operated and updated by AWS outside the cluster | Runs in the cluster, in a version that you select and upgrade |
| Features | Selected by AWS | All features of the installed version, including alpha feature gates |
| Node image | Bottlerocket, selected by AWS | Selected in the EC2NodeClass, here a pinned AL2023 release |
| Node access | No SSH and no Systems Manager | AWS Systems Manager |
| Node lifetime | 21 days at most | Defined by `expireAfter`, here 168 hours |
| Other components | Pod networking, load balancing, block storage and Pod Identity are included | EKS add-ons, IAM roles and the interruption queue are managed with Terraform |

EKS Auto Mode suits teams that want AWS to operate the nodes and their core components. Self-managed Karpenter suits teams that need this control and accept the additional operation.

## Validated test results

All eleven scenarios passed on a real EKS cluster with Karpenter v1.16.0 and Kubernetes 1.37 in us-east-1:

| Scenario | Recorded result |
|---|---|
| [01 Provisioning](docs/testing.md#01-provisioning) | Ten pods ran on one new node 44 seconds after the scale-up |
| [02 Spot and Graviton](docs/testing.md#02-spot-and-graviton) | arm64, amd64 and On-Demand pods ran on matching nodes after 51 seconds |
| [03 Consolidation](docs/testing.md#03-consolidation) | A node with 16 vCPUs was replaced by one with 4 vCPUs, starting 82 seconds after the scale-down |
| [04 Disruption budgets](docs/testing.md#04-disruption-budgets) | A scheduled budget held all disruption, then five nodes were replaced one at a time in 292 seconds |
| [05 Drift](docs/testing.md#05-drift) | A new AMI reached three nodes, one at a time, in 179 seconds |
| [06 Expiration](docs/testing.md#06-expiration) | A node expired after 600 seconds and was removed 301 seconds later, in spite of a blocking PodDisruptionBudget |
| [07 Spot interruption](docs/testing.md#07-spot-interruption) | The pods ran on a replacement node 53 seconds after Karpenter handled the warning |
| [08 CapacityBuffer](docs/testing.md#08-capacitybuffer-alpha) (alpha) | New pods ran on spare nodes after 12 seconds, and Karpenter refilled the buffer |
| [09 Static capacity](docs/testing.md#09-static-capacity-alpha) (alpha) | A third node was ready 44 seconds after the scale-up, and the limit stopped the pool at four nodes |
| [10 NodeOverlay](docs/testing.md#10-nodeoverlay-alpha) (alpha) | A changed price assumption moved a pod from `c6a.large` to `m7i.large` within 86 seconds |
| [11 Node repair](docs/testing.md#11-node-repair-alpha) (alpha) | A failed node was repaired after the toleration of 30 minutes and removed 31 seconds later |

Terraform created 99 resources, and a second plan showed no changes. The teardown destroyed all of them, and all 18 checks for remaining resources passed.

> [!NOTE]
> These values come from one recorded run per scenario. They are observations and not service levels. The safeguards of the scripts and the separate state keys were added after these runs and have been validated [offline](docs/testing.md#offline-validation) only. The [testing guide](docs/testing.md) contains the steps, the output and the conditions that have not been tested.

## Getting started

The deployment needs Linux, an AWS account and the tools listed in the [implementation guide](docs/implementation-guide.md#1-prerequisites). It creates billable AWS resources.

```bash
git clone https://github.com/danlix2000/eks-karpenter-terraform.git
cd eks-karpenter-terraform
cp config.env.example config.env
```

Set `AWS_ACCOUNT_ID` in `config.env` and sign in with the AWS CLI profile named there. Then create the deployment and run the first scenario:

```bash
make bootstrap
make preflight
make init
make plan
make apply
make karpenter
make test SCENARIO=01-provisioning
```

Review the plan before you apply it. The [implementation guide](docs/implementation-guide.md) describes every step, the expected results and all scenarios.

The tests of the safeguards and of the Terraform module need neither an AWS account nor a cluster:

```bash
make test-guards
make test-terraform
```

## Repository structure

```text
.
├── .github/workflows/     Static checks, security scans and offline tests
├── docs/                  Guides, diagrams and screenshots
├── kubernetes/
│   ├── karpenter/         EC2NodeClass and NodePool templates
│   └── workloads/         Test namespace and shared test workload
├── scripts/               Deployment, verification, cleanup and local checks
├── terraform/             Root module: network, EKS, Karpenter, event routing and FIS
│   └── tests/             Tests of the module with mocked providers
├── tests/
│   ├── guards/            Offline tests of the safeguards
│   └── scenarios/         Eleven validation scenarios with their manifests
├── config.env.example     Template for the deployment settings
└── Makefile               Entry point of all workflows
```

Git ignores `config.env`, the backend configuration, saved plans, kubeconfig files and scenario logs, because they contain details of the deployment.

## Documentation

| Guide | Content |
|---|---|
| [Architecture](docs/architecture.md) | Components, network, access, IAM roles and design decisions |
| [Implementation](docs/implementation-guide.md) | Complete procedure from the prerequisites to the verified cleanup |
| [Karpenter configuration](docs/karpenter-configuration.md) | Behaviour, settings and limitations of each feature |
| [Testing](docs/testing.md) | Scenarios, recorded results and validation coverage |
| [Operations](docs/operations.md) | Commands, safeguards, Terraform state, updates, monitoring and CI |
| [Production considerations](docs/production.md) | Recommended settings, workload requirements and limitations |
| [Cleanup](docs/cleanup.md) | Ordered removal, verification, retained resources and recovery |
| [Troubleshooting](docs/troubleshooting.md) | Messages of the scripts and common faults |

## Cleanup

Karpenter launches instances that Terraform does not know. `make destroy` therefore removes the workloads and the Karpenter nodes first, then the Terraform resources, and finally verifies the result:

```bash
make destroy-preview
make destroy
```

The preview changes nothing. `make destroy` shows the same list and continues only after a confirmation. Do not run `terraform destroy` directly. The state bucket remains, and the [cleanup guide](docs/cleanup.md#retained-resources) explains how to remove it safely.

## Production considerations

The implementation has been validated with small workloads in one cluster. It is a starting point and not a finished production platform. The most important limitations are:

- **Network:** one NAT gateway serves three zones. If its zone fails, all nodes lose outbound access, and Karpenter cannot launch new ones.
- **Access:** the API endpoint is public for one IP address, and the identity that runs Terraform becomes cluster administrator. Minimum AWS permissions have not been determined.
- **Disruption:** Spot interruptions, expiration and hardware faults end pods in spite of budgets and annotations. Availability needs several replicas in different zones.
- **Experimental features:** all five alpha feature gates are enabled for the whole cluster.
- **Operation:** there is no monitoring stack, no backup and no test of version upgrades or large clusters.

The [production guide](docs/production.md) lists all limitations with their consequences and alternatives.

## Licence

Released under the [MIT License](LICENSE).
