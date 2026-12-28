<p align="center">
  <img src="docs/images/karpenter-wordmark.png" alt="Karpenter" width="400">
</p>

<h1 align="center">EKS Karpenter Terraform</h1>

<p align="center">
  <a href="https://github.com/danlix2000/eks-karpenter-terraform/actions/workflows/ci.yaml"><img src="https://github.com/danlix2000/eks-karpenter-terraform/actions/workflows/ci.yaml/badge.svg" alt="CI"></a>
  <a href="https://developer.hashicorp.com/terraform"><img src="https://img.shields.io/badge/Terraform-%3E%3D%201.10-7B42BC?logo=terraform&amp;logoColor=white" alt="Terraform"></a>
  <a href="https://karpenter.sh"><img src="https://img.shields.io/badge/Karpenter-v1.16.0-2E7D32" alt="Karpenter"></a>
  <a href="https://docs.aws.amazon.com/eks/"><img src="https://img.shields.io/badge/Amazon%20EKS-1.37-FF9900" alt="Amazon EKS"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/Licence-MIT-blue" alt="Licence: MIT"></a>
</p>

**A hands-on test lab for [Karpenter](https://karpenter.sh) v1.16 on Amazon EKS.** Terraform builds the cluster, Karpenter supplies all workload capacity, and eleven scripted scenarios test its features one at a time: provisioning, Spot and Graviton, consolidation, disruption budgets, drift, expiration, Spot interruption handling, and the alpha features CapacityBuffer, static capacity, NodeOverlay and node repair. Each scenario measures what Karpenter does, checks the result and records the output. All eleven passed on AWS ([Karpenter features tested](#karpenter-features-tested)), and the environment was destroyed afterwards so that nothing billable was left running.

This is the 2026 rebuild of [EKS_Karpenter_Terraform](https://github.com/danlix2000/EKS_Karpenter_Terraform), first written in 2022 for Karpenter v0.6.

## Contents

- [Karpenter features tested](#karpenter-features-tested)
- [Karpenter in production](#karpenter-in-production)
- [What changed since 2022](#what-changed-since-2022)
- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [Step-by-step deployment](#step-by-step-deployment)
- [Destroy the environment](#destroy-the-environment)
- [Security](#security)
- [Project structure](#project-structure)
- [Documentation](#documentation)
- [Licence](#licence)

## Karpenter features tested

Each feature has a test scenario in [tests/scenarios/](tests/scenarios/). The steps, expected results and the output of every scenario are in [docs/testing.md](docs/testing.md), and [docs/karpenter-features.md](docs/karpenter-features.md) explains how each feature is configured. The scenarios ran with Karpenter v1.16.0 and Kubernetes 1.37 in us-east-1.

| # | Feature | What the scenario tests | Recorded result |
|---|---|---|---|
| [01](docs/testing.md#01-provisioning) | Provisioning | Pending pods trigger right-sized nodes, and the time until they run is measured | 10 pending pods ran on one new `c7g.4xlarge` Spot node 44 seconds after the scale-up |
| [02](docs/testing.md#02-spot-and-graviton) | Spot and Graviton | Spot is preferred with on-demand fallback, one NodePool serves amd64 and arm64 | arm64, amd64 and on-demand pods were placed by their node selectors and all ran after 51 seconds |
| [03](docs/testing.md#03-consolidation) | Consolidation (Spot-to-Spot is alpha) | Empty and underutilised nodes are removed or replaced with cheaper ones | A `c7g.4xlarge` was replaced with a cheaper `c6a.xlarge` (Spot-to-Spot) 82 seconds after the scale-down |
| [04](docs/testing.md#04-disruption-budgets) | Disruption budgets | Budgets cap concurrent disruption, `karpenter.sh/do-not-disrupt` blocks voluntary disruption | A scheduled budget held all drift, then five nodes were replaced one at a time in 292 seconds. The `do-not-disrupt` node was not touched |
| [05](docs/testing.md#05-drift) | Drift | Changing the AMI alias replaces nodes within budget limits | Changing the AMI alias to `al2023@v20261220` replaced the nodes one at a time in 179 seconds |
| [06](docs/testing.md#06-expiration) | Expiration | `expireAfter` replaces nodes at end of life, `terminationGracePeriod` bounds drain time | The node expired after 600 seconds, and `terminationGracePeriod` ended its drain 301 seconds later, despite a blocking PodDisruptionBudget |
| [07](docs/testing.md#07-spot-interruption) | Spot interruption | An FIS interruption is handled through SQS: cordon, drain and replace before EC2 reclaims the instance | Karpenter handled the FIS interruption 13 seconds after the experiment started, and the pods ran on a replacement Spot node after 69 seconds |
| [08](docs/testing.md#08-capacitybuffer-alpha) | CapacityBuffer (alpha) | Spare capacity is kept ready and refilled after workloads consume it | Pods started on the three buffer nodes 12 seconds after the scale-up, without an instance launch, and the buffer was refilled with three new nodes 57 seconds after the scale-up |
| [09](docs/testing.md#09-static-capacity-alpha) | Static capacity (alpha) | A NodePool with `replicas` keeps a fixed node count and scales with `kubectl scale` | The NodePool kept two empty nodes, `kubectl scale` added a node in 44 seconds, and `limits.nodes` stopped a scale to five replicas at four nodes |
| [10](docs/testing.md#10-nodeoverlay-alpha) | NodeOverlay (alpha) | A price overlay changes which instance types Karpenter selects | Lowering the simulated price of `m7i` by 60% made consolidation move the pod from a `c6a.large` to an `m7i.large` within 86 seconds |
| [11](docs/testing.md#11-node-repair-alpha) | Node repair (alpha) | An unhealthy node is replaced after its toleration period | A node whose kubelet was stopped was repaired 30 minutes and 1 second after `Ready` turned `Unknown`, and removed 31 seconds later |

Alpha features are enabled through Karpenter feature gates for this demonstration only. Their APIs can change between minor releases and they are not recommended for production clusters.

The deployment created 99 Terraform resources in about 17 minutes, including 11 minutes for the EKS cluster, and the smoke test pod ran on a new Graviton Spot node 43 seconds after the scale-up ([docs/deployment.md](docs/deployment.md)). The teardown took 16 minutes, and `make verify-clean` passed all 18 checks ([docs/cleanup.md](docs/cleanup.md)).

### Example output

Scenario 01 scales a Deployment to 10 pending pods. Its output shows the measured values as `RESULT` lines, the node Karpenter chose, the checks and the Karpenter log.

```text
== Scale inflate to 10 replicas
deployment.apps/inflate scaled
RESULT pending_to_first_nodeclaim_seconds=2
RESULT pending_to_all_pods_running_seconds=44

== Result
NAME                         STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-46-17.ec2.internal   Ready    c7g.4xlarge     spot            arm64   us-east-1c
RESULT nodeclaims=1
RESULT instance_types=c7g.4xlarge x1
RESULT capacity_types=spot x1
RESULT architectures=arm64 x1
PASS all 10 pods are running
PASS all pods run on nodes from NodePool general

== Karpenter log
INFO computed new nodeclaim(s) to fit pod(s)
INFO found provisionable pod(s)
INFO created nodeclaim nodepool=general nodeclaim=general-dbpd6
INFO launched nodeclaim nodeclaim=general-dbpd6 instance-type=c7g.4xlarge
INFO registered nodeclaim nodeclaim=general-dbpd6 node=ip-10-0-46-17.ec2.internal
INFO initialized nodeclaim nodeclaim=general-dbpd6 node=ip-10-0-46-17.ec2.internal
```

### Screenshots

Scenario 11 in the EKS console, 18 minutes after the kubelet was stopped on one node. The Compute tab counts one node health issue: the broken node reports `Unknown`, and the fourth `repair` node runs the pod that Kubernetes evicted from it.

![EKS console Compute tab during scenario 11: one repair node reports Unknown, three repair nodes and two system nodes are Ready](docs/images/11-node-repair-nodes.png)

The events of the broken node show Karpenter recording `Ready` and the pressure conditions changing to `Unknown` with the reason `NodeStatusUnknown`, which the repair policy acts on after 30 minutes. The `InvalidDiskCapacity` warning at kubelet start is a harmless startup message that also appears on healthy nodes.

![Events of the broken node in the EKS console: Ready and the pressure conditions change to Unknown with the reason NodeStatusUnknown](docs/images/11-node-repair-events.png)

## Karpenter in production

The tests show the behaviour that makes Karpenter a good fit for production clusters:

- **Fast, right-sized scale-up:** Karpenter launches instances that match the pending pods through the EC2 Fleet API, with no node groups to size in advance. Ten pods ran on one new node 44 seconds after the scale-up.
- **Fewer node groups:** one NodePool serves amd64 and arm64, Spot and on-demand, across many instance families.
- **Efficient compute:** Spot-first capacity, Graviton and consolidation keep the cluster close to what the workloads request. A 16-vCPU node was replaced with a 4-vCPU node 82 seconds after the scale-down.
- **Safe node updates:** drift rolls out a new AMI within disruption budgets, scheduled budgets block disruption in maintenance windows, and `karpenter.sh/do-not-disrupt` protects critical pods.
- **Bounded node lifetime:** `expireAfter` and `terminationGracePeriod` guarantee that nodes are retired on schedule for patching, even when a PodDisruptionBudget blocks the drain.
- **Spot resilience:** interruption warnings arrive through SQS, and the pods ran on a replacement node 69 seconds after the FIS experiment started, within the two-minute warning.

[docs/production.md](docs/production.md) maps each result to a production need and lists the recommended baseline, the workload requirements, day-2 operations and the changes from this demonstration for a long-running cluster.

## What changed since 2022

| Area | 2022 version | This version |
|---|---|---|
| Karpenter | v0.6.3 | v1.16.0 |
| Karpenter API | `v1alpha5` Provisioner | `karpenter.sh/v1` NodePool and `karpenter.k8s.aws/v1` EC2NodeClass |
| Kubernetes | 1.22 | 1.37 |
| EKS module | `terraform-aws-modules/eks` below v18 | v21 with the `karpenter` submodule |
| Controller credentials | IRSA | EKS Pod Identity |
| Cluster access | `aws-auth` ConfigMap | EKS access entries |
| Node access | SSH key pair | SSM Session Manager |
| Interruption handling | None | SQS queue fed by EventBridge rules |
| Capacity | On-demand only | Spot first with on-demand fallback, amd64 and arm64 (Graviton) |
| Scale-down | `ttlSecondsAfterEmpty` | Consolidation, disruption budgets, drift and expiration |
| Terraform state | Terraform Cloud with static access keys | S3 backend with native locking and short-lived AWS credentials |
| Quality gates | None | `terraform validate`, TFLint, Trivy, Checkov, kubeconform and ShellCheck in CI |
| Teardown | `terraform destroy` | Ordered teardown with verification that no resources remain |

## Architecture

![Architecture diagram: Karpenter runs on the system node group, watches the EKS control plane for pending pods, launches Spot and on-demand nodes through the EC2 Fleet API and reads the interruption events that EventBridge forwards to SQS](docs/images/architecture.png)

- **Network:** a VPC across three Availability Zones. Private subnets hold the nodes, public subnets hold the NAT gateway and load balancers, and intra subnets hold the EKS control plane network interfaces.
- **Control plane:** EKS 1.37 with authentication mode `API`, control plane logging and envelope encryption of Kubernetes secrets with KMS.
- **System node group:** two Graviton `t4g.medium` nodes, tainted `CriticalAddonsOnly`, run Karpenter and CoreDNS. Karpenter never manages the nodes it runs on.
- **Karpenter:** installed in `kube-system` from the `karpenter-crd` and `karpenter` Helm charts. It authenticates with EKS Pod Identity and receives EC2 interruption, rebalance, state change and health events through SQS.
- **Workload nodes:** launched only by Karpenter, from AL2023 AMIs pinned by alias, with IMDSv2 enforced and encrypted gp3 volumes.

Design decisions and trade-offs are explained in [docs/architecture.md](docs/architecture.md).

### Why self-managed Karpenter

EKS Auto Mode builds on Karpenter, with AWS running the autoscaling and other core components for you. This project installs Karpenter directly to show and test the parts that Auto Mode manages.

| <img src="docs/images/amazon-eks.png" alt="Amazon EKS" height="40"><br>EKS Auto Mode | <img src="docs/images/karpenter-logo.png" alt="Karpenter" height="40"><br>Self-managed Karpenter (this project) |
|---|---|
| AWS runs Karpenter-based autoscaling outside the cluster and keeps it up to date | The controller runs in the cluster, installed with Helm at a version you choose |
| AWS decides which Karpenter features and settings are available | Any feature gate can be enabled, including the alpha features tested in scenarios 08 to 11 |
| Nodes use AWS-managed Bottlerocket AMIs, with no SSH or SSM access | The EC2NodeClass selects the AMI. This project pins AL2023 and reaches nodes through SSM |
| Nodes are replaced after at most 21 days | Node lifetime is set by `expireAfter`, 168 hours in this project |
| Networking, load balancing, cluster DNS and block storage are core components managed by AWS | IAM, Pod Identity, the interruption queue and the cluster add-ons are created with Terraform |

Auto Mode suits teams that want AWS to operate the compute layer. Self-managed Karpenter suits teams that need control over its version, features and node configuration.

## Prerequisites

**AWS**

- An AWS account, ideally a sandbox account, with permissions to create S3, VPC, EKS, IAM, EC2, KMS, SQS, EventBridge, CloudWatch Logs and FIS resources, and to run SSM commands.
- The EC2 Spot service-linked role. [Step 4](#4-create-the-ec2-spot-service-linked-role) creates it in accounts that have never used Spot.
- An AWS CLI profile named `karpenter`. Any credential source works. Temporary credentials from `aws login` or IAM Identity Center are recommended over access keys.

**Tools**

| Tool | Minimum version | Tested with |
|---|---|---|
| Terraform | 1.10 | 1.17.3 |
| AWS CLI | 2.x, 2.32 for `aws login` | 2.34.29 |
| kubectl | 1.36 | 1.37.1 |
| GNU Make | 4.x | 4.3 |
| jq | 1.6 | 1.6 |
| envsubst (GNU gettext) | 0.21 | 0.21 |
| curl | Any | 7.81 |

Optional:

- `make lint` needs TFLint, Trivy, Checkov, ShellCheck and kubeconform, plus Helm and yq to generate the Karpenter schemas for kubeconform.
- pre-commit runs the formatting, Terraform and ShellCheck checks before each commit.
- [eks-node-viewer](https://github.com/awslabs/eks-node-viewer) gives a live view of the nodes during tests.

## Quick start

For readers who already have the prerequisites in place:

```bash
git clone https://github.com/danlix2000/eks-karpenter-terraform.git
cd eks-karpenter-terraform
make bootstrap
make preflight
make init
make plan
make apply
make kubeconfig
make karpenter
make test SCENARIO=01-provisioning
make destroy
make verify-clean
```

## Step-by-step deployment

Deployment, tests and teardown run through the Makefile, and [docs/scripts.md](docs/scripts.md) explains what each script behind the targets does. The Makefile uses `AWS_PROFILE=karpenter`, `AWS_REGION=us-east-1` and `CLUSTER_NAME=eks-karpenter-demo` by default. Any of them can be overridden on the command line, for example `make plan CLUSTER_NAME=karpenter-lab`.

### 1. Clone the repository

```bash
git clone https://github.com/danlix2000/eks-karpenter-terraform.git
cd eks-karpenter-terraform
```

### 2. Configure the AWS profile

With your AWS Management Console credentials (temporary credentials, refreshed automatically):

```bash
aws login --profile karpenter
```

Or with IAM Identity Center:

```bash
aws configure sso --profile karpenter
aws sso login --profile karpenter
```

Confirm that the profile points at the intended account:

```bash
aws sts get-caller-identity --profile karpenter
```

An `aws login` session lasts up to 12 hours, and a full deploy, test and destroy session of this project takes about 2 hours 30 minutes. Sign in again before you start if the current session is more than 9 hours old.

### 3. Bootstrap the Terraform state backend

The state bucket is deliberately kept outside this Terraform code. This is the recommended practice because:

- The bucket must exist before `terraform init`, so the configuration that stores its state there cannot create it.
- `terraform destroy` can never delete the state it depends on.
- The bucket can be protected and audited independently of the environment.

[scripts/bootstrap-state.sh](scripts/bootstrap-state.sh) creates the bucket with the AWS CLI and writes the backend configuration for Terraform:

```bash
export AWS_PROFILE=karpenter
export AWS_REGION=us-east-1
./scripts/bootstrap-state.sh
```

The script:

1. Checks the AWS identity and stops if credential environment variables would override the profile.
2. Creates the bucket `eks-karpenter-tfstate-` followed by the account ID, unless it already exists in the account.
3. Enables versioning and default encryption, blocks all public access and adds a bucket policy that denies requests without TLS.
4. Adds a lifecycle rule that expires old state versions after 90 days.
5. Writes `terraform/backend.hcl` with the bucket name and region. The file is git-ignored because the bucket name contains the account ID.
6. Verifies every setting.

`make bootstrap` runs the same script. The script is idempotent, so running it again only reapplies the same settings. To verify the backend without changing anything:

```bash
./scripts/bootstrap-state.sh --check
```

State locking uses the S3 native lockfile (`use_lockfile = true`), so no DynamoDB table is needed. To use a different bucket name, set `TF_STATE_BUCKET` before running the script.

### 4. Create the EC2 Spot service-linked role

Karpenter launches Spot instances, which need the `AWSServiceRoleForEC2Spot` service-linked role. Accounts that have never used Spot do not have it yet:

```bash
aws iam create-service-linked-role --aws-service-name spot.amazonaws.com
```

If the role already exists, the command fails with an `InvalidInput` error, which is safe to ignore.

### 5. Run the preflight checks

```bash
make preflight
```

This read-only check covers:

- the required tools, and the minimum versions of Terraform, the AWS CLI and kubectl
- the AWS identity and region, and that no credential environment variables override the profile
- the state backend, with `scripts/bootstrap-state.sh --check`
- the Spot service-linked role
- standard support for the Kubernetes version and whether the cluster already exists
- the EC2 vCPU, VPC and Elastic IP quotas
- your public IP address, which becomes the only CIDR allowed to reach the public EKS API endpoint

### 6. Provision the infrastructure

```bash
make init
make plan
make apply
```

`make init` initialises Terraform with the generated `terraform/backend.hcl`. `make plan` writes a saved plan for review and `make apply` applies exactly that plan. The first apply takes about 17 minutes and creates:

- the VPC, subnets, NAT gateway and route tables
- the EKS cluster, managed add-ons and the system node group
- the Karpenter controller and node IAM roles, the Pod Identity association and the node access entry
- the SQS interruption queue and EventBridge rules
- the Karpenter CRDs and controller, installed with Helm
- the FIS experiment template for the Spot interruption scenario

The recorded deployment, with timings, health checks and the smoke test, is in [docs/deployment.md](docs/deployment.md).

### 7. Connect to the cluster

```bash
make kubeconfig
kubectl get nodes -L karpenter.sh/controller,kubernetes.io/arch
kubectl get pods -n kube-system -l app.kubernetes.io/name=karpenter
```

Expected result: two system nodes in the `Ready` state and two Karpenter pods in the `Running` state.

`make kubeconfig` writes `.kube/eks-karpenter-demo.config` for this project and also adds the cluster to `~/.kube/config` as the current context, so every terminal that uses `~/.kube/config` switches to this cluster. To keep a terminal on this cluster after you switch `~/.kube/config` back to another context, point `KUBECONFIG` at the project file:

```bash
export KUBECONFIG="$PWD/.kube/eks-karpenter-demo.config"
```

`make destroy` deletes the project file and removes the cluster from `~/.kube/config`.

### 8. Apply the Karpenter configuration

```bash
make karpenter
kubectl get ec2nodeclasses,nodepools
```

`make karpenter` renders the templates in `kubernetes/karpenter/` with values from the Terraform outputs and applies them. It then creates the `karpenter-tests` namespace and runs every scenario manifest through a server-side dry run, so the CRD validation rules are checked before the tests. Expected result: the `default` EC2NodeClass and the `general` NodePool both show `READY` as `True`.

### 9. Check that Karpenter launches a node

A one-pod smoke test confirms the path from a pending pod to a running node before the longer scenarios:

```bash
kubectl apply -f kubernetes/workloads/inflate.yaml
kubectl scale deployment inflate -n karpenter-tests --replicas=1
kubectl get nodeclaims -w
```

Within about a minute the NodeClaim shows `READY` as `True` and the pod runs, usually on a small Spot instance. Delete the Deployment, and Karpenter removes the empty node about two minutes later: one minute of `consolidateAfter`, then the drain and termination.

```bash
kubectl delete deployment inflate -n karpenter-tests
kubectl get nodeclaims -w
```

In the recorded run the pod ran on a Graviton `c7g.large` Spot instance 43 seconds after the scale-up, and the node was removed 118 seconds after the Deployment was deleted.

### 10. Run the test scenarios

Run one scenario at a time. Scenario names match the directories in `tests/scenarios/`. A scenario takes 3 to 34 minutes, and all eleven take about 1 hour 45 minutes:

```bash
make test-list
make test SCENARIO=01-provisioning
```

Each scenario applies its manifests, waits for the expected behaviour, records measurements as `RESULT` lines and checks as `PASS` or `FAIL` lines, then removes its resources. The full output is saved in `tests/results/`. To keep the resources for inspection:

```bash
KEEP_RESOURCES=true make test SCENARIO=01-provisioning
make test-cleanup SCENARIO=01-provisioning
```

Watch Karpenter in a second terminal:

```bash
export KUBECONFIG="$PWD/.kube/eks-karpenter-demo.config"
kubectl get nodeclaims -w
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter -f
eks-node-viewer --resources cpu,memory --extra-labels karpenter.sh/nodepool,karpenter.sh/capacity-type
```

Full instructions, expected results and the recorded output of every scenario are in [docs/testing.md](docs/testing.md).

## Destroy the environment

Karpenter launches EC2 instances that are not in Terraform state. If they are still running when Terraform deletes the VPC, the destroy fails and leaves billable resources behind. `make destroy` therefore tears down in a fixed order:

1. Delete the `karpenter-tests` namespace and any NodeOverlays.
2. Delete all NodePools and wait until no NodeClaims remain.
3. Delete the EC2NodeClasses while the Karpenter controller still runs, so that it removes the instance profiles it created.
4. Run `terraform destroy`.
5. Delete `.kube/eks-karpenter-demo.config` and remove the cluster from `~/.kube/config`.
6. Run `make verify-clean`.

```bash
make destroy
```

The script asks you to type the cluster name before it deletes anything. The teardown takes about 16 minutes. It stops before `terraform destroy` if it cannot read the Kubernetes API, so a failed call is never mistaken for a cluster without Karpenter nodes. Terraform uninstalls the Helm releases through the API endpoint, so the endpoint must still accept your IP address. If your IP has changed since the apply, run `make plan` and `make apply` first.

`make verify-clean` can also be run on its own at any time:

```bash
make verify-clean
```

It looks for the EKS cluster, EC2 instances, launch templates, EBS volumes, network interfaces, security groups, the VPC, NAT gateways, Elastic IPs, load balancers, the SQS queue, EventBridge rules, CloudWatch log groups, IAM roles, policies and instance profiles, FIS templates and KMS keys that belong to the cluster, and fails if any remain. An AWS CLI error, for example from an expired session, also fails the check. Resources that only the Resource Groups Tagging API still lists produce a warning, because that API can keep listing deleted resources for hours.

After the destroy, only these remain:

- the S3 state bucket, which is kept on purpose (see [step 3](#3-bootstrap-the-terraform-state-backend))
- the KMS key used for secrets encryption, scheduled for deletion after a 7-day waiting period, during which AWS does not charge for it
- local files that git ignores: the rendered manifests and schemas, any saved plan, the scenario logs in `tests/results/`, the Terraform provider cache and `terraform/backend.hcl`

Remove the rendered manifests, schemas, any saved plan and the scenario logs with:

```bash
make clean
rm -rf tests/results
```

The recorded teardown, with timings and the output of the clean-up check, is in [docs/cleanup.md](docs/cleanup.md).

### Delete the state bucket (optional)

Do this only after `make verify-clean` passes and the state is no longer needed. The bucket is versioned, so every object version and delete marker must be removed before the bucket can be deleted:

```bash
export AWS_PROFILE=karpenter
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
TF_STATE_BUCKET="eks-karpenter-tfstate-${ACCOUNT_ID}"

aws s3api delete-objects --bucket "${TF_STATE_BUCKET}" --delete "$(aws s3api list-object-versions \
  --bucket "${TF_STATE_BUCKET}" --output json \
  --query '{Objects: Versions[].{Key: Key, VersionId: VersionId}}')"

aws s3api delete-objects --bucket "${TF_STATE_BUCKET}" --delete "$(aws s3api list-object-versions \
  --bucket "${TF_STATE_BUCKET}" --output json \
  --query '{Objects: DeleteMarkers[].{Key: Key, VersionId: VersionId}}')"

aws s3api delete-bucket --bucket "${TF_STATE_BUCKET}"
```

If there are no delete markers, the second command returns a validation error, which is safe to ignore.

## Security

- Karpenter authenticates with EKS Pod Identity. The project stores no credentials.
- Cluster access uses EKS access entries. The `aws-auth` ConfigMap is not used.
- The public API endpoint accepts traffic only from the operator's IP address. Nodes run in private subnets.
- Nodes enforce IMDSv2 with a hop limit of 1 and use encrypted gp3 volumes.
- Kubernetes secrets are envelope-encrypted with a customer managed KMS key.
- There is no SSH access. Nodes are reached through SSM Session Manager.
- Control plane logs (all five types) and VPC flow logs are sent to CloudWatch Logs.
- Terraform state is versioned, encrypted and reachable over TLS only.
- Module, provider, chart and AMI versions are pinned.
- CI scans the Terraform code with Trivy and Checkov and validates the manifests with kubeconform.

## Project structure

```
.
├── terraform/                 Terraform root module
│   ├── versions.tf            Terraform and provider versions
│   ├── providers.tf           AWS and Helm providers
│   ├── backend.tf             S3 backend, bucket and region read from backend.hcl
│   ├── variables.tf
│   ├── locals.tf              Availability Zones, shared names and tags
│   ├── vpc.tf
│   ├── eks.tf
│   ├── karpenter.tf           Karpenter IAM, Pod Identity, SQS and EventBridge
│   ├── helm.tf                Karpenter CRD and controller charts
│   ├── fis.tf                 Spot interruption experiment
│   └── outputs.tf
├── kubernetes/
│   ├── karpenter/             EC2NodeClass and NodePool templates
│   └── workloads/             Test namespace and the shared inflate Deployment
├── tests/
│   ├── lib.sh                 Helpers shared by the scenarios
│   └── scenarios/             01-provisioning to 11-node-repair, manifests and run.sh each
├── scripts/                   Workflow scripts, described in docs/scripts.md
│   ├── lib.sh                 Shared settings, including the pinned AMI aliases
│   ├── bootstrap-state.sh     Create and verify the S3 state bucket
│   ├── preflight.sh           Read-only checks before deployment
│   ├── apply-karpenter.sh     Apply the Karpenter configuration and dry-run the test manifests
│   ├── run-scenario.sh        Run or clean up one scenario
│   ├── destroy.sh             Ordered teardown
│   ├── verify-clean.sh        Read-only check for leftover resources
│   ├── render-manifests.sh    Render the templates into .rendered/
│   ├── generate-schemas.sh    Build kubeconform schemas from the Karpenter CRD chart
│   └── validate-manifests.sh  Validate the manifests with kubeconform
├── docs/                      Architecture, features, production, deployment, testing, scripts, clean-up and troubleshooting
│   └── images/                Diagrams, logos and console screenshots
├── .github/workflows/ci.yaml  Static checks on every push and pull request
├── .pre-commit-config.yaml    Checks that run before each commit
├── .tflint.hcl                TFLint rules
└── Makefile                   Single entry point for every workflow
```

## Documentation

| Document | Content |
|---|---|
| [docs/architecture.md](docs/architecture.md) | Design decisions and trade-offs |
| [docs/karpenter-features.md](docs/karpenter-features.md) | How each Karpenter feature is configured |
| [docs/production.md](docs/production.md) | Why Karpenter suits production, the recommended baseline and the changes from this demonstration |
| [docs/deployment.md](docs/deployment.md) | The recorded deployment, health checks and smoke test |
| [docs/testing.md](docs/testing.md) | Test scenarios, expected results and the recorded output |
| [docs/scripts.md](docs/scripts.md) | What each script does and which Make target runs it |
| [docs/cleanup.md](docs/cleanup.md) | Teardown order, safeguards and the recorded clean-up |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Common problems and fixes |

## Licence

Released under the [MIT License](LICENSE).
