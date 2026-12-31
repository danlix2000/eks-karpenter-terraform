# Operations

This guide covers the recurring work on a deployment: the commands and their safeguards, the Terraform state, changes to a running deployment, monitoring and the local checks. Run all commands from the root of the repository.

## Commands

Every workflow is a Make target. `make help` lists all of them.

| Target | Script | Effect |
|---|---|---|
| `make bootstrap` | [bootstrap-state.sh](../scripts/bootstrap-state.sh) | Creates the state bucket or adds missing settings, and writes `terraform/backend.hcl` |
| `make preflight` | [preflight.sh](../scripts/preflight.sh) | Read-only |
| `make init` | [init.sh](../scripts/init.sh) | Selects the state of the deployment and installs the Terraform providers |
| `make plan` | [plan.sh](../scripts/plan.sh) | Saves a plan and its record. Changes no resources |
| `make apply` | [apply.sh](../scripts/apply.sh) | Creates, changes or deletes AWS resources as planned |
| `make kubeconfig` | [kubeconfig.sh](../scripts/kubeconfig.sh) | Writes `.kube/<cluster>.config` |
| `make karpenter` | [apply-karpenter.sh](../scripts/apply-karpenter.sh) | Applies the EC2NodeClass, the NodePool and the test namespace |
| `make test SCENARIO=<name>` | [run-scenario.sh](../scripts/run-scenario.sh) | Runs one scenario, which launches and deletes nodes |
| `make test-cleanup SCENARIO=<name>` | [run-scenario.sh](../scripts/run-scenario.sh) | Deletes the resources of one scenario |
| `make destroy-preview` | [destroy.sh](../scripts/destroy.sh) | Read-only |
| `make destroy` | [destroy.sh](../scripts/destroy.sh) | Deletes the deployment |
| `make verify-clean` | [verify-clean.sh](../scripts/verify-clean.sh) | Read-only |
| `make delete-state` | [delete-state.sh](../scripts/delete-state.sh) | Saves and then deletes the state of a destroyed deployment |
| `make clean` | None | Deletes local generated files |

`make destroy`, `make delete-state` and an apply that deletes or replaces resources ask for the cluster name. An unattended run passes the deployment ID instead, which must match the ID in the preview:

```bash
make destroy CONFIRM=<account>/<region>/<cluster>
```

## Safeguards

An AWS account can hold unrelated projects and several deployments of this repository. The scripts therefore verify the identity and the ownership of their target before each change. A check that fails or cannot be completed stops the script.

| Area | Rule |
|---|---|
| Configuration | `config.env` is the only source for the account, the profile, the region, the cluster name and the state bucket. It is read as text and never executed. A different value in the environment stops the script |
| Environment | AWS credentials, AWS endpoints, `TF_CLI_ARGS`, `TF_WORKSPACE` and `TF_DATA_DIR` in the environment stop the script. Endpoints from `~/.aws/config` are ignored, and `KUBE_*` and `HELM_*` variables are removed |
| AWS account | AWS STS must report the account in `config.env`. The Terraform AWS provider and the S3 backend repeat this check with `allowed_account_ids` |
| State bucket | The bucket must belong to the account and carry the tags `Project` and `ManagedBy` of this project |
| Terraform state | The backend must use the key of this deployment and the default workspace. The tags and ARNs in the state may name only this deployment |
| Saved plan | `make apply` accepts only the unchanged plan that `make plan` wrote for this deployment |
| EKS cluster | The ARN and the tags `Project`, `Cluster` and `ManagedBy` must name this deployment |
| Kubernetes access | The scripts write a kubeconfig that contains only the verified cluster, compare its endpoint and name the kubeconfig and the context in every `kubectl` call. The default kubeconfig is neither read nor changed |
| AWS errors | Only the not-found error of the service shows that a resource does not exist. Denied access, expired credentials, network faults and unexpected responses stop the script |
| Deletions | `make destroy` and `make delete-state` show what they delete and then ask for a confirmation |
| Fault injection | The FIS experiment selects only Spot instances with the tags of this cluster and of the scenario NodePool. Its role cannot interrupt other instances |

These checks protect against mistakes in the supported workflow. They do not cover commands that you run without the scripts, and they do not replace IAM permissions. Strict isolation from other projects requires a separate AWS account.

## Terraform state

The state is stored under `s3://<state bucket>/eks-karpenter-terraform/<region>/<cluster>/terraform.tfstate`. Terraform locks it with the object `terraform.tfstate.tflock` beside it. The state can contain sensitive values, so give only operators access to the bucket.

### Bucket settings

`make bootstrap` creates the bucket with these settings. In an existing bucket of this project it adds missing settings and never overwrites different ones:

| Setting | Created with | Accepted in an existing bucket |
|---|---|---|
| Versioning | Enabled | Enabled |
| Default encryption | SSE-S3 | SSE-S3 or SSE-KMS |
| Public access block | All four options | All four options |
| Bucket policy | Denies requests without TLS | Any policy that contains this statement |
| Lifecycle | Old versions expire after 90 days | Any rule that expires old versions |

The script lists a setting that does not meet the requirement and stops. Correct this setting in the bucket, or select another bucket with `TF_STATE_BUCKET` in `config.env`. `./scripts/bootstrap-state.sh --check` verifies the bucket without any change.

### Several deployments

Every combination of region and cluster name has its own state key, so several deployments can share one bucket. To switch to another deployment, change `config.env` and run:

```bash
make bootstrap
make init
```

This does not change the state of the previous deployment. The cluster names must differ, even across regions, because the names of the IAM roles contain them. Use a separate clone for each deployment if you work on them in parallel, because `config.env`, the backend configuration and the saved plan describe one deployment at a time.

### Restore an earlier version

S3 versioning keeps the previous versions of the state. List them and download the version that you want to restore:

```bash
export AWS_PROFILE=karpenter
bucket=<state bucket>
key=eks-karpenter-terraform/<region>/<cluster>/terraform.tfstate
aws s3api list-object-versions --bucket "$bucket" --prefix "$key" \
  --query "Versions[?Key=='$key'].[LastModified,VersionId,Size]" --output table
mkdir -p -m 700 .state-backup
aws s3api get-object --bucket "$bucket" --key "$key" --version-id <version ID> .state-backup/candidate.json
jq '{serial, resources: (.resources | length)}' .state-backup/candidate.json
```

Terraform writes several versions during one run, partly within the same second. Compare the serial number and the number of resources, so that you do not restore an incomplete version. Then make the version the current one:

```bash
aws s3api copy-object --bucket "$bucket" --key "$key" --copy-source "$bucket/$key?versionId=<version ID>"
make plan
```

The copy becomes a new version, and the replaced state remains in the history. Review the plan carefully, because it shows every difference between the restored state and the real resources.

### Move a state from the previous key

Earlier versions of this repository stored the state of every deployment under the key `eks-karpenter-terraform/terraform.tfstate`. `make init` refuses to start with an empty state while the previous key still tracks the deployment, because Terraform would then create everything a second time. Move the state first:

1. Set `config.env` to the values of the existing deployment and write the new backend configuration:

   ```bash
   make bootstrap
   ```

2. Select the previous key, save a copy of the state and check that it belongs to your cluster:

   ```bash
   export AWS_PROFILE=karpenter
   terraform -chdir=terraform init -reconfigure -backend-config=backend.hcl \
     -backend-config="key=eks-karpenter-terraform/terraform.tfstate"
   (umask 077 && terraform -chdir=terraform state pull > ~/eks-karpenter-state-backup.json)
   terraform -chdir=terraform output -raw cluster_name
   ```

3. Copy the state to the new key and answer the question of Terraform with `yes`:

   ```bash
   terraform -chdir=terraform init -migrate-state -backend-config=backend.hcl
   ```

4. Compare the state with the real resources:

   ```bash
   make plan
   ```

   The plan must not create or replace the network, the cluster or the IAM roles. It updates the FIS experiment template, which now also selects instances by the tag of the cluster, and it can contain [newer releases](#change-the-deployment) of the add-ons and the system node AMI.

5. Terraform leaves the old copy in place. Delete it, so that no earlier version of the repository can still use it:

   ```bash
   aws s3api delete-object --bucket <state bucket> --expected-bucket-owner <account> \
     --key eks-karpenter-terraform/terraform.tfstate
   make init
   ```

   S3 only adds a delete marker. The old versions remain until the lifecycle rule removes them.

## Change the allowed IP address

The Kubernetes API accepts only the address that the last `make apply` configured. After a change of your public IP address, the scripts stop with a message that names the new address. Update it with a separate plan:

```bash
make plan
make apply
make plan
```

The first plan changes only the allowed address, and Terraform warns that resource targeting is in effect. This limit is intentional. Without access to the Kubernetes API, the Terraform Helm provider reports the Karpenter releases as deleted, and a complete plan would install them a second time. For the same reason, do not run `terraform plan` or `terraform apply` directly. The last command plans the complete deployment again.

## Change the deployment

Edit the configuration, review the result of `make plan` and run `make apply`. Changes to the EC2NodeClass and the NodePool need `make karpenter` instead, because Terraform does not manage them.

| Setting | Defined in |
|---|---|
| Kubernetes version | [terraform/variables.tf](../terraform/variables.tf) and [scripts/lib.sh](../scripts/lib.sh) |
| Karpenter version | [terraform/variables.tf](../terraform/variables.tf) and [scripts/lib.sh](../scripts/lib.sh) |
| AMI of the Karpenter nodes | `AMI_ALIAS` in [scripts/lib.sh](../scripts/lib.sh) |
| Terraform modules | Exact versions in [vpc.tf](../terraform/vpc.tf), [eks.tf](../terraform/eks.tf) and [karpenter.tf](../terraform/karpenter.tf) |
| Terraform providers | Ranges in [versions.tf](../terraform/versions.tf), exact versions and checksums in [.terraform.lock.hcl](../terraform/.terraform.lock.hcl) |

The EKS module selects the latest AMI release of the system node group and the latest version of each EKS add-on at every plan. A plan can therefore contain updates that you did not request. An AMI update replaces the system nodes one after the other.

### Update the node AMI

1. Select a release from the [Amazon EKS AMI changelog](https://github.com/awslabs/amazon-eks-ami/releases) and test it in a separate cluster.
2. Set `AMI_ALIAS` in [scripts/lib.sh](../scripts/lib.sh), for example to `al2023@v20261216`. Scenario 05 needs a different release in `AMI_ALIAS_DRIFT_TARGET`.
3. Run `make karpenter`. Karpenter marks the existing nodes as drifted and replaces them within the disruption budget of the NodePool, which is 20% of the nodes at a time.
4. Watch the replacement with `kubectl get nodeclaims --watch`.

[Scenario 05](testing.md#05-drift) recorded such a rollout.

### Upgrade Kubernetes

1. Check that the installed Karpenter version supports the new Kubernetes version in the [compatibility matrix](https://karpenter.sh/docs/upgrading/compatibility/). Upgrade Karpenter first if it does not.
2. Set the new version in both files of the table above. EKS upgrades the control plane by one minor version at a time.
3. Run `make plan` and `make apply`.
4. Expect a replacement of all Karpenter nodes. The AMI alias selects the image for the version of the control plane, so the nodes drift even though the alias does not change.

### Upgrade Karpenter

1. Read the [upgrade guide](https://karpenter.sh/docs/upgrading/upgrade-guide/) for every minor release between both versions.
2. Set the new version in both files of the table above.
3. Run `make clean lint-manifests` to validate the manifests against the new CRDs.
4. Check whether the new release needs other controller permissions. They come from the EKS module and change only with its version.
5. Run `make plan` and `make apply`. Terraform upgrades the CRD chart before the controller chart.

Regular Karpenter releases are supported only until the next minor release. Releases with long-term support are supported for 12 months.

These upgrades have not been tested as part of this project. Test each one in a separate cluster first.

## Monitoring

The deployment does not install a monitoring stack. These sources are available:

| Source | Content | Access |
|---|---|---|
| Controller log | Launches, disruption decisions with their reason, interruption messages and errors, one JSON object per line | `kubectl -n kube-system logs -l app.kubernetes.io/name=karpenter --tail=200` |
| Kubernetes events | Reasons why a pod, node or NodeClaim is waiting or blocked | `kubectl get events -A --field-selector source=karpenter` |
| Status conditions | Readiness of the NodePool and the EC2NodeClass, progress of each NodeClaim | `kubectl get nodepools,ec2nodeclasses,nodeclaims` |
| Metrics | Prometheus metrics on port 8080 of the Service `karpenter` | `kubectl -n kube-system port-forward <pod> 8080` |
| Control plane log | API server, audit and scheduler logs | CloudWatch log group `/aws/eks/<cluster>/cluster` |
| VPC flow log | Accepted and rejected connections | CloudWatch log group `/aws/vpc-flow-log/<cluster>` |

Only the elected leader of the two controller replicas makes decisions and reports the related metrics. The lease names this pod:

```bash
kubectl -n kube-system get lease karpenter-leader-election -o jsonpath='{.spec.holderIdentity}'
```

These metrics are a useful basis for dashboards and alerts:

| Metric | Shows |
|---|---|
| `karpenter_scheduler_unschedulable_pods_count` | Pods for which Karpenter finds no possible node |
| `karpenter_nodepools_usage` and `karpenter_nodepools_limit` | Provisioned capacity and limits of each NodePool |
| `karpenter_nodeclaims_created_total` and `karpenter_nodeclaims_terminated_total` | Turnover of nodes |
| `karpenter_nodeclaims_disrupted_total` | Disrupted nodes with the reason |
| `karpenter_interruption_received_messages_total` | Messages from the interruption queue by type |
| `karpenter_interruption_message_queue_duration_seconds` | Time that a message waits in the queue |
| `karpenter_cloudprovider_errors_total` | Failed calls to the AWS APIs |

The [metrics reference](https://karpenter.sh/docs/reference/metrics/) lists all metrics with their stability level. Metrics with the level alpha can change in a minor release.

## Local checks and CI

These targets need neither AWS access nor a cluster:

| Target | Checks |
|---|---|
| `make lint` | All `lint-` targets of this table, in parallel with `make -j lint` |
| `make lint-terraform` | Formatting, `terraform validate` and tflint |
| `make lint-security` | Trivy and Checkov on the Terraform code, Gitleaks on the Git history |
| `make lint-manifests` | Manifests and the rendered Karpenter chart against the Kubernetes and Karpenter schemas |
| `make lint-scripts` | ShellCheck on all shell scripts |
| `make lint-docs` | Links and anchors in the documentation |
| `make test-guards` | The [safeguards](#safeguards), with stubs for the AWS CLI, `kubectl` and Terraform |
| `make test-terraform` | Validation rules, tags and trust settings of the Terraform module, with mocked providers |

[install-tools.sh](../scripts/install-tools.sh) installs the pinned versions of the tools on Linux x86-64 after it has verified their checksums. The target directory must be on the `PATH`:

```bash
./scripts/install-tools.sh ~/.local/bin gitleaks helm kubeconform shellcheck tflint trivy yq
```

Checkov is a Python package and is installed separately, for example with `pipx install checkov==3.4.15`.

The [CI workflow](../.github/workflows/ci.yaml) runs the same targets for every pull request and every push to `main`. Its jobs have read access to the repository and no cloud credentials. The actions are pinned to commits, the tools to checksums and the Checkov image to a digest. `terraform init` fails when the provider lock file does not match the configuration.

[.pre-commit-config.yaml](../.pre-commit-config.yaml) provides hooks for formatting, ShellCheck and the detection of secrets. `pre-commit install` enables them.
