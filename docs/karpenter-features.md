# Karpenter features

How each Karpenter feature is configured in this project. Each section links to the scenario in [testing.md](testing.md) that tests the feature and shows the recorded output. [production.md](production.md) explains how to use these features in a production cluster.

All examples target Karpenter v1.16.0. Stable resources use `karpenter.sh/v1` and `karpenter.k8s.aws/v1`.

## Feature gates

The controller runs with these feature gates, set through the `karpenter_feature_gates` Terraform variable:

| Feature gate | State | Used by | Purpose |
|---|---|---|---|
| `spotToSpotConsolidation` | Alpha | Scenario 03 | Allows consolidation to replace a Spot node with a cheaper Spot node |
| `nodeRepair` | Alpha | Scenario 11 | Replaces nodes that stay unhealthy longer than their toleration |
| `nodeOverlay` | Alpha | Scenario 10 | Enables the `NodeOverlay` API to adjust simulated prices and capacity |
| `staticCapacity` | Alpha | Scenario 09 | Enables `spec.replicas` on NodePools |
| `capacityBuffer` | Alpha | Scenario 08 | Enables the `CapacityBuffer` API for pre-provisioned spare capacity |

Alpha features are enabled here for demonstration only. Their APIs can change between minor releases, so check the documentation of the release in use before relying on them.

## Provisioning

Karpenter watches for pods that the scheduler marks as unschedulable, groups them, and launches the cheapest set of instances that satisfies their requests, node selectors, affinities, tolerations and topology spread constraints. It calls the EC2 Fleet API directly, without Auto Scaling groups.

The `general` NodePool ([nodepool-general.yaml](../kubernetes/karpenter/nodepool-general.yaml)) defines what Karpenter may launch:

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
limits:
  cpu: "64"
  memory: 256Gi
```

- Broad requirements give Karpenter many instance types to choose from, which improves Spot availability and price.
- `minValues: 5` makes every launch request include at least five instance families.
- `limits` stop provisioning once the NodePool owns 64 vCPUs or 256 GiB of memory.

**Test and output:** [scenario 01](testing.md#01-provisioning)

## Spot, on-demand and Graviton

- When a NodePool allows both capacity types, Karpenter launches Spot with the `price-capacity-optimized` allocation strategy and falls back to on-demand if no Spot capacity is available.
- A pod that needs on-demand capacity selects `karpenter.sh/capacity-type: on-demand`.
- A pod that needs Graviton selects `kubernetes.io/arch: arm64`. The same NodePool serves both architectures because the AL2023 alias resolves to an amd64 and an arm64 AMI.
- Multi-architecture images are required for pods that do not select an architecture. The test image `public.ecr.aws/eks-distro/kubernetes/pause:3.10` supports both.

**Test and output:** [scenario 02](testing.md#02-spot-and-graviton)

## Consolidation

```yaml
disruption:
  consolidationPolicy: WhenEmptyOrUnderutilized
  consolidateAfter: 1m
```

- **Empty node:** deleted once it has had no workload pods for `consolidateAfter`.
- **Underutilised node:** deleted if its pods fit on other nodes, or replaced with a cheaper instance.
- **Multi-node consolidation:** several nodes replaced by one cheaper node.
- **Spot-to-Spot (alpha):** a Spot node replaced by a cheaper Spot node. A single-node replacement needs at least 15 cheaper instance types to choose from, so the NodePool requirements must stay broad.
- `consolidateAfter: Never` turns consolidation off, as in the node repair scenario.

**Test and output:** [scenario 03](testing.md#03-consolidation)

## Disruption budgets

Budgets limit how many nodes Karpenter disrupts at the same time for drift, emptiness and underutilisation, and for node repair when a budget lists the `Unhealthy` reason. They do not limit expiration or interruption.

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

- `nodes` is a count or a percentage. With several budgets, the most restrictive one applies.
- `reasons` limits a budget to any of `Drifted`, `Underutilized`, `Empty` and `Unhealthy` (node repair). Since v1.16, a budget without reasons applies to `Empty`, `Drifted` and `Underutilized` only, so it no longer limits node repair.
- `schedule` (cron, always UTC) and `duration` make a budget active only in a time window, for example to block disruption during business hours.
- The default when no budget is set is `nodes: 10%`.

The pod annotation `karpenter.sh/do-not-disrupt: "true"` blocks voluntary disruption of the node that runs the pod. It does not block expiration, interruption, node repair or manual deletion. It also does not block drift when the NodeClaim has a `terminationGracePeriod`: drift then selects the node, and the grace period bounds the blocked drain.

**Test and output:** [scenario 04](testing.md#04-disruption-budgets)

## Drift

Karpenter compares every NodeClaim with its NodePool and EC2NodeClass. If they differ, the NodeClaim gets the `Drifted` condition and is replaced within the disruption budgets.

Changes that cause drift include:

- the NodePool template: labels, annotations, taints, kubelet settings and requirements that the existing node no longer meets
- the EC2NodeClass: `amiSelectorTerms`, `subnetSelectorTerms`, `securityGroupSelectorTerms` and most other fields

Behavioural fields (`weight`, `limits`, `disruption`) do not cause drift.

This project pins the AMI with an alias, so AMI updates are deliberate:

```yaml
amiSelectorTerms:
  - alias: al2023@v20261216
```

Changing the alias to `al2023@v20261220` drifts every node that uses the EC2NodeClass. The versions are set in [scripts/lib.sh](../scripts/lib.sh) (`AMI_ALIAS` and `AMI_ALIAS_DRIFT_TARGET`).

**Test and output:** [scenario 05](testing.md#05-drift)

## Expiration and termination grace period

```yaml
template:
  spec:
    expireAfter: 168h
    terminationGracePeriod: 1h
```

- `expireAfter` sets a maximum node lifetime. Expiration is forceful: it ignores disruption budgets and `karpenter.sh/do-not-disrupt`, and does not wait for a replacement before draining.
- `terminationGracePeriod` caps how long a drain may take. When it runs out, Karpenter deletes the remaining pods, even those protected by a PodDisruptionBudget or `karpenter.sh/do-not-disrupt`.
- Together they guarantee that no node outlives `expireAfter + terminationGracePeriod`, which matters for patching and compliance.

**Test and output:** [scenario 06](testing.md#06-expiration)

## Interruption handling

Karpenter reads EC2 and AWS Health events from an SQS queue fed by EventBridge rules (see [architecture.md](architecture.md#interruption-handling)). The Helm value `settings.interruptionQueue` names the queue. On a Spot interruption warning, Karpenter taints and drains the node and launches a replacement straight away, within the two-minute warning period.

**Test and output:** [scenario 07](testing.md#07-spot-interruption)

## CapacityBuffer (alpha)

A `CapacityBuffer` keeps spare capacity in the cluster in the form of virtual pods. These pods exist only in Karpenter's scheduling simulation, never in the Kubernetes API.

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

- `podTemplateRef` names a `PodTemplate` that defines the size of one buffer chunk. `scalableRef` with `percentage` sizes the buffer from a Deployment instead.
- Real pods use the buffer capacity at once, and Karpenter launches new nodes to refill it.
- Empty consolidation skips nodes that host buffer capacity.
- The Karpenter v1.16 documentation shows `autoscaling.x-k8s.io/v1alpha1`, but the v1.16.0 CRD chart serves only `v1beta1`. The manifests use `v1beta1`.

**Test and output:** [scenario 08](testing.md#08-capacitybuffer-alpha)

## Static capacity (alpha)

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

- `spec.replicas` keeps a fixed number of nodes whether or not pods need them.
- `kubectl scale nodepool static --replicas=3` changes the count.
- Only `limits.nodes` is allowed, `weight` cannot be set, and the nodes are not consolidated.
- Once set, `replicas` cannot be removed. The NodePool must be deleted to return to dynamic mode.

**Test and output:** [scenario 09](testing.md#09-static-capacity-alpha)

## NodeOverlay (alpha)

A `NodeOverlay` changes the price or the extended resources that Karpenter assumes for matching instance types, without changing the AWS bill.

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

- `priceAdjustment` accepts a percentage or an absolute value. `price` replaces the price instead. The two are mutually exclusive.
- `capacity` adds extended resources, for example hugepages or device plugin resources.
- When overlays conflict, the higher `weight` wins.
- Overlays apply to every NodePool. Typical uses are reflecting Savings Plans or Reserved Instance discounts, and steering workloads to preferred families.

**Test and output:** [scenario 10](testing.md#10-nodeoverlay-alpha)

## Node repair (alpha)

With `nodeRepair` enabled, Karpenter repairs a node that reports an unhealthy condition for longer than its toleration. The main policies in v1.16:

| Condition | Reported by | Toleration | Drain limit |
|---|---|---|---|
| `Ready` is `False` or `Unknown` | kubelet | 30 minutes | 10 minutes |
| `EC2StatusReady` is `False` | Karpenter, from EC2 status checks | 2 minutes | 5 minutes |
| `StorageReady`, `NetworkingReady`, `KernelReady` or `ContainerRuntimeReady` is `False` or `Unknown` | EKS node monitoring agent | 30 minutes | 10 minutes |

GPU faults reported through `AcceleratedHardwareReady` have their own policies, mostly with a 10-minute toleration. Some of them reboot the node instead of replacing it when the `RebootForRepair` AWS feature gate is enabled.

- Repair is a graceful disruption method. Karpenter launches replacement capacity first if the node's pods need it, then drains the node. The drain respects PodDisruptionBudgets but stops at the condition's drain limit or the NodeClaim's `terminationGracePeriod`, whichever is shorter.
- Repair is rate limited by budgets that list the `Unhealthy` reason. `NotReady` nodes do not use up that budget, so they never block their own repair.
- If more than 20% of the nodes in a NodePool report a monitored condition, Karpenter pauses repair in that NodePool, because the failure is probably correlated (for example a bad AMI or an Availability Zone problem). The threshold rounds up to a whole node, so one unhealthy node never pauses repair.
- The annotation `karpenter.sh/do-not-repair: "true"` opts a node out of repair.
- Since v1.16, EC2 status check failures go through node repair (`EC2StatusReady`) instead of interruption handling when `nodeRepair` is enabled.

**Test and output:** [scenario 11](testing.md#11-node-repair-alpha)
