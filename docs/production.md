# Karpenter in production

The scenarios in [testing.md](testing.md) show how Karpenter behaves on a real cluster. This guide explains what those results mean for a production cluster, which settings in this project carry over, and what to change for a long-running environment.

## Why Karpenter

| Production need | What Karpenter does | Evidence from the tests |
|---|---|---|
| Fast scale-up for traffic peaks and batch jobs | Launches instances sized to the pending pods through the EC2 Fleet API, with no node groups or Auto Scaling groups to size in advance | Ten pending pods ran on one new node 44 seconds after the scale-up ([01](testing.md#01-provisioning)) |
| Less node group management | One NodePool serves amd64 and arm64, Spot and on-demand, across many instance families | arm64, amd64 and on-demand pods ran from the same NodePool ([02](testing.md#02-spot-and-graviton)) |
| Efficient use of compute | Chooses the cheapest instance type that fits, prefers Spot, supports Graviton, and removes or replaces underutilised nodes | A 16-vCPU node was replaced with a 4-vCPU node 82 seconds after the scale-down ([03](testing.md#03-consolidation)) |
| Controlled node updates | Drift replaces nodes when the AMI or node configuration changes, within disruption budgets | An AMI change rolled out one node at a time in 179 seconds ([05](testing.md#05-drift)) |
| Maintenance windows | Scheduled budgets block or slow down disruption at set times | A scheduled budget blocked all drift while it was active ([04](testing.md#04-disruption-budgets)) |
| Protection of critical pods | Honours PodDisruptionBudgets and the `karpenter.sh/do-not-disrupt` annotation during voluntary disruption | The node with a `do-not-disrupt` pod was not touched while five others were replaced ([04](testing.md#04-disruption-budgets)) |
| Regular patching | `expireAfter` and `terminationGracePeriod` put an upper bound on node age and drain time | A node expired after 600 seconds, and its drain ended 301 seconds later despite a blocking PodDisruptionBudget ([06](testing.md#06-expiration)) |
| Spot resilience | Reads interruption warnings from SQS, then cordons, drains and replaces the node before AWS reclaims it | The interruption was handled 13 seconds after the FIS experiment started, and the pods ran on a replacement after 69 seconds, within the two-minute warning ([07](testing.md#07-spot-interruption)) |

## Recommended baseline

The `general` NodePool and the default EC2NodeClass in [kubernetes/karpenter/](../kubernetes/karpenter/) are a sound starting point. The table shows each setting and how to adapt it.

| Area | This project | Production guidance |
|---|---|---|
| Controller placement | Two replicas on a managed node group labelled `karpenter.sh/controller=true` and tainted `CriticalAddonsOnly` | Keep. Karpenter must never run on nodes it manages. The chart defaults spread the replicas across zones and add a PodDisruptionBudget |
| Controller resources | Requests of 250m CPU and 512 MiB memory, limit of 1 GiB | Raise the memory as the number of nodes, pods and instance types grows, and monitor the controller's memory use |
| AMI | AL2023 pinned with the alias `al2023@v20261216` | Keep the alias pinned. Test a new AMI release in a non-production cluster, then change the alias and let drift roll it out |
| Instance requirements | c, m and r instance categories, generation 6 or later, up to 16 vCPUs, `minValues: 5` for instance families | Keep the requirements broad for Spot availability. Exclude only the types the workloads cannot use |
| Capacity type | Spot first with on-demand fallback | Use Spot for stateless, replicated workloads. Give stateful or latency-critical workloads an on-demand NodePool selected through taints and tolerations |
| Limits | 64 vCPUs and 256 GiB memory | Set limits on every NodePool, below the account's EC2 vCPU quotas, so a misconfiguration cannot launch unlimited capacity |
| Consolidation | `WhenEmptyOrUnderutilized` after 1 minute | Raise `consolidateAfter` for bursty workloads, so nodes are not removed shortly before they are needed again |
| Disruption budgets | `nodes: "20%"` | Add budgets per reason, and scheduled budgets for business hours or release freezes |
| Node lifetime | `expireAfter: 168h` | Match the patching policy. The Karpenter default is `720h` |
| Drain limit | `terminationGracePeriod: 1h` | Set it longer than the slowest graceful shutdown. Once it runs out, it overrides PodDisruptionBudgets and `do-not-disrupt` |
| Instance metadata | IMDSv2 required, hop limit 1 | Keep. The hop limit stops pods that do not use host networking from reaching the node role through IMDS. Give pods AWS access through EKS Pod Identity |
| Root volume | 20 GiB encrypted gp3 | Size the volume for the container images the nodes pull |
| Interruption handling | SQS queue fed by EventBridge rules | Keep in every cluster that uses Spot. The same queue carries instance state changes and AWS Health events |

## Workload requirements

Karpenter moves pods more often than a static node group does. Workloads run reliably on it when they:

- set CPU and memory requests, because Karpenter sizes nodes from requests, not from actual use
- run more than one replica with a PodDisruptionBudget, so consolidation and drift never take a service down
- shut down cleanly within `terminationGracePeriodSeconds`, which must be shorter than the NodePool's `terminationGracePeriod`
- spread across Availability Zones with topology spread constraints, which Karpenter honours when it launches nodes
- tolerate interruption, if they run on Spot

Jobs that must run to completion, such as long batch or training runs, carry `karpenter.sh/do-not-disrupt: "true"`. The annotation blocks consolidation. It blocks drift only on NodePools without a `terminationGracePeriod`, and it never blocks expiration, Spot interruption or node repair. Run such jobs on a NodePool whose `terminationGracePeriod` is longer than the longest job.

## Operations

- **Upgrades:** check the [compatibility matrix](https://karpenter.sh/docs/upgrading/compatibility/) before each EKS or Karpenter upgrade, and read the upgrade guide for every minor release. Upgrade the `karpenter-crd` chart before the controller chart, as this project does with two Helm releases. Upgrade a non-production cluster first.
- **Monitoring:** the controller exposes Prometheus metrics on port 8080, and the chart can create a ServiceMonitor. Alert on pods that stay pending, NodeClaims that fail to launch or register, NodePools that reach their limits and errors reading the interruption queue.
- **Logs:** the controller logs every disruption decision with its reason, the nodes involved and the replacement, as the output in [testing.md](testing.md) shows. Keep these logs in the central logging system for audits and troubleshooting.
- **Quotas:** request higher EC2 vCPU quotas for Spot and on-demand before raising NodePool limits. `make preflight` checks the Spot quota for this project.
- **Configuration management:** manage NodePools and EC2NodeClasses through GitOps, for example with Argo CD or Flux, or through a reviewed pipeline, rather than by hand.
- **Tags:** the EC2NodeClass `tags` are applied to every instance, volume and launch template that Karpenter creates, so ownership and cost allocation work without extra tooling.

## Changes from this demonstration

| This project | Production |
|---|---|
| Short-lived environment, destroyed after the tests | Long-running clusters per environment, with every change tested in non-production first |
| Public API endpoint limited to the operator's IP address | Private endpoint only, reached through a VPN, AWS Direct Connect or CI runners inside the VPC |
| One NAT gateway | One NAT gateway per Availability Zone, or VPC endpoints for AWS services |
| The cluster creator has cluster admin | Access entries per team with scoped access policies |
| 7-day log retention and KMS key deletion window | Values set by the organisation's policy |
| Karpenter resources applied with `envsubst` and `kubectl` | NodePools and EC2NodeClasses managed through GitOps |
| Alpha feature gates enabled | Stable features only, unless an alpha feature has been evaluated and accepted |
| Scenario timers of minutes, for example `expireAfter: 10m` | Timers that match the patching and maintenance policy |
| Spot for most capacity | Savings Plans or Reserved Instances for the steady baseline, Spot for burst and interruption-tolerant capacity |

## Alpha features

The alpha features tested in scenarios 08 to 11 address real production needs, but their APIs can change between minor releases. Evaluate them in a non-production cluster and follow the release notes before adopting them.

| Feature | Production use | Evidence from the tests |
|---|---|---|
| CapacityBuffer | Keeps spare nodes ready for workloads that cannot wait for an instance launch | Pods started on buffer nodes 12 seconds after the scale-up, without an instance launch ([08](testing.md#08-capacitybuffer-alpha)) |
| Static capacity | Keeps a fixed number of nodes, for example ahead of a planned traffic event | The NodePool kept two empty nodes and `kubectl scale` added one in 44 seconds ([09](testing.md#09-static-capacity-alpha)) |
| NodeOverlay | Reflects Savings Plans or Reserved Instance discounts, or steers workloads to preferred instance families | A 60% price adjustment moved a pod from `c6a.large` to `m7i.large` ([10](testing.md#10-nodeoverlay-alpha)) |
| Node repair | Replaces nodes that stay unhealthy, such as a node whose kubelet stops reporting | A node was repaired 30 minutes after `Ready` turned `Unknown` ([11](testing.md#11-node-repair-alpha)) |
