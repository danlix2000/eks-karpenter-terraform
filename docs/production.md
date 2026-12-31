# Production considerations

This implementation has been validated with small test workloads in one cluster. It is a starting point and not a finished production platform. This guide explains which settings can be kept, what workloads need and which limitations must be resolved before production use.

## Karpenter settings

| Area | This implementation | Recommendation for production |
|---|---|---|
| Controller placement | Two replicas on a managed node group with its own taint | Keep it. Karpenter must never run on nodes that it manages |
| Controller resources | Requests of 250m CPU and 512 MiB of memory, limit of 1 GiB | Monitor the memory and increase it with the number of nodes, pods and instance types |
| Node AMI | AL2023 release pinned by an alias | Keep it pinned. Test a new release in a separate cluster before the rollout |
| Instance requirements | Categories c, m and r from generation 6, up to 16 vCPUs, at least five families | Keep the choice broad, above all for Spot. Exclude only the types that the workloads cannot use |
| Capacity type | Spot and On-Demand in one NodePool | Use Spot for stateless workloads with several replicas. Give workloads that must not be interrupted a separate On-Demand NodePool with a taint |
| Limits | 64 vCPUs and 256 GiB of memory | Set limits on every NodePool, below the EC2 quotas of the account |
| Consolidation | `WhenEmptyOrUnderutilized` after one minute | Increase `consolidateAfter` for workloads with frequent load changes |
| Disruption budgets | 20% of the nodes | Add budgets per reason, and time windows for business hours and change freezes |
| Node lifetime | `expireAfter: 168h` | Align it with the patch policy |
| Drain limit | `terminationGracePeriod: 1h` | Make it longer than the longest regular shutdown of a pod |
| Instance metadata | IMDSv2 with a hop limit of 1 | Keep it. Give pods AWS permissions through EKS Pod Identity |
| Root volume | 20 GiB, encrypted | Adjust the size to the container images and the ephemeral storage of the pods |
| Interruption queue | Enabled | Keep it in every cluster that uses Spot |

## Workload requirements

Karpenter replaces nodes more often than a static node group, so pods move more often. A workload is prepared for this when it:

- sets CPU and memory requests that match its real use
- runs several replicas and has a PodDisruptionBudget that allows at least one eviction
- spreads its replicas across nodes and zones with topology spread constraints
- shuts down cleanly within `terminationGracePeriodSeconds`, which must be shorter than the `terminationGracePeriod` of the NodePool
- tolerates the sudden loss of a node, because a Spot interruption gives two minutes of notice at most and a hardware fault gives none

Long-running jobs can use the annotation `karpenter.sh/do-not-disrupt: "true"`. It prevents consolidation. It prevents drift only when the NodeClaim has no `terminationGracePeriod`, and it does not prevent expiration, interruption, node repair or manual deletion. Run such jobs on On-Demand capacity in a NodePool whose `terminationGracePeriod` is longer than the longest job, and make sure that a job can be repeated.

## Operation

- **Environments:** use separate AWS accounts for production and other environments. Test every change of the configuration, the AMI and the versions outside production first.
- **Upgrades:** check the compatibility of Karpenter and Kubernetes before each [upgrade](operations.md#upgrade-kubernetes), and read the upgrade guide for every minor release.
- **Alerts:** cover pods that stay unschedulable, NodeClaims that do not become ready, NodePools close to their limits, failed AWS calls and messages that wait in the interruption queue. [Monitoring](operations.md#monitoring) lists the metrics.
- **Logs:** send the controller log to a central system. It contains every disruption decision with its reason.
- **Quotas:** increase the EC2 quotas for Spot and On-Demand before you raise the limits of a NodePool.
- **Configuration management:** apply NodePools and EC2NodeClasses through GitOps or a reviewed pipeline.
- **Tags:** the `tags` of the EC2NodeClass appear on every instance, volume and launch template of Karpenter. Extend them with the tags that your organisation requires.

## Experimental features

The alpha features meet real requirements, but their API and behaviour can change in every minor release. This implementation enables all five gates for the whole cluster, only to validate them.

| Feature | Possible use | Evaluate before use |
|---|---|---|
| Spot-to-Spot consolidation | Moves Spot workloads to lower-priced Spot capacity | Additional replacements of nodes, and the required choice of at least 15 instance types |
| CapacityBuffer | Spare capacity for workloads that cannot wait for a new instance | Size of the buffer, its share of the NodePool limits and the change of the API version |
| Static NodePools | Fixed number of nodes, for example before a planned event | Never becomes a dynamic NodePool, needs headroom to replace nodes |
| NodeOverlay | Preference for certain instance families, declaration of extended resources | Effect on all NodePools, conflicts between overlays, wrong decisions after a wrong price |
| Node repair | Replacement of nodes that stay unhealthy | Toleration of up to 30 minutes, behaviour when many nodes fail at once |

Disable the gates that you do not need in the Terraform variable `karpenter_feature_gates`. [Karpenter configuration](karpenter-configuration.md#experimental-features) describes the behaviour and the limitations of each feature.

## Limitations

These limitations are known and accepted for this implementation. The last column shows what a production platform needs instead.

### Availability

| Limitation | Consequence | Production |
|---|---|---|
| One NAT gateway for three zones | If its zone fails, nodes in all zones lose outbound access. They cannot pull images, and Karpenter cannot call the AWS APIs | One NAT gateway per zone, and VPC endpoints for the required AWS services |
| Fixed system node group with two small instances | Karpenter launches no nodes while both system nodes are unavailable. The group does not scale with the cluster | Size and number of system nodes according to the load, at least one node in each of two zones |
| One cluster in one region | No failover to another region | Recovery plan that matches the availability target |
| No storage driver and no backup | Persistent volumes are not available, and the Kubernetes objects are not saved | CSI drivers, and backups with regular restore tests |

### Disruption

| Limitation | Consequence | Production |
|---|---|---|
| Disruption budgets, PodDisruptionBudgets and `do-not-disrupt` cover only a part of all events | A Spot interruption, an expired node, a manual deletion or a hardware fault ends pods in spite of them | Several replicas in different zones, and On-Demand capacity for critical workloads |
| Fallback from Spot to On-Demand has not been observed | The behaviour during a real shortage of Spot capacity is not confirmed | Test with the instance types and zones of the target environment |
| Measured times come from single runs | Provisioning and recovery can take longer | Own measurements and service level objectives |

### Access and security

| Limitation | Consequence | Production |
|---|---|---|
| Public API endpoint for a single IP address | Access depends on one address, and a change needs an additional plan and apply | Private endpoint through a VPN, AWS Direct Connect or runners inside the VPC |
| The identity that runs Terraform becomes cluster administrator | Infrastructure and cluster administration are not separated | Separate roles, and access entries with limited access policies for each team |
| Validated only with administrator access to the AWS account | The minimum permissions for the deployment are not known | Dedicated deployment role with a tested policy and permission boundaries |
| Node access through AWS Systems Manager | Every identity with permission for Session Manager can open a shell on the nodes | Limited `ssm:StartSession` permissions and logged sessions |
| No network policies, and pod security enforced only in the test namespace | Pods in other namespaces are not restricted | Network policies and Pod Security Standards for all namespaces |

### Operation

| Limitation | Consequence | Production |
|---|---|---|
| No monitoring stack and no alerts | Faults are visible only in logs, events and status conditions | Metrics, dashboards and alerts |
| Logs are kept for seven days | Audit events are lost afterwards | Retention according to the policy of the organisation |
| Karpenter resources are applied with `kubectl` | Manual changes in the cluster are not detected | GitOps with continuous reconciliation |
| EKS add-ons and the AMI of the system nodes follow the latest release | A plan can contain updates that were not requested | Pinned versions with a controlled update process |
| Deletion protection of the cluster is off | One API call can delete the cluster | `deletion_protection = true` in the EKS module |
| Upgrades and larger clusters are not tested | Resource requirements and behaviour at scale are unknown | Load tests and upgrade tests in a separate environment |

The [validation coverage](testing.md#validation-coverage) shows what has been tested on AWS and what has been tested only offline.
