# Scripts

Every workflow runs through the [Makefile](../Makefile), which calls the scripts below. This page explains what each script does, which Make target runs it and whether it changes anything in AWS.

All scripts read `AWS_PROFILE`, `AWS_REGION` and `CLUSTER_NAME` from the environment. The Makefile exports them with the defaults `karpenter`, `us-east-1` and `eks-karpenter-demo`.

## Overview

| Script | Make target | Changes AWS resources | Purpose |
|---|---|---|---|
| [scripts/bootstrap-state.sh](../scripts/bootstrap-state.sh) | `make bootstrap` | Yes, the state bucket only | Create or verify the S3 state bucket and write `terraform/backend.hcl` |
| [scripts/preflight.sh](../scripts/preflight.sh) | `make preflight` | No | Check tools, credentials, the state backend, quotas and the operator IP |
| [scripts/render-manifests.sh](../scripts/render-manifests.sh) | Called by other scripts | No | Fill the manifest templates with real values |
| [scripts/apply-karpenter.sh](../scripts/apply-karpenter.sh) | `make karpenter` | Kubernetes objects only | Apply the default EC2NodeClass and NodePool, dry-run the test manifests |
| [scripts/run-scenario.sh](../scripts/run-scenario.sh) | `make test`, `make test-cleanup`, `make test-list` | Kubernetes objects, Karpenter nodes and the FIS experiment | Run or clean up one test scenario and save its log |
| [scripts/destroy.sh](../scripts/destroy.sh) | `make destroy` | Yes, deletes everything except the state bucket | Ordered teardown of the environment |
| [scripts/verify-clean.sh](../scripts/verify-clean.sh) | `make verify-clean` | No | Confirm that no resources of the cluster remain |
| [scripts/generate-schemas.sh](../scripts/generate-schemas.sh) | Called by `validate-manifests.sh` | No | Build kubeconform schemas from the Karpenter CRD chart |
| [scripts/validate-manifests.sh](../scripts/validate-manifests.sh) | `make lint` | No | Validate every manifest with kubeconform |
| [scripts/lib.sh](../scripts/lib.sh) | Sourced by the scripts | No | Shared settings and helpers |
| [tests/lib.sh](../tests/lib.sh) | Sourced by the scenarios | No | Waits, measurements, checks and clean-up for the scenarios |
| `tests/scenarios/<name>/run.sh` | `make test SCENARIO=<name>` | Through `run-scenario.sh` | The steps of one scenario |

## Deployment

### bootstrap-state.sh

Creates the S3 bucket that holds the Terraform state. The bucket stays outside Terraform, so `terraform destroy` can never delete its own state.

1. Stops if AWS credential environment variables would override the profile, then reads the account ID.
2. Creates the bucket `eks-karpenter-tfstate-<account-id>` unless it already exists in the account.
3. Enables versioning and default encryption, blocks public access, adds a bucket policy that denies requests without TLS and a lifecycle rule that expires old state versions after 90 days.
4. Writes `terraform/backend.hcl` with the bucket name and region. The file is git-ignored because the name contains the account ID.
5. Verifies every setting.

The script is idempotent. `--check` verifies the bucket and `terraform/backend.hcl` without changing anything. `TF_STATE_BUCKET` sets another bucket name and `NONCURRENT_VERSION_DAYS` another retention.

### preflight.sh

Read-only checks before a deployment. Each check prints `ok`, `WARN` or `FAIL`, and the script exits with an error if any check fails.

- Required tools: Terraform, AWS CLI 2, kubectl, jq, envsubst, curl and make, with minimum versions for Terraform and kubectl. Optional tools only produce a warning.
- No credential environment variables override the profile, and the profile has a valid session.
- The state backend passes `bootstrap-state.sh --check`.
- The EC2 Spot service-linked role exists.
- The Kubernetes version is in EKS standard support, and no cluster with the same name exists.
- The Spot and on-demand vCPU quotas, and the VPC and Elastic IP quotas against current usage.
- The public IP address of the workstation, which becomes the only CIDR allowed to reach the EKS API.

### render-manifests.sh

Renders every YAML file in `kubernetes/` and `tests/scenarios/` into `.rendered/` with `envsubst`. It replaces only `${CLUSTER_NAME}`, `${KARPENTER_NODE_ROLE}`, `${AMI_ALIAS}` and `${AMI_ALIAS_DRIFT_TARGET}`, and fails if any other variable remains. By default the node role comes from the Terraform outputs. `--offline` uses naming conventions instead, so CI can render the manifests without AWS access.

### apply-karpenter.sh

1. Checks the credentials, that the cluster exists and that the API endpoint accepts the current IP address.
2. Writes the per-cluster kubeconfig `.kube/<cluster>.config` and renders the manifests.
3. Applies the `default` EC2NodeClass and the `general` NodePool and waits until both report `Ready`.
4. Creates the `karpenter-tests` namespace.
5. Runs every workload and scenario manifest through a server-side dry run with `--warnings-as-errors`. The API server then evaluates the CRD validation rules and the `restricted` Pod Security Standards profile before any scenario starts.

## Tests

### run-scenario.sh

Runs one scenario: `run-scenario.sh <scenario> [run|cleanup]` or `run-scenario.sh --list`.

1. Checks the credentials, the cluster, API access and the Terraform outputs.
2. Writes the per-cluster kubeconfig and renders the manifests.
3. For `run`, checks that the `default` EC2NodeClass is `Ready`.
4. Starts `tests/scenarios/<scenario>/run.sh` and saves its output in `tests/results/<scenario>-<action>-<timestamp>.log`.

`KEEP_RESOURCES=true` keeps the scenario resources after the run. `make test-cleanup` removes them later.

### tests/lib.sh

Every scenario script sources this file, defines `run_scenario` and `cleanup_scenario`, and calls `scenario_main`. The helpers give all scenarios the same behaviour and output format:

| Helper | Purpose |
|---|---|
| `wait_until` | Polls a condition until it is true or a timeout passes, and stores the elapsed time |
| `wait_for_stable_nodepool` | Waits until the NodeClaims of a NodePool stay ready and unchanged for a set time |
| `watch_disruption`, `observe_disruption` | Track the highest number of nodes disrupted at the same time, counted as Karpenter counts them against a budget |
| `record` | Prints a measured value as a `RESULT` line and keeps it for the summary |
| `check` | Prints a `PASS` or `FAIL` line without stopping the scenario |
| `karpenter_logs_since`, `karpenter_events_since` | Print the controller log entries and the Kubernetes events that Karpenter emitted during the scenario |
| `print_summary` | Prints all `RESULT` values and whether every check passed |
| `on_exit` | Runs the scenario clean-up on exit, also after a failure or Ctrl+C, unless `KEEP_RESOURCES=true` |

When a kubectl call fails, the predicates return a separate API error status. A wait stops after three API errors in a row and the run fails, so an expired session can never produce a false result.

### Scenario scripts

Each directory in [tests/scenarios/](../tests/scenarios/) holds the manifests of one scenario and a `run.sh` with its steps. A run follows the same pattern:

1. Apply the scenario NodePool and workloads.
2. Wait for the expected Karpenter behaviour and measure how long it takes.
3. Print the nodes, the `RESULT` lines and the `PASS` or `FAIL` checks.
4. Print the Karpenter log entries and events of the scenario.
5. Delete the resources and wait until the scenario NodePool has no NodeClaims left.

The steps of each scenario and the output recorded on AWS are in [testing.md](testing.md).

## Teardown

### destroy.sh

Removes the environment in an order that leaves no Karpenter capacity behind. Karpenter instances are not in the Terraform state and would block the deletion of the VPC.

1. Asks for the cluster name as confirmation. `--yes` skips the question.
2. Deletes the `karpenter-tests` namespace and all NodeOverlays.
3. Deletes all NodePools and waits until no NodeClaims remain, for up to 15 minutes.
4. Deletes the EC2NodeClasses while the controller still runs, so that Karpenter removes its instance profiles and launch templates.
5. Runs `terraform destroy`.
6. Deletes `.kube/<cluster>.config` and removes the cluster from `~/.kube/config`, but only when the context points at this EKS cluster.
7. Runs `verify-clean.sh`.

The script stops before `terraform destroy` if it cannot read the Kubernetes API, so a failed call is never taken for a cluster without Karpenter nodes.

### verify-clean.sh

Read-only check that nothing of the environment remains. It searches by name and by the `kubernetes.io/cluster/<cluster>`, `Cluster` and `eks:cluster-name` tags for the EKS cluster, EC2 instances, launch templates, EBS volumes, network interfaces, security groups, the VPC, NAT gateways, Elastic IPs, load balancers, the SQS queue, EventBridge rules, CloudWatch log groups, IAM roles, policies and instance profiles, FIS templates and KMS keys. Any finding, and any AWS CLI error, fails the check. Resources that only the Resource Groups Tagging API still lists produce a warning. The state bucket is kept on purpose and is not checked. [cleanup.md](cleanup.md) lists how each resource is found.

## Local checks

These scripts need no AWS access and also run in CI.

### generate-schemas.sh

Downloads the `karpenter-crd` chart of the pinned Karpenter version anonymously from ECR Public and turns each CRD version into a strict JSON schema in `.schemas/`. The schemas reject unknown fields, so a misspelt field in a NodePool or EC2NodeClass fails validation.

### validate-manifests.sh

Renders the manifests with `--offline` values and validates them with `kubeconform -strict` against the Kubernetes schemas and the generated Karpenter schemas. It generates the schemas first if they are missing.

## Shared settings

### scripts/lib.sh

Sourced by the other scripts. It holds:

- the defaults for the profile, region, cluster name, Kubernetes and Karpenter versions
- the pinned AMI aliases `AMI_ALIAS` and `AMI_ALIAS_DRIFT_TARGET`
- the credential and identity checks, the operator IP lookup and the API access check
- `use_cluster_kubeconfig`, which writes `.kube/<cluster>.config` so the scripts never depend on the current context in `~/.kube/config`
- `load_terraform_outputs`, which reads the node role and the FIS template ID and stops if the state belongs to another cluster
