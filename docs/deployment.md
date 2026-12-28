# Deployment record

Recorded in us-east-1. The commands are in the [README](../README.md#step-by-step-deployment). The test scenarios that followed are in [testing.md](testing.md) and the teardown is in [cleanup.md](cleanup.md).

## Versions

| Component | Version |
|---|---|
| Terraform | 1.17.3 |
| AWS provider | 6.75.0 |
| Helm provider | 3.3.0 |
| `terraform-aws-modules/eks/aws` | 21.31.0 |
| `terraform-aws-modules/vpc/aws` | 6.9.0 |
| Kubernetes | 1.37 |
| Karpenter | 1.16.0 |
| AL2023 AMI alias | `al2023@v20261216` |

## Timeline

| Step | Result |
|---|---|
| `make preflight` | 0 failed, 1 warning: eks-node-viewer is not installed, which is optional |
| `make plan` and `make apply` | 99 resources created in about 17 minutes, including 11 minutes for the EKS cluster |
| Follow-up `make plan` | No changes |
| `make kubeconfig` and `make karpenter` | EC2NodeClass `default` and NodePool `general` `READY`, every scenario manifest accepted by the server-side dry run |
| Smoke test | Passed, see below |

## Configuration notes

- **Controller policy size:** the Karpenter controller policy from the `karpenter` submodule is 6,230 characters, above the 6,144-character limit of a customer managed policy. `enable_inline_policy = true` attaches the same statements as an inline role policy, which allows 10,240 characters.
- **Chart downloads:** the charts are public, so the Helm provider pulls them without an ECR Public token. A token would show up as a change on every plan, expire after 12 hours and be stored in the state.
- **Dry run:** `make karpenter` fails on warnings, so a manifest that breaks the `restricted` Pod Security Standards profile of the test namespace stops before any scenario runs.

## Health checks after the apply

| Check | Result |
|---|---|
| Cluster | `ACTIVE`, authentication mode `API`, standard support |
| System nodes | 2 x `t4g.medium`, `Ready`, kubelet v1.37.4 |
| Karpenter | 2 controller pods `Running` with version 1.16.0, no errors in the log |
| Managed add-ons | `vpc-cni`, `eks-pod-identity-agent`, `kube-proxy`, `coredns` and `eks-node-monitoring-agent`, all `ACTIVE` |
| Pod Identity | Association for the `karpenter` service account in `kube-system` |
| Interruption queue | Encrypted with SQS managed keys, empty |

## Smoke test

One `inflate` pod (1 vCPU, 1.5 GiB) on the `general` NodePool:

| Event | Time after the scale-up |
|---|---|
| NodeClaim created | 5 seconds |
| Instance launched | 9 seconds |
| Node registered | 25 seconds |
| Node initialised | 41 seconds |
| Pod running | 43 seconds |

Karpenter chose a Graviton `c7g.large` Spot instance in us-east-1c. The instance ran the arm64 AMI of `al2023@v20261216`, required IMDSv2 with a hop limit of 1 and had an encrypted 20 GiB gp3 root volume. After the Deployment was deleted, empty-node consolidation removed the NodeClaim within 118 seconds and the instance was terminated.
