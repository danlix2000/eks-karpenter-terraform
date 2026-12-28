# Testing

Eleven scenarios test the Karpenter features described in [karpenter-features.md](karpenter-features.md) on a real EKS cluster. Each scenario is a directory in [tests/scenarios/](../tests/scenarios/) with its manifests and a `run.sh` script that applies them, waits for the expected behaviour, measures it, checks the result and cleans up. [scripts.md](scripts.md) explains the scripts and helpers behind them.

Every scenario section below shows the steps, the expected result, what happened on AWS and the output of the scenario. The runs used Karpenter v1.16.0 and Kubernetes 1.37 in us-east-1. The output blocks are excerpts from the scenario logs: timestamps are removed, and node and pod tables show only the relevant columns.

## Before you start

The scenarios need the deployed environment and the Karpenter configuration:

```bash
make init
make plan
make apply
make kubeconfig
make karpenter
```

`make karpenter` also creates the `karpenter-tests` namespace and runs every scenario manifest through a server-side dry run, so the CRD validation rules are checked before any scenario starts.

All eleven scenarios take about 1 hour 45 minutes. An `aws login` session lasts up to 12 hours, so sign in again first if the session is more than 9 hours old.

## Running a scenario

```bash
make test-list
make test SCENARIO=01-provisioning
```

- Each run writes its full output to `tests/results/<scenario>-run-<timestamp>.log` (git-ignored).
- Lines that start with `RESULT` hold the measured values. Lines that start with `PASS` or `FAIL` are the checks. The run exits with a non-zero status if any check fails.
- At the end, the scenario deletes its resources and waits until its NodePool has no NodeClaims left, so the next scenario starts from a clean state.
- If the Kubernetes API cannot be read three times in a row, for example because the session expired, the wait stops and the run fails instead of recording a false result. Sign in again, then run `make test-cleanup` and the scenario again.
- To inspect the resources after a run, keep them and clean up later:

```bash
KEEP_RESOURCES=true make test SCENARIO=04-disruption-budgets
make test-cleanup SCENARIO=04-disruption-budgets
```

Watch Karpenter in a second terminal while a scenario runs:

```bash
export KUBECONFIG="$PWD/.kube/eks-karpenter-demo.config"
kubectl get nodeclaims -w
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter -f | jq -r '"\(.time) \(.message)"'
eks-node-viewer --resources cpu,memory --extra-labels karpenter.sh/nodepool,karpenter.sh/capacity-type
```

## Order and duration

Run the scenarios one at a time, in order. Times include clean-up and are rounded to the nearest minute.

| Scenario | Duration | Peak Karpenter nodes |
|---|---|---|
| 01-provisioning | 3 minutes | 1 |
| 02-spot-and-graviton | 4 minutes | 2 |
| 03-consolidation | 9 minutes | 2 |
| 04-disruption-budgets | 10 minutes | 7 |
| 05-drift | 6 minutes | 4 |
| 06-expiration | 16 minutes | 2 |
| 07-spot-interruption | 4 minutes | 2 |
| 08-capacity-buffer | 6 minutes | 6 |
| 09-static-capacity | 6 minutes | 4 |
| 10-node-overlay | 4 minutes | 2 |
| 11-node-repair | 34 minutes | 4 |

Scenario 11 runs longest because of the 30-minute repair toleration.

## Results

All eleven scenarios passed. The sections below give the details and the output.

| Scenario | Outcome | Key measurement |
|---|---|---|
| [01-provisioning](#01-provisioning) | Passed | 10 pods on one `c7g.4xlarge` Spot node, all running 44 seconds after the scale-up |
| [02-spot-and-graviton](#02-spot-and-graviton) | Passed | arm64, amd64 and on-demand pods placed by their node selectors, all running after 51 seconds |
| [03-consolidation](#03-consolidation) | Passed | `c7g.4xlarge` replaced by a `c6a.xlarge` (Spot-to-Spot) 82 seconds after the scale-down |
| [04-disruption-budgets](#04-disruption-budgets) | Passed | Scheduled budget held all drift, then five replacements one at a time in 292 seconds, `do-not-disrupt` node untouched |
| [05-drift](#05-drift) | Passed | AMI rollout to `al2023@v20261220` one node at a time in 179 seconds |
| [06-expiration](#06-expiration) | Passed | Node expired at 600 seconds, and `terminationGracePeriod` ended its drain 301 seconds later, despite a blocking PodDisruptionBudget |
| [07-spot-interruption](#07-spot-interruption) | Passed | Interruption handled 13 seconds after the FIS experiment started, pods on a replacement Spot node after 69 seconds |
| [08-capacity-buffer](#08-capacitybuffer-alpha) | Passed | Consumer pods running on the three buffer nodes 12 seconds after the scale-up, buffer restored 57 seconds after it |
| [09-static-capacity](#09-static-capacity-alpha) | Passed | Two empty nodes kept, `kubectl scale` added a node in 44 seconds, `limits.nodes` stopped a scale to five replicas at four nodes |
| [10-node-overlay](#10-nodeoverlay-alpha) | Passed | A 60% `priceAdjustment` on `m7i` made consolidation replace a `c6a.large` with an `m7i.large`, pod moved within 86 seconds |
| [11-node-repair](#11-node-repair-alpha) | Passed | Node repaired 30 minutes and 1 second after `Ready` turned `Unknown`, and removed 31 seconds later |

## Shared configuration

- Scenarios 01 to 03 use the `general` NodePool and the shared `inflate` Deployment from [kubernetes/workloads/](../kubernetes/workloads/).
- Scenarios 04 to 11 create their own NodePool with the taint `scenario=<name>:NoSchedule` and a matching label. Their pods tolerate the taint and select the label, so each scenario's nodes stay separate.
- Test pods run `public.ecr.aws/eks-distro/kubernetes/pause:3.10` (amd64 and arm64), set CPU and memory requests, and comply with the `restricted` Pod Security Standards profile.

## 01 Provisioning

**Proves:** pending pods trigger right-sized nodes within seconds, without node groups.

**Steps:**

1. Scale `inflate` (1 vCPU and 1.5 GiB per pod) from 0 to 10 replicas.
2. Measure the time until the first NodeClaim exists and until all pods run.
3. Record the instance types, capacity types and architectures Karpenter chose.
4. Scale to 0 and wait for empty-node consolidation to remove the nodes.

**Expected result:** a NodeClaim within about 10 seconds, all pods running within about 90 seconds, a small number of mostly Spot nodes sized for the pods.

**Measured:** `pending_to_first_nodeclaim_seconds`, `pending_to_all_pods_running_seconds`, `nodeclaims`, `instance_types`, `capacity_types`, `architectures`.

**Result:** all checks passed. Karpenter created a NodeClaim 2 seconds after the scale-up and packed all 10 pods onto one `c7g.4xlarge` Spot node (Graviton, 16 vCPU, the largest size the `general` NodePool allows). The instance launched 4 seconds after the NodeClaim was created, registered after 20 seconds and was initialised after 36 seconds. All pods were running 44 seconds after the scale-up. Clean-up removed the node 111 seconds after the Deployment was deleted.

**Output:**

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

## 02 Spot and Graviton

**Proves:** one NodePool serves Graviton and x86 pods and both capacity types, driven only by pod node selectors.

**Steps:**

1. Deploy `arm64-app` (2 replicas, `kubernetes.io/arch: arm64`), `amd64-app` (2 replicas, `kubernetes.io/arch: amd64`) and `on-demand-app` (1 replica, `karpenter.sh/capacity-type: on-demand`).
2. Check the architecture and capacity type of the node behind every pod.

**Expected result:** arm64 pods on Graviton nodes, amd64 pods on x86 nodes, the on-demand pod on an on-demand node. Pods without a capacity type selector run on Spot, unless Karpenter packs them onto the same NodeClaim as the on-demand pod, which their requirements allow.

**Measured:** `pending_to_all_pods_running_seconds` and the instance type, architecture and capacity type for each Deployment.

**Result:** all checks passed. Karpenter created two NodeClaims in the same scheduling round. The two arm64 pods and the on-demand pod shared an on-demand `c6g.xlarge` (Graviton), because their requirements were compatible, and the two amd64 pods ran on a Spot `c7i-flex.xlarge`. All five pods were running after 51 seconds.

**Output:**

```text
== Deploy arm64, amd64 and on-demand workloads
RESULT pending_to_all_pods_running_seconds=51

== Result
NAME                          STATUS   INSTANCE-TYPE     CAPACITY-TYPE   ARCH    ZONE
ip-10-0-40-25.ec2.internal    Ready    c6g.xlarge        on-demand       arm64   us-east-1c
ip-10-0-41-138.ec2.internal   Ready    c7i-flex.xlarge   spot            amd64   us-east-1c
NAME                             READY   STATUS    NODE
amd64-app-78bb57d96f-4rxhw       1/1     Running   ip-10-0-41-138.ec2.internal
amd64-app-78bb57d96f-hwjt6       1/1     Running   ip-10-0-41-138.ec2.internal
arm64-app-6d9f4b6789-76k7h       1/1     Running   ip-10-0-40-25.ec2.internal
arm64-app-6d9f4b6789-l7ljx       1/1     Running   ip-10-0-40-25.ec2.internal
on-demand-app-599b67dc95-mx9bx   1/1     Running   ip-10-0-40-25.ec2.internal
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

**Proves:** Karpenter removes or replaces underutilised nodes after a scale-down and deletes empty nodes.

**Steps:**

1. Scale `inflate` to 10 replicas and record the nodes.
2. Scale to 3 replicas. Wait for the first consolidation action and then for the NodePool to stay unchanged for two minutes.
3. Scale to 0 and wait until no NodeClaims remain.

**Expected result:** fewer or cheaper nodes after the scale-down to 3, with `disrupting node(s)` log entries for reason `Underutilized` (delete or replace). All nodes removed after the scale to 0. Spot-to-Spot replacements (alpha) are possible because the `general` NodePool allows many instance types.

**Measured:** `nodes_for_10_replicas`, `nodes_for_3_replicas`, `vcpus_for_10_replicas`, `vcpus_for_3_replicas`, the instance types before and after, `scale_down_to_first_consolidation_seconds`, `scale_down_to_stable_seconds`, `scale_to_zero_until_no_nodes_seconds`.

**Result:** all checks passed. Ten replicas ran on one `c7g.4xlarge` Spot node (16 vCPU). Karpenter replaced it with a `c6a.xlarge` Spot node (4 vCPU) 82 seconds after the scale-down to 3 and logged `Underutilized ... replace ... -> [1 replacement] (savings: $0.17)`, an estimated saving of USD 0.17 per hour. This was a Spot-to-Spot replacement (alpha): the launch request listed 15 cheaper instance types, the minimum Karpenter requires for a single-node Spot-to-Spot consolidation. After the scale to 0, empty-node consolidation (`Empty ... delete`) removed the last node within 124 seconds.

**Output:**

```text
== Scale inflate to 10 replicas
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-32-193.ec2.internal   Ready    c7g.4xlarge     spot            arm64   us-east-1c
RESULT nodes_for_10_replicas=1
RESULT vcpus_for_10_replicas=16
RESULT instance_types_for_10_replicas=c7g.4xlarge x1

== Scale inflate to 3 replicas (underutilised consolidation)
RESULT scale_down_to_first_consolidation_seconds=82
RESULT scale_down_to_stable_seconds=276
NAME                         STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-29-94.ec2.internal   Ready    c6a.xlarge      spot            amd64   us-east-1b
RESULT nodes_for_3_replicas=1
RESULT vcpus_for_3_replicas=4
RESULT instance_types_for_3_replicas=c6a.xlarge x1
PASS NodePool vCPU capacity went down after scaling to 3 replicas
PASS 3 inflate pods are running

== Consolidation decisions
INFO disrupting node(s) decision=replace
INFO deleted node nodeclaim=general-2g79j node=ip-10-0-32-193.ec2.internal
INFO deleted nodeclaim nodeclaim=general-2g79j node=ip-10-0-32-193.ec2.internal

== Scale inflate to 0 replicas (empty node consolidation)
RESULT scale_to_zero_until_no_nodes_seconds=124
PASS all nodes in NodePool general are removed
INFO disrupting node(s) decision=delete
```

## 04 Disruption budgets

**Proves:** budgets limit drift replacement to one node at a time, a scheduled budget blocks all disruption in a time window, and `karpenter.sh/do-not-disrupt` protects a node from drift.

**Configuration:** NodePool `budgets` with two budgets: `nodes: "1"` for `Drifted` and `nodes: "0"` for `Underutilized`. Six pods with required pod anti-affinity force six nodes. One of them, `protected-app`, carries `karpenter.sh/do-not-disrupt: "true"`. The NodePool uses on-demand capacity, because Spot interruptions ignore budgets and would distort the concurrency measurement. It sets no `terminationGracePeriod`, because one would let drift select nodes that run `do-not-disrupt` pods.

**Steps:**

1. Create the six nodes.
2. Add a budget `nodes: "0"` with a schedule that starts at the current minute and lasts 10 minutes.
3. Change a label in the NodePool template, which drifts all six NodeClaims.
4. Watch for two minutes and confirm that no node is disrupted.
5. Remove the scheduled budget and watch the drift replacement until only the protected node remains drifted. Track the highest number of nodes disrupted at the same time, counted as Karpenter counts them against a budget: nodes being disrupted whose instance is not yet terminating.

**Expected result:** no disruption while the scheduled budget is active. Afterwards, five nodes replaced one at a time, and the protected node untouched and still drifted.

**Measured:** `drift_detection_seconds`, `disruptions_during_blocked_window`, `drift_replacement_seconds`, `max_concurrent_disruptions`.

**Result:** all checks passed. Six on-demand `c6g.large` nodes were running after 47 seconds. Changing the template label marked all six NodeClaims as drifted within 2 seconds, and the scheduled `nodes: "0"` budget held them for the two-minute observation with no disruption. While the window was active, Karpenter published `DisruptionBlocked` events with the message `No allowed disruptions for disruption reason Drifted due to blocking budget`. After the scheduled budget was removed, Karpenter replaced the five unprotected nodes one at a time in 290 seconds. Each `Drifted ... replace` command launched a replacement, waited until it was initialised (about 40 seconds) and only then drained the old node. The highest number of nodes counted against the budget was 1. The node with the `do-not-disrupt` pod stayed untouched and drifted, and all six pods kept running. The output shows the first of the five replacements in the Karpenter log.

**Output:**

```text
== Create 6 nodes
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-34-67.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-37-49.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-38-209.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-41-181.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-46-41.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-47-96.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1c
RESULT protected_node=ip-10-0-37-49.ec2.internal

== Trigger drift by changing the NodePool template
Done after 2s: all 6 NodeClaims marked as drifted
RESULT drift_detection_seconds=2
Highest concurrent disruptions: 0
RESULT disruptions_during_blocked_window=0
PASS the scheduled budget blocks drift replacement

== Remove the scheduled budget
Nodes disrupted at the same time: 1
Done after 290s, highest concurrent disruptions: 1
RESULT drift_replacement_seconds=292
RESULT max_concurrent_disruptions=1
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-10-57.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1a
ip-10-0-16-204.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b
ip-10-0-21-26.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1b
ip-10-0-24-90.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1b
ip-10-0-29-183.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b
ip-10-0-37-49.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1c
PASS drift replaced at most one node at a time
PASS drift replaced at least one node
PASS the do-not-disrupt node is still running
PASS the do-not-disrupt node is the only drifted node
PASS all 6 pods are running

== Karpenter log
INFO disrupting node(s) decision=replace command=Drifted/488591ec-0696-4c8a-9e42-1545f987bc1e: replace: nodepools=[budgets]: [ip-10-0-41-181.ec2.internal] -> [1 replacement] (savings: $0.00)
INFO created nodeclaim nodepool=budgets nodeclaim=budgets-pn7hc
INFO launched nodeclaim nodeclaim=budgets-pn7hc instance-type=c6g.large
INFO registered nodeclaim nodeclaim=budgets-pn7hc node=ip-10-0-16-204.ec2.internal
INFO initialized nodeclaim nodeclaim=budgets-pn7hc node=ip-10-0-16-204.ec2.internal
INFO tainted node nodeclaim=budgets-stjrx node=ip-10-0-41-181.ec2.internal
INFO deleted node nodeclaim=budgets-stjrx node=ip-10-0-41-181.ec2.internal
INFO deleted nodeclaim nodeclaim=budgets-stjrx node=ip-10-0-41-181.ec2.internal

== Karpenter events
NodePool budgets DisruptionBlocked No allowed disruptions for disruption reason Drifted due to blocking budget
NodePool budgets DisruptionBlocked No allowed disruptions for disruption reason Underutilized due to blocking budget
NodeClaim budgets-cq2pb DisruptionBlocked Pod has "karpenter.sh/do-not-disrupt" annotation (Pod=karpenter-tests/protected-app-747bb48d88-r2n4l)
Node ip-10-0-37-49.ec2.internal DisruptionBlocked Pod has "karpenter.sh/do-not-disrupt" annotation (Pod=karpenter-tests/protected-app-747bb48d88-r2n4l)
```

## 05 Drift

**Proves:** changing the AMI alias in an EC2NodeClass rolls every node to the new AMI within the disruption budget.

**Configuration:** EC2NodeClass `drift-demo` with `al2023@v20261216`, NodePool `drift` (on-demand capacity, for the same reason as scenario 04) with a budget of one node, three pods with pod anti-affinity.

**Steps:**

1. Create three nodes and record their AMI IDs.
2. Change `amiSelectorTerms` to `al2023@v20261220`.
3. Wait until the EC2NodeClass resolves the new AMIs and the NodeClaims are marked as drifted.
4. Watch until every NodeClaim runs a new AMI, tracking concurrent disruptions.

**Expected result:** drift detected within a few minutes, three replacements one at a time, all nodes on the new AMI, pods running throughout on the remaining nodes.

**Measured:** the old and new AMI IDs, `ami_change_to_drift_detection_seconds`, `drift_replacement_seconds`, `max_concurrent_disruptions`.

**Result:** all checks passed. Three on-demand `c6a.large` nodes started on `al2023@v20261216` (`ami-0c4b9ef5f9400717a`, kubelet v1.37.3). Two seconds after the alias changed to `al2023@v20261220`, the EC2NodeClass resolved the five AMIs of the new release (standard for x86_64 and arm64, NVIDIA for both, Neuron for x86_64), and the first NodeClaim was marked as drifted 9 seconds after the change. Karpenter replaced the nodes one at a time, waiting for each new node to be initialised before it drained the old one, and finished 179 seconds after the change. All nodes then ran `ami-0d2658f1929148bea` with kubelet v1.37.4, so the drift rollout also delivered the Kubernetes patch release. The output shows the first of the three replacements in the Karpenter log.

**Output:**

```text
== Create 3 nodes on al2023@v20261216
RESULT old_ami_alias=al2023@v20261216

== Change the AMI alias to al2023@v20261220
Done after 2s: EC2NodeClass resolves the new AMIs
RESULT new_ami_alias=al2023@v20261220
Done after 3s: first NodeClaim marked as drifted
RESULT ami_change_to_drift_detection_seconds=9
Nodes disrupted at the same time: 1
Done after 170s, highest concurrent disruptions: 1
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
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-21-127.ec2.internal   Ready    c6a.large       on-demand       amd64   us-east-1b
ip-10-0-29-143.ec2.internal   Ready    c6a.large       on-demand       amd64   us-east-1b
ip-10-0-47-223.ec2.internal   Ready    c6a.large       on-demand       amd64   us-east-1c
PASS every node runs an AMI from al2023@v20261220
PASS no node runs an AMI from al2023@v20261216
PASS drift replaced at most one node at a time
PASS all 3 pods are running

== Karpenter log
INFO disrupting node(s) decision=replace command=Drifted/b3b40185-d49b-4cd8-9e71-271e5a6ebfde: replace: nodepools=[drift]: [ip-10-0-36-13.ec2.internal] -> [1 replacement] (savings: $0.00)
INFO created nodeclaim nodepool=drift nodeclaim=drift-m6vqx
INFO launched nodeclaim nodeclaim=drift-m6vqx instance-type=c6a.large
INFO registered nodeclaim nodeclaim=drift-m6vqx node=ip-10-0-21-127.ec2.internal
INFO initialized nodeclaim nodeclaim=drift-m6vqx node=ip-10-0-21-127.ec2.internal
INFO tainted node nodeclaim=drift-lqh76 node=ip-10-0-36-13.ec2.internal
INFO deleted node nodeclaim=drift-lqh76 node=ip-10-0-36-13.ec2.internal
INFO deleted nodeclaim nodeclaim=drift-lqh76 node=ip-10-0-36-13.ec2.internal
```

## 06 Expiration

**Proves:** `expireAfter` replaces a node at the end of its lifetime, and `terminationGracePeriod` ends a drain that a PodDisruptionBudget blocks.

**Configuration:** NodePool `expiring` with `expireAfter: 10m` and `terminationGracePeriod: 5m`, using on-demand capacity so that a Spot interruption cannot end the node's life early. One pod with a PodDisruptionBudget of `minAvailable: 1`, so it can never be evicted.

**Steps:**

1. Create the node and record the NodeClaim creation time.
2. Wait until Karpenter starts to delete the NodeClaim.
3. Wait until the NodeClaim is gone and the pod runs on a new node.

**Expected result:** deletion starts about 10 minutes after creation. The drain is blocked by the PodDisruptionBudget until the grace period ends, then Karpenter deletes the pod and the node within about 5 minutes.

**Measured:** `nodeclaim_age_at_expiry_seconds` (from the NodeClaim creation and deletion timestamps), `expiry_to_node_removed_seconds`, `expiry_to_pod_running_on_new_node_seconds`.

**Result:** all checks passed. The NodeClaim (`c6g.large`, on-demand) was deleted exactly 600 seconds after it was created. One second after expiry, Karpenter created a NodeClaim for the pod that had to move, and the new node was initialised 40 seconds after expiry. The PodDisruptionBudget blocked the eviction (`FailedDraining`, `Pdb prevents pod evictions`), and Karpenter announced `TerminationGracePeriodExpiring` with a deadline 5 minutes after expiry. 27 seconds before the deadline it deleted the pod, granting it 26 of its 30 seconds of `terminationGracePeriodSeconds` so that it finished terminating in time, and bypassing the PodDisruptionBudget. The old node was removed 301 seconds after expiry, and the pod was running on the new node 310 seconds after expiry.

**Output:**

```text
== Create one node with a pod that cannot be evicted
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-23-198.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b
RESULT nodeclaim=expiring-tntwk

== Wait for expiration (expireAfter 10m)
RESULT nodeclaim_age_at_expiry_seconds=600

== Wait for the drain to finish (terminationGracePeriod 5m)
RESULT expiry_to_node_removed_seconds=301
RESULT expiry_to_pod_running_on_new_node_seconds=310
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-42-205.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
NAME                            READY   STATUS    NODE
expiring-app-7795d8c79d-tdrn5   1/1     Running   ip-10-0-42-205.ec2.internal
PASS the node expired after expireAfter
PASS the node expired within two minutes of expireAfter
PASS terminationGracePeriod bounded the blocked drain
PASS the pod runs on a new node

== Karpenter events
NodeClaim expiring-tntwk DisruptionBlocked Pdb prevents pod evictions (PodDisruptionBudget=[karpenter-tests/expiring-app])
Node ip-10-0-23-198.ec2.internal DisruptionBlocked Pdb prevents pod evictions (PodDisruptionBudget=[karpenter-tests/expiring-app])
Node ip-10-0-23-198.ec2.internal FailedDraining Failed to drain node, 1 pods are waiting to be evicted
Pod expiring-app-7795d8c79d-rjtlb Disrupted Deleting the pod to accommodate the terminationTime ... of the node. The pod was granted 26 seconds of grace-period of its 30 terminationGracePeriodSeconds. This bypasses the PDB of the pod and the do-not-disrupt annotation.
```

## 07 Spot interruption

**Proves:** Karpenter receives a Spot interruption warning through EventBridge and SQS, and moves the workload before EC2 reclaims the instance.

**Configuration:** NodePool `spot-interruption` (Spot only). The FIS experiment template from [terraform/fis.tf](../terraform/fis.tf) targets one running instance tagged `karpenter.sh/nodepool=spot-interruption` and sends the interruption warning two minutes before the interruption.

**Steps:**

1. Run two pods on a Spot node.
2. Start the FIS experiment with `aws fis start-experiment`.
3. Measure when Karpenter starts to drain the interrupted node, when the replacement NodeClaim is ready, when the pods run on it, and when the interrupted NodeClaim is gone.

**Expected result:** the drain starts within seconds of the warning, and the pods run on the replacement node within the two-minute warning period.

**Measured:** `fis_experiment_id`, `notice_to_drain_seconds`, `notice_to_replacement_ready_seconds`, `notice_to_pods_rescheduled_seconds`, `notice_to_interrupted_node_removed_seconds`, `fis_experiment_status`. The `notice_to_*` values count from the start of the experiment.

**Result:** all checks passed. The workload ran on a Spot `c6a.large` in us-east-1b. Karpenter received the rebalance recommendation and the interruption warning from the SQS queue 13 seconds after AWS FIS started the experiment, cordoned the node and, 1.5 seconds later, created a replacement NodeClaim. According to the Karpenter log, the interrupted node was deleted 43 seconds after the start, well before EC2 would reclaim it at the end of the two-minute warning, and the replacement, a Spot `c7i-flex.large` in us-east-1c, was initialised after 52 seconds. Both pods were running on it after 69 seconds. The script checks each step in turn, polling every few seconds, so a `RESULT` value can be later than the log entry. The interrupted NodeClaim was gone after 43 seconds, but the script only checked for it once the pods ran.

**Output:**

```text
== Run the workload on Spot capacity
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-16-122.ec2.internal   Ready    c6a.large       spot            amd64   us-east-1b
PASS the workload runs on Spot capacity

== Start the AWS FIS Spot interruption experiment
RESULT notice_to_drain_seconds=13
RESULT notice_to_replacement_ready_seconds=62
RESULT notice_to_pods_rescheduled_seconds=69
RESULT notice_to_interrupted_node_removed_seconds=71
RESULT fis_experiment_status=completed

== Result
NAME                        STATUS   INSTANCE-TYPE    CAPACITY-TYPE   ARCH    ZONE
ip-10-0-34-5.ec2.internal   Ready    c7i-flex.large   spot            amd64   us-east-1c
NAME                               READY   STATUS    NODE
interruption-app-6cb4fdc9f-77m42   1/1     Running   ip-10-0-34-5.ec2.internal
interruption-app-6cb4fdc9f-jvnlr   1/1     Running   ip-10-0-34-5.ec2.internal
PASS Karpenter drained the interrupted node
PASS all pods run on replacement capacity
PASS pods were rescheduled within the two-minute notice period

== Karpenter log
INFO initiating delete from interruption message nodeclaim=spot-interruption-gnm4g node=ip-10-0-16-122.ec2.internal
INFO tainted node nodeclaim=spot-interruption-gnm4g node=ip-10-0-16-122.ec2.internal
INFO found provisionable pod(s)
INFO created nodeclaim nodepool=spot-interruption nodeclaim=spot-interruption-pnt94
INFO launched nodeclaim nodeclaim=spot-interruption-pnt94 instance-type=c7i-flex.large
INFO registered nodeclaim nodeclaim=spot-interruption-pnt94 node=ip-10-0-34-5.ec2.internal
INFO deleted node nodeclaim=spot-interruption-gnm4g node=ip-10-0-16-122.ec2.internal
INFO deleted nodeclaim nodeclaim=spot-interruption-gnm4g node=ip-10-0-16-122.ec2.internal
INFO initialized nodeclaim nodeclaim=spot-interruption-pnt94 node=ip-10-0-34-5.ec2.internal

== Karpenter events
NodeClaim spot-interruption-gnm4g SpotRebalanceRecommendation Spot rebalance recommendation was triggered
NodeClaim spot-interruption-gnm4g SpotInterrupted Spot interruption warning was triggered
NodeClaim spot-interruption-gnm4g TerminatingOnInterruption Interruption triggered termination for the NodeClaim
```

## 08 CapacityBuffer (alpha)

**Proves:** a CapacityBuffer keeps spare nodes ready, new pods start on them without waiting for an instance launch, and Karpenter refills the buffer afterwards.

**Configuration:** NodePool `buffer` using on-demand capacity with consolidation after 1 minute, a PodTemplate `buffer-chunk` (1 vCPU and 1 GiB), a CapacityBuffer with 3 replicas, and a `buffer-consumer` Deployment of the same shape, starting at 0 replicas.

**Steps:**

1. Create the buffer and wait until its `Provisioning` condition reports that the virtual pods fit existing capacity.
2. Wait two minutes and confirm that the empty buffer nodes are not consolidated.
3. Scale `buffer-consumer` to 3 replicas and measure the time until the pods run.
4. Wait for the buffer to refill on new nodes.

**Expected result:** the buffer nodes survive consolidation, consumer pods run within a few seconds on the existing buffer nodes, and new nodes restore the buffer.

**Measured:** `buffer_provisioned_seconds`, `buffer_nodes`, `scale_up_to_pods_running_seconds`, `buffer_refill_seconds`, `nodes_after_refill`.

**Result:** all checks passed. The CapacityBuffer's three virtual pods made Karpenter create three NodeClaims at once, and three on-demand `c6g.large` nodes were initialised 40 seconds later. The buffer reported `ReadyForProvisioning=True` and `Provisioning=True` with the reason `FitsExistingCapacity: All 3 virtual pods fit on existing capacity`. The empty buffer nodes survived two minutes, twice the `consolidateAfter` value. Scaling the consumer to three replicas started the pods on the buffer nodes in 12 seconds, without an instance launch. In the same scheduling round Karpenter created three new NodeClaims for the displaced virtual pods, and the buffer fitted existing capacity again 57 seconds after the scale-up, with six nodes in total.

**Output:**

```text
== Create the CapacityBuffer
RESULT buffer_provisioned_seconds=78
Provisioning=True FitsExistingCapacity: All 3 virtual pods fit on existing capacity
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-34-186.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-37-148.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-44-173.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
RESULT buffer_nodes=3

== Check that empty consolidation keeps the buffer nodes
PASS buffer nodes survive consolidateAfter (1m) with no real pods

== Scale the consumer to 3 replicas
RESULT scale_up_to_pods_running_seconds=12
NAME                               READY   STATUS    NODE
buffer-consumer-5b4c5bf55c-bqr5n   1/1     Running   ip-10-0-34-186.ec2.internal
buffer-consumer-5b4c5bf55c-c72dv   1/1     Running   ip-10-0-37-148.ec2.internal
buffer-consumer-5b4c5bf55c-sl45n   1/1     Running   ip-10-0-44-173.ec2.internal
PASS consumer pods run on the pre-provisioned buffer nodes
PASS consumer pods started within 30 seconds

== Wait for Karpenter to refill the buffer
RESULT buffer_refill_seconds=57
Provisioning=True FitsExistingCapacity: All 3 virtual pods fit on existing capacity
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-34-186.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-37-148.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-44-173.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-45-1.ec2.internal     Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-45-56.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1c
ip-10-0-47-244.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1c
RESULT nodes_after_refill=6
PASS the buffer fits existing capacity again
```

## 09 Static capacity (alpha)

**Proves:** a static NodePool keeps a fixed number of nodes without pods, scales with `kubectl scale`, and stops at `limits.nodes`.

**Configuration:** NodePool `static` with `replicas: 2` and `limits.nodes: "4"`, on-demand only.

**Steps:**

1. Create the NodePool and wait for 2 `Ready` nodes.
2. Wait 90 seconds and confirm that the empty nodes remain.
3. Scale to 3, then to 5, then to 1.

**Expected result:** 2 nodes without any pods, 3 after the first scale, 4 (not 5) after the second because of the node limit, and 1 at the end.

**Measured:** `create_to_2_nodes_seconds`, `scale_2_to_3_seconds`, `nodes_with_5_replicas`, `scale_to_1_seconds`.

**Result:** all checks passed. The static NodePool logged `provisioning nodeclaims to satisfy replica count` and had two on-demand `c6g.large` nodes ready 45 seconds after it was created, with no pods. Both empty nodes were still there after 90 seconds. `kubectl scale` to 3 replicas added a node in 44 seconds. Scaling to 5 replicas stopped at four nodes, the `limits.nodes` value, and Karpenter logged `nodepool node limit reached` every 30 seconds. Scaling to 1 replica logged `deprovisioning nodeclaims to satisfy replica count` and removed three nodes at once, leaving one node 44 seconds later.

**Output:**

```text
== Create a static NodePool with 2 replicas
RESULT create_to_2_nodes_seconds=45
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-28-2.ec2.internal     Ready    c6g.large       on-demand       arm64   us-east-1b
ip-10-0-31-144.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b

== Check that empty static nodes are not consolidated
PASS 2 empty static nodes remain after 90 seconds

== Scale to 3 replicas
RESULT scale_2_to_3_seconds=44

== Scale to 5 replicas, above limits.nodes (4)
RESULT nodes_with_5_replicas=4
PASS the NodePool stops at limits.nodes (4)

== Scale to 1 replica
RESULT scale_to_1_seconds=44
NAME                         STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-26-95.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b
PASS the NodePool scaled down to 1 node
replicas=1 nodes=1

== Karpenter log
INFO provisioning nodeclaims to satisfy replica count nodepool=static
INFO provisioning nodeclaims to satisfy replica count nodepool=static
INFO provisioning nodeclaims to satisfy replica count nodepool=static
INFO nodepool node limit reached nodepool=static
INFO nodepool node limit reached nodepool=static
INFO nodepool node limit reached nodepool=static
INFO nodepool node limit reached nodepool=static
INFO deprovisioning nodeclaims to satisfy replica count nodepool=static
```

## 10 NodeOverlay (alpha)

**Proves:** a price overlay changes which instance type Karpenter chooses, and consolidation acts on the new price.

**Configuration:** NodePool `overlay` limited to on-demand, amd64, c and m instance categories with 2 vCPUs. NodeOverlay `prefer-m7i` lowers the simulated price of on-demand `m7i` instances by 60%.

**Steps:**

1. Run one pod and record the baseline instance type, which is expected to be a cheaper family than `m7i`.
2. Apply the NodeOverlay and wait for it to become ready.
3. Wait up to 15 minutes for consolidation to replace the node with an `m7i` instance. If that does not happen, scale the Deployment to 0 and back to 1 to check the launch decision directly.

**Expected result:** the pod ends up on an `m7i.large` instance. The log shows a `replace` consolidation decision or a launch of `m7i`.

**Measured:** `baseline_instance_type`, `final_instance_type`, `replaced_by`, `overlay_to_replacement_seconds`.

**Result:** all checks passed. Without an overlay, Karpenter chose an on-demand `c6a.large`, the cheapest instance type that matched at list price. The NodeOverlay reported `ValidationSucceeded=True` and `Ready=True` 2 seconds after it was applied. Consolidation followed 19 seconds later and logged `Underutilized ... replace ... -> [1 replacement] (savings: $0.04)`: with the 60% adjustment, an `m7i.large` looked USD 0.04 per hour cheaper than the `c6a.large`. The replacement `m7i.large` was initialised before the old node was drained, and the pod was running on it 86 seconds after the overlay was applied. The overlay changes only the price Karpenter uses for its decisions: at list price the `m7i.large` costs more than the `c6a.large`.

**Output:**

```text
== Baseline without an overlay
NAME                        STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-5-53.ec2.internal   Ready    c6a.large       on-demand       amd64   us-east-1a
RESULT baseline_instance_type=c6a.large

== Apply a NodeOverlay with a 60% discount for m7i
ValidationSucceeded=True ValidationSucceeded
Ready=True Ready

== Wait for consolidation to move the pod to m7i
RESULT overlay_to_replacement_seconds=86
RESULT replaced_by=consolidation
RESULT final_instance_type=m7i.large
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-35-199.ec2.internal   Ready    m7i.large       on-demand       amd64   us-east-1c
PASS the pod runs on m7i after the overlay

== Karpenter log
INFO disrupting node(s) decision=replace command=Underutilized/9acc5ee6-d118-495c-9dff-97fc1834e891: replace: nodepools=[overlay]: [ip-10-0-5-53.ec2.internal] -> [1 replacement] (savings: $0.04)
INFO created nodeclaim nodepool=overlay nodeclaim=overlay-q2bbg
INFO launched nodeclaim nodeclaim=overlay-q2bbg instance-type=m7i.large
INFO registered nodeclaim nodeclaim=overlay-q2bbg node=ip-10-0-35-199.ec2.internal
INFO initialized nodeclaim nodeclaim=overlay-q2bbg node=ip-10-0-35-199.ec2.internal
INFO tainted node nodeclaim=overlay-wz2p8 node=ip-10-0-5-53.ec2.internal
INFO deleted node nodeclaim=overlay-wz2p8 node=ip-10-0-5-53.ec2.internal
INFO deleted nodeclaim nodeclaim=overlay-wz2p8 node=ip-10-0-5-53.ec2.internal
```

## 11 Node repair (alpha)

**Proves:** Karpenter replaces a node whose kubelet stops reporting, once the 30-minute toleration has passed.

**Configuration:** NodePool `repair` using on-demand capacity with consolidation disabled (`consolidateAfter: Never`), `terminationGracePeriod: 15m` and a budget of one node for the `Unhealthy` reason. Three pods with pod anti-affinity create three nodes. One unhealthy node never trips the 20% threshold that pauses repair, because the threshold rounds up to a whole node.

**Steps:**

1. Create the three nodes and pick one.
2. Stop the kubelet on it with `aws ssm send-command` (document `AWS-RunShellScript`).
3. Measure the time until the node reports `NotReady`.
4. Wait until Karpenter deletes the NodeClaim, then until the node is gone and all three pods run.

**Expected result:** the node turns `NotReady` within about a minute. Kubernetes evicts its pod after 5 minutes and Karpenter launches a node for it. Karpenter repairs the unhealthy node about 30 minutes after it turned `NotReady`. The repair policy's drain limit of 10 minutes bounds the drain, because pods on a node without a running kubelet cannot shut down gracefully.

**Measured:** `kubelet_stop_to_not_ready_seconds`, `not_ready_to_repair_seconds`, `repair_to_node_removed_seconds`.

**Result:** all checks passed. SSM ran `systemctl stop kubelet` on one node, and the node reported `NotReady` 48 seconds later. Karpenter recorded `Ready`, `MemoryPressure`, `DiskPressure` and `PIDPressure` changing to `Unknown` with the reason `NodeStatusUnknown` (`Kubelet stopped posting node status`). Five minutes later Kubernetes evicted the pod, and Karpenter launched a fourth node for it, which was initialised 39 seconds after its NodeClaim was created. Karpenter repaired the node 30 minutes and 1 second after the transition, logging `selected repair policy ... reason=NodeStatusUnknown` and `Unhealthy/...: delete`. It launched no replacement, because the evicted pod already ran on the fourth node. The `TerminationGracePeriodExpiring` event set the drain deadline 10 minutes ahead: the repair policy's drain limit, which is shorter than the NodePool's 15-minute `terminationGracePeriod`. The drain finished after 6 seconds, because the only pod on the node had already been evicted, and the node and its NodeClaim were gone 31 seconds after the repair decision. All three pods kept running.

**Output:**

```text
== Create 3 nodes
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-19-139.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b
ip-10-0-21-169.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b
ip-10-0-29-236.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b
RESULT target_node=ip-10-0-19-139.ec2.internal

== Wait for node repair (toleration 1800s for Ready=Unknown)
RESULT not_ready_to_repair_seconds=1801
RESULT repair_to_node_removed_seconds=31

== Result
NAME                          STATUS   INSTANCE-TYPE   CAPACITY-TYPE   ARCH    ZONE
ip-10-0-21-169.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b
ip-10-0-29-236.ec2.internal   Ready    c6g.large       on-demand       arm64   us-east-1b
ip-10-0-47-84.ec2.internal    Ready    c6g.large       on-demand       arm64   us-east-1c
PASS Karpenter waited for the toleration before the repair
PASS the unhealthy node is removed
PASS all 3 pods are running

== Karpenter log
INFO found provisionable pod(s)
INFO created nodeclaim nodepool=repair nodeclaim=repair-txg5n
INFO launched nodeclaim nodeclaim=repair-txg5n instance-type=c6g.large
INFO registered nodeclaim nodeclaim=repair-txg5n node=ip-10-0-47-84.ec2.internal
INFO initialized nodeclaim nodeclaim=repair-txg5n node=ip-10-0-47-84.ec2.internal
INFO disrupting node(s) decision=delete command=Unhealthy/5cd27b81-95a0-4f87-a0e0-66aa9d7d39b2: delete: nodepools=[repair]: [ip-10-0-19-139.ec2.internal] (savings: $0.07)
INFO selected repair policy node=ip-10-0-19-139.ec2.internal reason=NodeStatusUnknown
INFO tainted node nodeclaim=repair-7smcz node=ip-10-0-19-139.ec2.internal
INFO deleted node nodeclaim=repair-7smcz node=ip-10-0-19-139.ec2.internal
INFO deleted nodeclaim nodeclaim=repair-7smcz node=ip-10-0-19-139.ec2.internal

== Karpenter events
Node ip-10-0-19-139.ec2.internal Ready Status condition transitioned, Type: Ready, Status: True -> Unknown, Reason: NodeStatusUnknown, Message: Kubelet stopped posting node status.
NodeClaim repair-7smcz DisruptionTerminating Disrupting NodeClaim: Unhealthy
Node ip-10-0-19-139.ec2.internal DisruptionTerminating Disrupting Node: Unhealthy
```

The EKS console 18 minutes after the kubelet stopped. The Compute tab counts one node health issue: the broken node reports `Unknown`, and the fourth node runs the evicted pod.

![EKS console Compute tab during scenario 11: one repair node reports Unknown, three repair nodes and two system nodes are Ready](images/11-node-repair-nodes.png)

The events of the broken node show the kubelet start, then `NodeNotReady` and the condition transitions that Karpenter recorded when the kubelet stopped. The `InvalidDiskCapacity` warning at kubelet start is a harmless startup message that also appears on healthy nodes.

![Events of the broken node in the EKS console: Ready and the pressure conditions change to Unknown with the reason NodeStatusUnknown](images/11-node-repair-events.png)
