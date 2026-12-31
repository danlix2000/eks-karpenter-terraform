# Karpenter configuration

This guide describes how Karpenter v1.16.0 is configured in this implementation and how each feature behaves. Each section names the scenario in [testing.md](testing.md) that validated the feature on AWS.

## Resource model

| Resource | API version | Role |
|---|---|---|
| NodePool | `karpenter.sh/v1` | Defines which nodes Karpenter may launch, how much capacity it may create and when it may disrupt the nodes |
| EC2NodeClass | `karpenter.k8s.aws/v1` | Holds the AWS settings of the nodes: AMI, subnets, security groups, node role, storage and instance metadata |
| NodeClaim | `karpenter.sh/v1` | Represents one requested instance. Karpenter creates it and reports its progress with the conditions `Launched`, `Registered` and `Initialized` |

A dynamic NodePool has no node count. Karpenter adds nodes while pods cannot be scheduled and removes nodes that are no longer needed. All NodePools of this implementation are dynamic, except the [static NodePool](#static-nodepools) of scenario 09.

A NodeClaim is immutable and belongs to exactly one instance and one node. A change to a NodePool or an EC2NodeClass therefore never modifies a running node. The node drifts from its specification, and Karpenter replaces it.

The stable resources are templates in [kubernetes/karpenter/](../kubernetes/karpenter/). `make karpenter` fills in the cluster name, the node role and the AMI alias and applies them:

| Template | Content |
|---|---|
| [ec2nodeclass-default.yaml](../kubernetes/karpenter/ec2nodeclass-default.yaml) | AL2023 AMI pinned by alias, private subnets and node security group selected by the tag `karpenter.sh/discovery`, IMDSv2 with a hop limit of 1, encrypted 20 GiB gp3 root volume |
| [nodepool-general.yaml](../kubernetes/karpenter/nodepool-general.yaml) | amd64 and arm64, Spot and On-Demand, instance categories c, m and r from generation 6, up to 16 vCPUs per node, limits of 64 vCPUs and 256 GiB of memory |

## Provisioning and instance selection

![Node provisioning workflow: unschedulable pods, Karpenter scheduling with NodePool and EC2NodeClass, NodeClaim, Amazon EC2 Fleet, new node and running pods, with the recorded timeline of scenario 01](images/provisioning-workflow.png)

1. Karpenter collects the pods that the Kubernetes scheduler reports as unschedulable. A batch closes when no new pod arrives for one second, or after ten seconds at the latest.
2. It simulates the placement of the batch. The simulation considers resource requests, node selectors, affinity, tolerations and topology spread constraints together with the requirements of the NodePools.
3. It creates one NodeClaim per new node, with all instance types that satisfy the pods and the NodePool.
4. Amazon EC2 Fleet launches one of these types in a zone that has capacity.
5. The instance registers as a node, and the Kubernetes scheduler binds the pods when the node is ready.

The requirements of the `general` NodePool leave a wide choice:

```yaml
requirements:
  - key: kubernetes.io/arch
    operator: In
    values: ["amd64", "arm64"]
  - key: karpenter.sh/capacity-type
    operator: In
    values: ["spot", "on-demand"]
  - key: karpenter.k8s.aws/instance-category
    operator: In
    values: ["c", "m", "r"]
  - key: karpenter.k8s.aws/instance-generation
    operator: Gt
    values: ["5"]
  - key: karpenter.k8s.aws/instance-cpu
    operator: Lt
    values: ["17"]
  - key: karpenter.k8s.aws/instance-family
    operator: Exists
    minValues: 5
```

- **Requests decide the size.** Karpenter sizes nodes from the CPU and memory requests of the pods, not from their actual use. Pods without requests lead to nodes that are too small.
- **Broad requirements find capacity.** More instance types and zones raise the chance that EC2 can fulfil a request, above all for Spot.
- **`minValues` keeps the choice wide.** Every launch request must contain at least five instance families. With the default policy `Strict`, Karpenter launches no node when it cannot meet this minimum.
- **`limits` stop further launches.** Karpenter checks them with eventual consistency, so a fast scale-up can exceed them for a short time. They are a safeguard and not an exact quota.

Validated by [scenario 01](testing.md#01-provisioning).

## Spot and On-Demand capacity

Karpenter prefers reserved capacity, then Spot, then On-Demand, as far as the NodePool allows each type. It uses the next type when no offering of the preferred one is available. EC2 Fleet selects Spot capacity with the `price-capacity-optimized` strategy, which weighs the price against the risk of an interruption. For On-Demand capacity, the lowest price decides.

- The `general` NodePool allows Spot and On-Demand. This implementation uses no capacity reservations.
- A pod that must not run on Spot selects `karpenter.sh/capacity-type: on-demand`.
- EC2 can reclaim a Spot instance at any time, two minutes after a warning. Spot therefore suits workloads that tolerate the loss of a node. [Interruption handling](#interruption-handling) describes the reaction of Karpenter.

The scenarios placed pods on both capacity types. None of them created a shortage of Spot capacity, so the fallback to On-Demand has not been observed.

Validated by [scenario 02](testing.md#02-spot-and-graviton).

## Graviton and AMD64 workloads

One NodePool and one EC2NodeClass serve both architectures, because the AL2023 alias resolves to an AMI for each of them. The pod decides where it runs:

- `kubernetes.io/arch: arm64` selects AWS Graviton instances.
- `kubernetes.io/arch: amd64` selects Intel and AMD instances.
- A pod without this selector can run on either architecture, so its image must support both.

Validated by [scenario 02](testing.md#02-spot-and-graviton).

## Disruption

Karpenter replaces and removes nodes for several reasons, and the reason decides which protections apply. Voluntary methods wait for permission and for replacement capacity. Forceful methods start to drain the node at once.

![Voluntary and forceful disruption: node repair, drift and consolidation pass the pod protections and the disruption budget and launch a replacement first, while expiration, interruption and manual deletion start the drain at once](images/disruption-lifecycle.png)

| Method | Class | Disruption budgets | Node with a protected pod (1) | Replacement |
|---|---|---|---|---|
| [Consolidation](#consolidation) | Voluntary | Apply | Excluded | Ready before the drain, if one is needed |
| [Drift](#drift-and-ami-updates) | Voluntary | Apply | Excluded, unless the NodeClaim has a `terminationGracePeriod` | Ready before the drain, if one is needed |
| [Node repair](#node-repair) (alpha) | Voluntary | Apply only when they list `Unhealthy` | Not excluded | Ready before the drain, if one is needed |
| [Expiration](#expiration-and-termination-grace-period) | Forceful | Do not apply | Not excluded | Launched in parallel with the drain |
| [Interruption](#interruption-handling) | Forceful | Do not apply | Not excluded | Launched in parallel with the drain |
| Manual deletion of a node or NodeClaim | Forceful | Do not apply | Not excluded | Launched in parallel with the drain |

(1) A pod with a PodDisruptionBudget that allows no eviction, or with the annotation `karpenter.sh/do-not-disrupt`.

Karpenter runs one voluntary method at a time, in the order node repair, drift and consolidation.

> [!IMPORTANT]
> Disruption budgets, PodDisruptionBudgets and `do-not-disrupt` control how Karpenter disrupts nodes. They do not guarantee that a pod keeps running. A Spot interruption, an expired node, a manual deletion or a failed instance ends a pod in spite of them. Availability requires several replicas on different nodes and in different zones.

### Consolidation

```yaml
disruption:
  consolidationPolicy: WhenEmptyOrUnderutilized
  consolidateAfter: 1m
```

Karpenter searches for a way to run the same pods on less or lower-priced capacity. It considers empty nodes first, then groups of nodes and then single nodes:

- Empty nodes are deleted.
- Nodes are deleted when their pods fit on other nodes.
- One or several nodes are replaced by a single node with a lower price.

`consolidateAfter` sets how long no pod may be added to or removed from a node before the node becomes a candidate. The value `Never` disables consolidation. The policy `WhenEmpty` considers only empty nodes, and `Balanced` skips a consolidation when it disrupts many pods for a small gain.

A Spot node can always be deleted by consolidation. Its replacement with another Spot node needs the alpha feature gate `SpotToSpotConsolidation`, and the replacement of a single Spot node also needs at least 15 lower-priced instance types to choose from. The broad requirements of the `general` NodePool make this possible.

Validated by [scenario 03](testing.md#03-consolidation).

### Disruption budgets

A budget limits how many nodes of a NodePool are disrupted at the same time. The `general` NodePool has one budget of 20%. Scenario 04 combines several:

```yaml
disruption:
  budgets:
    - nodes: "1"
      reasons: ["Drifted"]
    - nodes: "0"
      reasons: ["Underutilized"]
    - nodes: "0"
      schedule: "0 9 * * mon-fri"
      duration: 8h
```

- `nodes` is a number or a percentage. Percentages round up, so every percentage above zero allows at least one node.
- For each reason, the most restrictive budget applies.
- `schedule` and `duration` activate a budget only in a time window. Schedules always use UTC.
- The reasons are `Empty`, `Drifted`, `Underutilized` and `Unhealthy`. A budget without reasons covers the first three, so the budget of the `general` NodePool does not limit node repair.
- Without any budget, Karpenter uses `nodes: 10%`.

A budget of zero nodes stops new voluntary disruption. It does not stop expiration, interruption, manual deletion or a drain that has already started.

Validated by [scenario 04](testing.md#04-disruption-budgets).

### Pod Disruption Budgets

A PodDisruptionBudget limits how many pods of an application are evicted at the same time. Karpenter considers it twice:

1. **Selection of a node.** A pod whose budget allows no eviction excludes its node from consolidation, and from drift unless the NodeClaim has a `terminationGracePeriod`.
2. **Drain of a node.** Every drain uses the Kubernetes Eviction API, which respects the budget. This includes forceful disruption.

The protection ends with the time limit of the drain. In scenario 06, Karpenter deleted a pod in spite of its budget, because the `terminationGracePeriod` of the node was about to end.

### The do-not-disrupt annotation

The pod annotation `karpenter.sh/do-not-disrupt: "true"` acts like a PodDisruptionBudget that never allows an eviction. A duration such as `"30m"` protects the pod only for that time after it has started.

| Event | Effect of the annotation |
|---|---|
| Consolidation | The node is excluded |
| Drift | The node is excluded, unless its NodeClaim has a `terminationGracePeriod` |
| Node repair | The node is not excluded. The node annotation `karpenter.sh/do-not-repair` is the separate control for repair |
| Expiration, interruption, manual deletion | The drain starts. The pod is not evicted, but it is deleted before the time limit of the drain |

Expiration and manual deletion have no time limit of their own. Without a `terminationGracePeriod`, an annotated pod can block the drain indefinitely.

Validated by [scenario 04](testing.md#04-disruption-budgets).

### Drift and AMI updates

Karpenter compares every NodeClaim with its NodePool and EC2NodeClass. A difference sets the condition `Drifted`, and Karpenter replaces the node within the disruption budgets.

- Changes that cause drift include the labels, taints and requirements of the NodePool template, `expireAfter`, `terminationGracePeriod`, and the AMI, subnet and security group selection of the EC2NodeClass.
- `weight`, `limits` and the `disruption` block do not cause drift.

The AMI alias pins one AL2023 release, so nodes change their AMI only after a change to the configuration:

```yaml
amiSelectorTerms:
  - alias: al2023@v20261216
```

A new alias drifts every node of the EC2NodeClass. [Operations](operations.md#update-the-node-ami) describes the rollout. The alias `al2023@latest` would start a rollout whenever AWS publishes a release.

Validated by [scenario 05](testing.md#05-drift).

### Expiration and termination grace period

```yaml
template:
  spec:
    expireAfter: 168h
    terminationGracePeriod: 1h
```

- `expireAfter` is the maximum age of a node. When it is reached, the drain starts without regard to budgets and without a ready replacement. The default is `720h`. Other methods can replace a node earlier.
- `terminationGracePeriod` limits every drain. Shortly before it ends, Karpenter deletes the remaining pods, so that their own `terminationGracePeriodSeconds` still fit. This includes pods with a PodDisruptionBudget or a `do-not-disrupt` annotation.
- The sum of both values limits the lifetime of a node, which is 169 hours in the `general` NodePool.
- A change to either value drifts the existing nodes. They keep their old values until they are replaced.

Validated by [scenario 06](testing.md#06-expiration).

### Interruption handling

Amazon EventBridge forwards EC2 and AWS Health events to an SQS queue that Karpenter reads.

![Spot interruption and replacement: EC2 sends a warning through EventBridge and SQS, Karpenter evicts the pods and launches the replacement in parallel, terminates the drained instance, and the pods run when the replacement node is ready](images/interruption-handling.png)

| Event | Reaction |
|---|---|
| Spot interruption warning | Taint, drain and terminate the node |
| Scheduled change event of AWS Health | Taint, drain and terminate the node |
| Instance is stopping or terminating | Taint, drain and remove the node |
| Rebalance recommendation | Kubernetes event only |

A fifth rule forwards interruption warnings for capacity reservations, which this implementation does not use.

- Karpenter provisions capacity for the evicted pods while the old node drains. It does not wait for the replacement before it terminates the interrupted instance.
- When all replicas of a workload share the interrupted node, the workload is unavailable until the replacement is ready. This was the case in scenario 07.
- The two-minute warning is the time until EC2 can reclaim the instance. It does not guarantee that the pods run on another node by then.

Validated by [scenario 07](testing.md#07-spot-interruption).

## Experimental features

The Terraform variable `karpenter_feature_gates` enables five alpha features for the scenarios. Alpha features are off by default in Karpenter. Their API and behaviour can change in every minor release, so a production cluster should enable a gate only after a separate evaluation.

| Feature | Feature gate | Additional API | Scenario |
|---|---|---|---|
| Spot-to-Spot consolidation | `spotToSpotConsolidation` | None | [03](testing.md#03-consolidation) |
| CapacityBuffer | `capacityBuffer` | `autoscaling.x-k8s.io/v1beta1` | [08](testing.md#08-capacitybuffer-alpha) |
| Static NodePools | `staticCapacity` | `spec.replicas` in `karpenter.sh/v1` | [09](testing.md#09-static-capacity-alpha) |
| NodeOverlay | `nodeOverlay` | `karpenter.sh/v1alpha1` | [10](testing.md#10-nodeoverlay-alpha) |
| Node repair | `nodeRepair` | None | [11](testing.md#11-node-repair-alpha) |

### CapacityBuffer

A CapacityBuffer keeps spare capacity ready for pods that cannot wait for a new instance. It adds virtual pods to the scheduling simulation of Karpenter. They never exist in the Kubernetes API.

```yaml
apiVersion: autoscaling.x-k8s.io/v1beta1
kind: CapacityBuffer
metadata:
  name: buffer
  namespace: karpenter-tests
spec:
  provisioningStrategy: buffer.x-k8s.io/active-capacity
  podTemplateRef:
    name: buffer-chunk
  replicas: 3
  limits:
    cpu: "4"
```

- `podTemplateRef` names a PodTemplate with the size of one unit. `scalableRef` and `percentage` derive the size from a workload instead.
- New pods use the spare capacity at once, and Karpenter launches nodes to refill it.
- A node with buffer capacity does not count as empty. Drift, expiration and consolidation of underutilised nodes still apply to it.

**Limitations:** a burst that is larger than the buffer waits for new instances. The buffer counts against the limits of the NodePool. The v1.16 documentation shows `v1alpha1`, but the v1.16.0 CRD chart serves only `v1beta1`.

### Static NodePools

A static NodePool keeps a fixed number of nodes, whether or not pods need them.

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: static
spec:
  replicas: 2
  limits:
    nodes: "4"
```

`kubectl scale nodepool static --replicas=3` changes the number of nodes.

**Limitations:** `replicas` cannot be removed, so a static NodePool never becomes dynamic. Only `limits.nodes` is allowed, and `weight` cannot be set. The nodes are not consolidated. A scale-down ignores disruption budgets but respects PodDisruptionBudgets. At `limits.nodes`, Karpenter cannot launch a replacement for a drifted node, so the limit needs headroom above `replicas`.

### NodeOverlay

A NodeOverlay changes the price or the extended resources that Karpenter assumes for the matching instance types. It influences the choice of instances and has no effect on billing.

```yaml
apiVersion: karpenter.sh/v1alpha1
kind: NodeOverlay
metadata:
  name: prefer-m7i
spec:
  weight: 10
  requirements:
    - key: karpenter.k8s.aws/instance-family
      operator: In
      values: ["m7i"]
    - key: karpenter.sh/capacity-type
      operator: In
      values: ["on-demand"]
  priceAdjustment: "-60%"
```

- `priceAdjustment` changes the assumed price by a percentage or an amount. `price` replaces it. Only one of them can be set.
- `capacity` adds extended resources, for example huge pages or device resources.

**Limitations:** an overlay applies to all NodePools. Overlays that match the same instance types with the same weight can conflict and are then not applied. A wrong price leads to wrong decisions in provisioning and consolidation.

### Node repair

Karpenter replaces a node that reports an unhealthy condition for longer than its toleration. The most important conditions in v1.16:

| Condition | Source | Toleration | Time limit of the drain |
|---|---|---|---|
| `Ready` is `False` or `Unknown` | kubelet | 30 minutes | 10 minutes |
| `EC2StatusReady` is `False` | EC2 status checks | 2 minutes | 5 minutes |
| `StorageReady`, `NetworkingReady`, `KernelReady` or `ContainerRuntimeReady` is `False` or `Unknown` | EKS node monitoring agent | 30 minutes | 10 minutes |

- Repair is a voluntary method. It launches a replacement first if the pods need one, and the drain respects PodDisruptionBudgets until its time limit. The shorter of the time limit above and the `terminationGracePeriod` applies.
- Only a budget with the reason `Unhealthy` limits repair.
- While the feature gate is enabled, repair also handles failed EC2 status checks. Without it, interruption handling does.
- Karpenter pauses repair in a NodePool when more than 20% of its nodes report a monitored condition, because the cause is then probably a common one. The threshold rounds up to a whole node.

**Limitations:** a node with a stopped kubelet stays in the cluster for the whole toleration of 30 minutes. Kubernetes evicts its pods earlier, five minutes after the node became unreachable, with the default tolerations. Repair replaces the node and does not remove the cause of the fault.

## EKS Pod Identity

The Karpenter controller receives its AWS permissions through EKS Pod Identity:

1. Terraform creates the controller role, which trusts the service principal `pods.eks.amazonaws.com`, and associates it with the service account `karpenter` in `kube-system`.
2. The EKS Pod Identity Agent runs as a DaemonSet on every node and provides temporary credentials to the pod.
3. The AWS SDK of the controller uses these credentials. The cluster stores no access keys.

Compared with IAM roles for service accounts, EKS Pod Identity needs no IAM OIDC provider and no annotation on the service account. The credentials are injected when a pod is created, so Terraform creates the association before the Helm release. EKS Pod Identity is not available for pods on AWS Fargate or on Windows nodes.

The workload nodes use a separate node role from the EC2NodeClass. The hop limit of 1 for instance metadata keeps pods without host networking from using that role.

## Comparison with EKS Auto Mode

EKS Auto Mode also uses Karpenter, but AWS operates it. The [README](../README.md#self-managed-karpenter-and-eks-auto-mode) compares both options.
