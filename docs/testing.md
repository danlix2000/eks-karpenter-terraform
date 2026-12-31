# Testing

Eleven scenarios validate the Karpenter features of this implementation on a real EKS cluster. Offline tests validate the Terraform module, the manifests and the safeguards of the scripts.

## Validation coverage

| Area | Method | Result |
|---|---|---|
| [Eleven Karpenter scenarios](#results) | Live on AWS | Passed |
| [Deployment](#deployment) and [teardown](#teardown) | Live on AWS | Passed |
| Kubernetes manifests | Schema validation, and a server-side dry run against the live cluster | Passed |
| [Terraform module](#offline-validation) | Offline, with mocked providers | Passed |
| [Safeguards of the scripts](#offline-validation) | Offline, with simulated AWS, Kubernetes and Terraform commands | Passed |
| [Life cycle and migration of the state](#offline-validation) | Offline, with the AWS CLI and Terraform against a local mock of the AWS APIs | Passed |
| Loss of an Availability Zone, shortage of Spot capacity, Kubernetes and Karpenter upgrades, restricted IAM permissions, large clusters, other regions | None | Not tested |

> [!NOTE]
> The live runs used Karpenter v1.16.0 and Kubernetes 1.37 in us-east-1. The following parts were added after these runs and have been validated offline only: the safeguards of the scripts, the state key per deployment, the account check of the AWS provider and the cluster tag in the target of the AWS FIS experiment.

## Run a scenario

The scenarios need the deployment and the Karpenter resources from the [implementation guide](implementation-guide.md).

```bash
make test-list
make test SCENARIO=01-provisioning
```

- Run the scenarios one at a time. Each one deletes its resources at the end and waits until its nodes are gone.
- The complete output is saved in `tests/results/`, which Git ignores.
- `RESULT` lines contain measured values. `PASS` and `FAIL` lines are checks. A failed check leads to a non-zero exit status.
- After three failed calls to the Kubernetes API in a row, the scenario stops. An expired session therefore ends the run instead of producing a false result.

Keep the resources of a scenario for an inspection and remove them later:

```bash
KEEP_RESOURCES=true make test SCENARIO=04-disruption-budgets
make test-cleanup SCENARIO=04-disruption-budgets
```

### Scenario structure

Each directory in [tests/scenarios/](../tests/scenarios/) contains the manifests and a `run.sh` with the functions `run_scenario` and `cleanup_scenario`. The shared helpers in [tests/lib.sh](../tests/lib.sh) give all scenarios the same behaviour:

| Helper | Purpose |
|---|---|
| `wait_until` | Polls a condition until it is true or a time limit passes |
| `wait_for_stable_nodepool` | Waits until the NodeClaims of a NodePool stay unchanged for a set time |
| `watch_disruption`, `observe_disruption` | Track how many nodes are disrupted at the same time, counted in the same way as Karpenter counts them for a budget |
| `record`, `check` | Print the measured values and the results of the checks |
| `karpenter_logs_since`, `karpenter_events_since` | Print the log entries and events of Karpenter during the scenario |
| `on_exit` | Removes the resources of the scenario, also after an error or an interruption |

## Results

| Scenario | Result | Key measurement |
|---|---|---|
| [01 Provisioning](#01-provisioning) | Passed | Ten pods running on one new node after 44 seconds |
| [02 Spot and Graviton](#02-spot-and-graviton) | Passed | arm64, amd64 and On-Demand pods on matching nodes after 51 seconds |
| [03 Consolidation](#03-consolidation) | Passed | 16 vCPUs reduced to 4 vCPUs, first action 82 seconds after the scale-down |
| [04 Disruption budgets](#04-disruption-budgets) | Passed | No disruption in the blocked window, then five replacements one at a time in 292 seconds |
| [05 Drift](#05-drift) | Passed | New AMI on three nodes, one at a time, in 179 seconds |
| [06 Expiration](#06-expiration) | Passed | Node expired at an age of 600 seconds and was removed 301 seconds later |
| [07 Spot interruption](#07-spot-interruption) | Passed | Pods running on a replacement 53 seconds after Karpenter handled the warning |
| [08 CapacityBuffer](#08-capacitybuffer-alpha) (alpha) | Passed | Pods running on spare nodes after 12 seconds |
| [09 Static capacity](#09-static-capacity-alpha) (alpha) | Passed | Third node ready after 44 seconds, scale-up stopped at the limit of four nodes |
| [10 NodeOverlay](#10-nodeoverlay-alpha) (alpha) | Passed | Instance type changed from `c6a.large` to `m7i.large` within 86 seconds |
| [11 Node repair](#11-node-repair-alpha) (alpha) | Passed | Failed node repaired after a toleration of 1,801 seconds and removed 31 seconds later |

> [!IMPORTANT]
> These values come from one recorded run per scenario. They depend on the instance types, the AMI, the container image and the capacity of AWS at that time. They are observations and not service levels.

The output blocks below are excerpts from the scenario logs. Timestamps, command IDs and price estimates are omitted, and neutral names replace the node names.

## Shared configuration

- All test pods run in the namespace `karpenter-tests`. Scenarios 01 to 03 use the `general` NodePool.
- Scenarios 04 to 11 create their own NodePool with the taint `scenario=<name>:NoSchedule` and a matching label. Their pods tolerate the taint and select the label.
- The test pods run the `pause` image for amd64 and arm64, set CPU and memory requests and meet the `restricted` Pod Security Standard.
- Scenarios that measure the effect of one feature use On-Demand capacity, so that a Spot interruption cannot distort the result.

## Deployment

| Component | Validated version |
|---|---|
| Terraform, AWS provider, Helm provider | 1.17.3, 6.75.0, 3.3.0 |
| Modules `terraform-aws-modules/eks/aws` and `terraform-aws-modules/vpc/aws` | 21.31.0, 6.9.0 |
| Kubernetes, Karpenter | 1.37, 1.16.0 |
| AL2023 AMI alias | `al2023@v20261216` |

Terraform created 99 resources, and a second plan showed no changes. The checks after the deployment had these results:

| Check | Result |
|---|---|
| Cluster | `ACTIVE`, authentication mode `API`, standard support |
| System nodes | Two `t4g.medium` instances, `Ready` |
| Karpenter | Two controller pods `Running`, no errors in the log |
| Add-ons | `vpc-cni`, `eks-pod-identity-agent`, `kube-proxy`, `coredns` and `eks-node-monitoring-agent`, all `ACTIVE` |
| Pod Identity | Association for the service account `karpenter` in `kube-system` |
| Interruption queue | Encrypted with SQS managed keys, empty |
| EC2NodeClass and NodePool | Both `Ready`, all scenario manifests accepted by the server-side dry run |

One pod with 1 vCPU and 1.5 GiB then confirmed the first launch:

| Event | Seconds after the scale-up |
|---|---|
| NodeClaim created | 5 |
| Instance launched | 9 |
| Node registered | 25 |
| Node initialised | 41 |
| Pod running | 43 |

The node was a Spot `c7g.large` with the arm64 AMI of the pinned release, IMDSv2 with a hop limit of 1 and an encrypted 20 GiB gp3 volume. After the Deployment was deleted, consolidation removed the empty node within 118 seconds.

## 01 Provisioning

**Purpose:** pending pods lead to a node that fits them, without node groups.

**Steps:**

1. Scale the `inflate` Deployment from 0 to 10 replicas. Each pod requests 1 vCPU and 1.5 GiB.
2. Measure the time until the first NodeClaim exists and until all pods run.
3. Record the instance types, capacity types and architectures.
4. Delete the workload and wait until its nodes are removed.

**Result:** Karpenter placed all ten pods on one Spot `c7g.4xlarge`, a Graviton instance with 16 vCPUs. This is the largest size that the NodePool allows.

| Event | Seconds after the NodeClaim was created |
|---|---|
| Instance launched | 4 |
| Node registered | 20 |
| Node initialised | 36 |
| All ten pods running | 40 |

In the output, the time to the first NodeClaim counts from the end of the scale command, and the time to all running pods counts from its start. After the workload was deleted, consolidation removed the empty node within 111 seconds.

```text
== Scale inflate to 10 replicas
RESULT pending_to_first_nodeclaim_seconds=2
RESULT pending_to_all_pods_running_seconds=44

== Result
NAME     STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
node-1   Ready    c7g.4xlarge     spot            arm64   us-east-1c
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
INFO registered nodeclaim nodeclaim=general-dbpd6 node=node-1
INFO initialized nodeclaim nodeclaim=general-dbpd6 node=node-1
```

## 02 Spot and Graviton

**Purpose:** one NodePool serves both architectures and both capacity types, and the node selectors of the pods decide.

**Steps:**

1. Deploy `arm64-app` with two replicas for `kubernetes.io/arch: arm64`, `amd64-app` with two replicas for `kubernetes.io/arch: amd64` and `on-demand-app` with one replica for `karpenter.sh/capacity-type: on-demand`.
2. Check the architecture and the capacity type of the node behind every pod.

**Result:** Karpenter created two NodeClaims in one scheduling round. The two arm64 pods and the On-Demand pod shared an On-Demand `c6g.xlarge`, because one node satisfied the requirements of all three. The two amd64 pods ran on a Spot `c7i-flex.xlarge`. All five pods were running after 51 seconds.

The scenario does not show a fallback from Spot to On-Demand. The On-Demand node was requested by a pod, and Spot capacity was available.

```text
== Deploy arm64, amd64 and on-demand workloads
RESULT pending_to_all_pods_running_seconds=51

== Result
NAME     STATUS   INSTANCE-TYPE     CAPACITY-TYPE   ARCH    ZONE
node-1   Ready    c6g.xlarge        on-demand       arm64   us-east-1c
node-2   Ready    c7i-flex.xlarge   spot            amd64   us-east-1c
RESULT arm64_app_nodes=c6g.xlarge/arm64/on-demand
RESULT amd64_app_nodes=c7i-flex.xlarge/amd64/spot
RESULT on_demand_app_nodes=c6g.xlarge/arm64/on-demand
PASS arm64-app runs on arm64 (Graviton) nodes
PASS amd64-app runs on amd64 nodes
PASS on-demand-app runs on an on-demand node

== Karpenter log
INFO created nodeclaim nodepool=general nodeclaim=general-g7tld
INFO created nodeclaim nodepool=general nodeclaim=general-k4xf2
INFO launched nodeclaim nodeclaim=general-g7tld instance-type=c6g.xlarge
INFO launched nodeclaim nodeclaim=general-k4xf2 instance-type=c7i-flex.xlarge
```

## 03 Consolidation

**Purpose:** Karpenter replaces underutilised nodes after a scale-down and deletes empty nodes.

**Steps:**

1. Scale `inflate` to 10 replicas and record the nodes.
2. Scale to 3 replicas. Wait for the first consolidation action, and then until the NodePool has not changed for two minutes.
3. Scale to 0 and wait until no NodeClaims remain.

**Result:** ten replicas ran on one Spot `c7g.4xlarge` with 16 vCPUs. After the scale-down, Karpenter replaced it with a Spot `c6a.xlarge` with 4 vCPUs. This was a Spot-to-Spot consolidation, which needs an alpha feature gate.

- The first action followed 82 seconds after the scale-down. This includes the `consolidateAfter` period of one minute.
- The old node was deleted about 150 seconds after the scale-down, once the replacement was ready.
- The recorded 276 seconds until the NodePool was stable include the two minutes without changes.
- After the scale to 0, the last node was removed within 124 seconds.

```text
== Scale inflate to 10 replicas
NAME     STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
node-1   Ready    c7g.4xlarge     spot            arm64   us-east-1c
RESULT nodes_for_10_replicas=1
RESULT vcpus_for_10_replicas=16

== Scale inflate to 3 replicas (underutilised consolidation)
RESULT scale_down_to_first_consolidation_seconds=82
RESULT scale_down_to_stable_seconds=276
NAME     STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
node-2   Ready    c6a.xlarge      spot            amd64   us-east-1b
RESULT nodes_for_3_replicas=1
RESULT vcpus_for_3_replicas=4
PASS NodePool vCPU capacity went down after scaling to 3 replicas
PASS 3 inflate pods are running

== Consolidation decisions
INFO disrupting node(s) decision=replace
INFO deleted node nodeclaim=general-2g79j node=node-1
INFO deleted nodeclaim nodeclaim=general-2g79j node=node-1

== Scale inflate to 0 replicas (empty node consolidation)
RESULT scale_to_zero_until_no_nodes_seconds=124
PASS all nodes in NodePool general are removed
INFO disrupting node(s) decision=delete
```

## 04 Disruption budgets

**Purpose:** a budget limits the number of nodes that drift replaces at the same time, a scheduled budget blocks voluntary disruption in a time window, and `karpenter.sh/do-not-disrupt` excludes a node from drift.

**Configuration:** the NodePool `budgets` allows one node for `Drifted` and none for `Underutilized`. Six pods with pod anti-affinity need six nodes. One of them, `protected-app`, carries the annotation. The NodePool sets no `terminationGracePeriod`, because drift would then also select the protected node.

**Steps:**

1. Create the six nodes.
2. Add a budget with `nodes: "0"` and a schedule that starts now and lasts ten minutes.
3. Change a label in the NodePool template, so that all six NodeClaims drift.
4. Watch the NodePool for two minutes.
5. Remove the scheduled budget and wait until only the protected node is still drifted.

**Result:** all six NodeClaims were marked as drifted within 2 seconds. No node was disrupted while the scheduled budget was active. Afterwards Karpenter replaced the five unprotected nodes one at a time in 292 seconds. It drained each old node only after the replacement was ready, which took 35 to 42 seconds per node. The protected node stayed in place and remained drifted.

Karpenter counts a node against the budget until its instance starts to terminate. A new replacement can therefore begin shortly before the previous node object is deleted. The excerpt shows the first of the five replacements.

```text
== Trigger drift by changing the NodePool template
RESULT drift_detection_seconds=2
RESULT disruptions_during_blocked_window=0
PASS the scheduled budget blocks drift replacement

== Remove the scheduled budget
RESULT drift_replacement_seconds=292
RESULT max_concurrent_disruptions=1
PASS drift replaced at most one node at a time
PASS drift replaced at least one node
PASS the do-not-disrupt node is still running
PASS the do-not-disrupt node is the only drifted node
PASS all 6 pods are running

== Karpenter log
INFO disrupting node(s) decision=replace command=Drifted: replace: nodepools=[budgets]: [node-4] -> [1 replacement]
INFO created nodeclaim nodepool=budgets nodeclaim=budgets-pn7hc
INFO launched nodeclaim nodeclaim=budgets-pn7hc instance-type=c6g.large
INFO registered nodeclaim nodeclaim=budgets-pn7hc node=node-7
INFO initialized nodeclaim nodeclaim=budgets-pn7hc node=node-7
INFO tainted node nodeclaim=budgets-stjrx node=node-4
INFO deleted node nodeclaim=budgets-stjrx node=node-4
INFO deleted nodeclaim nodeclaim=budgets-stjrx node=node-4

== Karpenter events
NodePool budgets DisruptionBlocked No allowed disruptions for disruption reason Drifted due to blocking budget
NodeClaim budgets-cq2pb DisruptionBlocked Pod has "karpenter.sh/do-not-disrupt" annotation (Pod=karpenter-tests/protected-app-747bb48d88-r2n4l)
```

## 05 Drift

**Purpose:** a new AMI alias in an EC2NodeClass moves every node to the new AMI within the disruption budget.

**Configuration:** the EC2NodeClass `drift-demo` starts with `al2023@v20261216`. The NodePool `drift` has a budget of one node, and three pods with pod anti-affinity need three nodes.

**Steps:**

1. Create three nodes and record their AMIs.
2. Change the alias to `al2023@v20261220`.
3. Wait until the EC2NodeClass resolves the new AMIs and the first NodeClaim is marked as drifted.
4. Wait until every NodeClaim runs a new AMI, and track the number of nodes that are disrupted at the same time.

**Result:** the first NodeClaim was marked as drifted 9 seconds after the change. Karpenter replaced the three nodes one at a time and finished 179 seconds after the change. The kubelet moved from v1.37.3 to v1.37.4, so the new AMI also delivered a Kubernetes patch release. The excerpt shows the first of the three replacements.

```text
== Create 3 nodes on al2023@v20261216
RESULT old_ami_alias=al2023@v20261216

== Change the AMI alias to al2023@v20261220
RESULT new_ami_alias=al2023@v20261220
RESULT ami_change_to_drift_detection_seconds=9
RESULT drift_replacement_seconds=179
RESULT max_concurrent_disruptions=1

== Result
Before:
drift-lqh76 ami-0c4b9ef5f9400717a
drift-xw947 ami-0c4b9ef5f9400717a
drift-zqmwk ami-0c4b9ef5f9400717a
After:
drift-8wr92 ami-0d2658f1929148bea
drift-dzndl ami-0d2658f1929148bea
drift-m6vqx ami-0d2658f1929148bea
PASS every node runs an AMI from al2023@v20261220
PASS no node runs an AMI from al2023@v20261216
PASS drift replaced at most one node at a time
PASS all 3 pods are running

== Karpenter log
INFO disrupting node(s) decision=replace command=Drifted: replace: nodepools=[drift]: [node-1] -> [1 replacement]
INFO created nodeclaim nodepool=drift nodeclaim=drift-m6vqx
INFO launched nodeclaim nodeclaim=drift-m6vqx instance-type=c6a.large
INFO registered nodeclaim nodeclaim=drift-m6vqx node=node-4
INFO initialized nodeclaim nodeclaim=drift-m6vqx node=node-4
INFO tainted node nodeclaim=drift-lqh76 node=node-1
INFO deleted node nodeclaim=drift-lqh76 node=node-1
INFO deleted nodeclaim nodeclaim=drift-lqh76 node=node-1
```

## 06 Expiration

**Purpose:** `expireAfter` starts the drain of a node at the end of its lifetime, and `terminationGracePeriod` ends a drain that a PodDisruptionBudget blocks.

**Configuration:** the NodePool `expiring` sets `expireAfter: 10m` and `terminationGracePeriod: 5m`. One pod has a PodDisruptionBudget with `minAvailable: 1`, so it can never be evicted.

**Steps:**

1. Create the node.
2. Wait until Karpenter starts to delete the NodeClaim.
3. Wait until the NodeClaim is gone and the pod runs on a new node.

**Result:** the drain started when the NodeClaim was exactly 600 seconds old.

| Event | Seconds after the expiration |
|---|---|
| Replacement NodeClaim created | 1 |
| Replacement node initialised | 41 |
| Pod deleted in spite of its PodDisruptionBudget, 27 seconds before the deadline | 273 |
| Drain completed | 274 |
| Old node removed | 301 |
| Pod confirmed running on the new node | 310 |

The replacement was launched in parallel with the drain, and not before it. The PodDisruptionBudget delayed the end of the pod but could not prevent it.

```text
== Wait for expiration (expireAfter 10m)
RESULT nodeclaim_age_at_expiry_seconds=600

== Wait for the drain to finish (terminationGracePeriod 5m)
RESULT expiry_to_node_removed_seconds=301
RESULT expiry_to_pod_running_on_new_node_seconds=310
PASS the node expired after expireAfter
PASS the node expired within two minutes of expireAfter
PASS terminationGracePeriod bounded the blocked drain
PASS the pod runs on a new node

== Karpenter events
NodeClaim expiring-tntwk DisruptionBlocked Pdb prevents pod evictions (PodDisruptionBudget=[karpenter-tests/expiring-app])
Node node-1 FailedDraining Failed to drain node, 1 pods are waiting to be evicted
Pod expiring-app-7795d8c79d-rjtlb Disrupted Deleting the pod to accommodate the terminationTime ... of the node. The pod was granted 26 seconds of grace-period of its 30 terminationGracePeriodSeconds. This bypasses the PDB of the pod and the do-not-disrupt annotation.
```

## 07 Spot interruption

**Purpose:** Karpenter receives a Spot interruption warning through EventBridge and SQS and moves the workload to a new node.

**Configuration:** the NodePool `spot-interruption` allows only Spot capacity. The experiment template in [terraform/fis.tf](../terraform/fis.tf) selects one running instance of this NodePool, and AWS FIS sends the warning two minutes before it interrupts the instance.

**Steps:**

1. Run two pods on a Spot node.
2. Start the AWS FIS experiment.
3. Measure the start of the drain, the replacement, the move of the pods and the removal of the interrupted node.

**Result:** Karpenter handled the warning 16 seconds after the scenario had issued the start command. The next events in the log of Karpenter and in the scenario were:

| Event | Seconds after Karpenter handled the warning |
|---|---|
| NodeClaim deleted, node tainted, both pods evicted | 0 |
| Replacement NodeClaim created | 1.5 |
| Replacement instance launched, old node drained | 5 |
| Interrupted instance terminating | 6 |
| Replacement node registered | 24 |
| Interrupted node and its NodeClaim deleted | 30 |
| Replacement node initialised | 39 |
| Both pods confirmed running on the replacement | 53 |

Both replicas shared the interrupted node, so the workload was unavailable until the replacement was ready. The pods were running again within the two-minute warning in this run. A slower launch, a shortage of Spot capacity or a large container image can exceed this time.

The value `notice_to_drain_seconds` in the output counts from the end of the start command. The other `notice_*` values count from its beginning and include the polling intervals of the script.

```text
== Run the workload on Spot capacity
NAME     STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
node-1   Ready    c6a.large       spot            amd64   us-east-1b
PASS the workload runs on Spot capacity

== Start the AWS FIS Spot interruption experiment
RESULT notice_to_drain_seconds=13
RESULT notice_to_replacement_ready_seconds=62
RESULT notice_to_pods_rescheduled_seconds=69
RESULT notice_to_interrupted_node_removed_seconds=71
RESULT fis_experiment_status=completed

== Result
NAME     STATUS   INSTANCE-TYPE    CAPACITY-TYPE   ARCH    ZONE
node-2   Ready    c7i-flex.large   spot            amd64   us-east-1c
PASS Karpenter drained the interrupted node
PASS all pods run on replacement capacity
PASS pods were rescheduled within the two-minute notice period

== Karpenter log
INFO initiating delete from interruption message nodeclaim=spot-interruption-gnm4g node=node-1
INFO tainted node nodeclaim=spot-interruption-gnm4g node=node-1
INFO found provisionable pod(s)
INFO created nodeclaim nodepool=spot-interruption nodeclaim=spot-interruption-pnt94
INFO launched nodeclaim nodeclaim=spot-interruption-pnt94 instance-type=c7i-flex.large
INFO registered nodeclaim nodeclaim=spot-interruption-pnt94 node=node-2
INFO deleted node nodeclaim=spot-interruption-gnm4g node=node-1
INFO deleted nodeclaim nodeclaim=spot-interruption-gnm4g node=node-1
INFO initialized nodeclaim nodeclaim=spot-interruption-pnt94 node=node-2

== Karpenter events
NodeClaim spot-interruption-gnm4g SpotRebalanceRecommendation Spot rebalance recommendation was triggered
NodeClaim spot-interruption-gnm4g SpotInterrupted Spot interruption warning was triggered
NodeClaim spot-interruption-gnm4g TerminatingOnInterruption Interruption triggered termination for the NodeClaim
```

## 08 CapacityBuffer (alpha)

**Purpose:** a CapacityBuffer keeps spare nodes ready, new pods start on them without waiting for an instance, and Karpenter refills the buffer.

**Configuration:** the NodePool `buffer` consolidates after one minute. A CapacityBuffer asks for three units of 1 vCPU and 1 GiB. The Deployment `buffer-consumer` has pods of the same size and starts with 0 replicas.

**Steps:**

1. Create the buffer and wait until its virtual pods fit on existing capacity.
2. Wait two minutes and check that the unused nodes remain.
3. Scale `buffer-consumer` to 3 replicas and measure the time until the pods run.
4. Wait until new nodes have refilled the buffer.

**Result:** Karpenter created three On-Demand `c6g.large` nodes, which were initialised 39 seconds after their NodeClaims were created. They remained for two minutes without a real pod, twice the consolidation period. The three new pods were running on them 12 seconds after the scale-up. Karpenter launched three more nodes in parallel, and the buffer was complete again after 57 seconds.

The recorded 78 seconds for the creation of the buffer include 30 seconds in which the nodes had to stay unchanged.

```text
== Create the CapacityBuffer
RESULT buffer_provisioned_seconds=78
ReadyForProvisioning=True Resolved: Pod template resolved successfully
Provisioning=True FitsExistingCapacity: All 3 virtual pods fit on existing capacity
RESULT buffer_nodes=3

== Check that empty consolidation keeps the buffer nodes
PASS buffer nodes survive consolidateAfter (1m) with no real pods

== Scale the consumer to 3 replicas
RESULT scale_up_to_pods_running_seconds=12
PASS consumer pods run on the pre-provisioned buffer nodes
PASS consumer pods started within 30 seconds

== Wait for Karpenter to refill the buffer
RESULT buffer_refill_seconds=57
RESULT nodes_after_refill=6
PASS the buffer fits existing capacity again
```

## 09 Static capacity (alpha)

**Purpose:** a static NodePool keeps a fixed number of nodes without pods, follows `kubectl scale` and stops at `limits.nodes`.

**Configuration:** the NodePool `static` has `replicas: 2` and `limits.nodes: "4"` and uses On-Demand capacity.

**Steps:**

1. Create the NodePool and wait for two ready nodes.
2. Wait 90 seconds and check that the empty nodes remain.
3. Scale to 3, then to 5 and then to 1 replica.

**Result:** two `c6g.large` nodes were ready 45 seconds after the NodePool was created, and they remained without any pods. The third node was ready 44 seconds after the scale to 3. The scale to 5 stopped at four nodes, and Karpenter logged that the node limit was reached. The scale to 1 removed three nodes at the same time within 44 seconds.

```text
== Create a static NodePool with 2 replicas
RESULT create_to_2_nodes_seconds=45

== Check that empty static nodes are not consolidated
PASS 2 empty static nodes remain after 90 seconds

== Scale to 3 replicas
RESULT scale_2_to_3_seconds=44

== Scale to 5 replicas, above limits.nodes (4)
RESULT nodes_with_5_replicas=4
PASS the NodePool stops at limits.nodes (4)

== Scale to 1 replica
RESULT scale_to_1_seconds=44
PASS the NodePool scaled down to 1 node

== Karpenter log
INFO provisioning nodeclaims to satisfy replica count nodepool=static
INFO nodepool node limit reached nodepool=static
INFO deprovisioning nodeclaims to satisfy replica count nodepool=static
```

## 10 NodeOverlay (alpha)

**Purpose:** a price overlay changes which instance type Karpenter selects, and consolidation reacts to it.

**Configuration:** the NodePool `overlay` allows On-Demand amd64 instances of the categories c and m with 2 vCPUs. The NodeOverlay `prefer-m7i` lowers the price that Karpenter assumes for On-Demand `m7i` instances by 60%.

**Steps:**

1. Run one pod and record the instance type.
2. Apply the NodeOverlay and wait until it is ready.
3. Wait until consolidation has replaced the node with an `m7i` instance.

**Result:** without the overlay, Karpenter selected a `c6a.large`. The overlay was ready within 5 seconds. About 20 seconds after it was applied, consolidation decided to replace the node, and the pod ran on an `m7i.large` after 86 seconds. The replacement was ready before the old node was drained. The overlay changed the decision of Karpenter only and not the price of the instance.

```text
== Baseline without an overlay
RESULT baseline_instance_type=c6a.large

== Apply a NodeOverlay with a 60% discount for m7i
ValidationSucceeded=True ValidationSucceeded
Ready=True Ready

== Wait for consolidation to move the pod to m7i
RESULT overlay_to_replacement_seconds=86
RESULT replaced_by=consolidation
RESULT final_instance_type=m7i.large
PASS the pod runs on m7i after the overlay

== Karpenter log
INFO disrupting node(s) decision=replace command=Underutilized: replace: nodepools=[overlay]: [node-1] -> [1 replacement]
INFO created nodeclaim nodepool=overlay nodeclaim=overlay-q2bbg
INFO launched nodeclaim nodeclaim=overlay-q2bbg instance-type=m7i.large
INFO registered nodeclaim nodeclaim=overlay-q2bbg node=node-2
INFO initialized nodeclaim nodeclaim=overlay-q2bbg node=node-2
INFO tainted node nodeclaim=overlay-wz2p8 node=node-1
INFO deleted node nodeclaim=overlay-wz2p8 node=node-1
INFO deleted nodeclaim nodeclaim=overlay-wz2p8 node=node-1
```

## 11 Node repair (alpha)

**Purpose:** Karpenter replaces a node whose kubelet no longer reports, after a toleration of 30 minutes.

**Configuration:** the NodePool `repair` disables consolidation, sets `terminationGracePeriod: 15m` and has a budget of one node for the reason `Unhealthy`. Three pods with pod anti-affinity need three nodes. One unhealthy node out of three does not pause the repair, because the threshold of 20% rounds up to one node.

**Steps:**

1. Create the three nodes.
2. Stop the kubelet on one of them through AWS Systems Manager.
3. Measure the time until the node is `NotReady`.
4. Wait until Karpenter has repaired the node and all three pods run.

**Result:**

| Event | Observation |
|---|---|
| Kubelet stopped | The node was `NotReady` 48 seconds later |
| Five minutes after the node became unreachable | Kubernetes evicted the pod, and Karpenter launched a node for it |
| 1,801 seconds after `NotReady` | Karpenter started the repair with the reason `NodeStatusUnknown`. It launched no replacement, because the evicted pod already ran elsewhere |
| 6 seconds after the start of the repair | The drain was complete, because no pod was left on the node |
| 31 seconds after the start of the repair | The node and its NodeClaim were gone |

The time limit of this drain was 10 minutes, as defined by the repair policy, and not the 15 minutes of the NodePool.

```text
== Wait for node repair (toleration 1800s for Ready=Unknown)
RESULT kubelet_stop_to_not_ready_seconds=48
RESULT not_ready_to_repair_seconds=1801
RESULT repair_to_node_removed_seconds=31
PASS Karpenter waited for the toleration before the repair
PASS the unhealthy node is removed
PASS all 3 pods are running

== Karpenter log
INFO disrupting node(s) decision=delete command=Unhealthy: delete: nodepools=[repair]: [node-1]
INFO selected repair policy node=node-1 reason=NodeStatusUnknown
INFO tainted node nodeclaim=repair-7smcz node=node-1
INFO deleted node nodeclaim=repair-7smcz node=node-1
INFO deleted nodeclaim nodeclaim=repair-7smcz node=node-1

== Karpenter events
Node node-1 Ready Status condition transitioned, Type: Ready, Status: True -> Unknown, Reason: NodeStatusUnknown, Message: Kubelet stopped posting node status.
NodeClaim repair-7smcz DisruptionTerminating Disrupting NodeClaim: Unhealthy
```

The EKS console during the toleration. The failed node reports `Unknown`, and the replacement node already runs the evicted pod. The node names are masked.

![EKS console with one node in the state Unknown, three other workload nodes and two system nodes in the state Ready](images/11-node-repair-nodes.png)

The events of the failed node show the transition of its conditions to `Unknown`:

![Events of the failed node: Ready and the pressure conditions change to Unknown with the reason NodeStatusUnknown](images/11-node-repair-events.png)

## Teardown

After all scenarios, the deployment was removed with the ordered teardown. Terraform destroyed all 99 resources, and all 18 checks for remaining resources passed. One warning remained: the Resource Groups Tagging API still listed resources that were already deleted. The API of each service confirmed that none of them existed any more. [Cleanup](cleanup.md) describes the procedure.

## Offline validation

These tests need no AWS account and no cluster:

```bash
make test-guards
make test-terraform
make lint
```

| Test | Scope |
|---|---|
| `make test-guards` | 90 tests in [tests/guards/](../tests/guards/). Every test runs a copy of the scripts with simulated `aws`, `kubectl`, `terraform` and `curl` commands and checks both the message and the calls that were made |
| `make test-terraform` | Five runs with mocked providers in [terraform/tests/](../terraform/tests/). They check the account and tag rules, the Helm values, the target of the AWS FIS experiment, the rejection of an open API endpoint and the plan for a new IP address |
| `make lint` | Formatting, static analysis, security scans, manifest schemas, shell scripts and documentation links |

The guard tests cover these failures:

| Failure | Expected behaviour |
|---|---|
| Wrong AWS account or region, credentials or endpoints from the environment | The script stops before its first change |
| Wrong kubeconfig, context or API endpoint | No `kubectl` command reaches a cluster |
| State bucket without ownership tags, or with the tags of another project | The bucket is neither used nor changed |
| Backend configuration, state content or saved plan of another deployment | Nothing is planned or applied |
| Kubernetes API not reachable during a plan | The plan stops, because Terraform would take the Helm releases for deleted |
| Access denied, expired credentials, network failure or an unexpected answer during the cleanup | The cleanup stops, and the check reports an incomplete result |
| Resources without ownership tags | They are not deleted |
| Deletion without a matching confirmation | Nothing is changed |

A run against a local mock of the AWS APIs also covered the complete life cycle: bootstrap, plan, apply, destroy, cleanup check and deletion of the state. It included the [migration of a state](operations.md#move-a-state-from-the-previous-key), the [restore of an earlier version](operations.md#restore-an-earlier-version) and the AWS CLI commands for the [recovery from an interruption](cleanup.md#recover-from-an-interruption). The run used the AWS CLI, Terraform and a reduced module without a Kubernetes cluster. The mock is not part of this repository.
