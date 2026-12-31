# Troubleshooting

This guide lists the messages of the scripts and common faults with their causes and solutions. Run the commands from the root of the repository. Direct AWS CLI, Terraform and `kubectl` commands need these variables, with the values from your `config.env`:

```bash
export AWS_PROFILE=karpenter AWS_REGION=us-east-1
export KUBECONFIG="$PWD/.kube/eks-karpenter-demo.config"
```

## Configuration and credentials

| Message | Cause | Solution |
|---|---|---|
| `config.env not found` | The configuration does not exist yet | `cp config.env.example config.env`, then set `AWS_ACCOUNT_ID` |
| `AWS_REGION is ... in the environment, but config.env gives ...` | A variable from another project or a value on the `make` command line contradicts the configuration | Unset the variable, or correct `config.env` if the value in the file is wrong |
| `AWS_ACCESS_KEY_ID is set and would override the deployment in config.env` | Environment variables take precedence over the profile | `unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN` |
| `Profile ... signs in to account ..., but config.env expects ...` | The profile belongs to another account | Correct the profile or the account ID. Do not continue before you know which one is right |
| `Missing or expired credentials for 'aws ...'` | The session has expired or the profile does not exist | `aws login --profile karpenter` |
| `Access denied for 'aws ...'` | The identity lacks the permission for the call in the message | Add the permission. The script cannot tell whether the resource exists, so it stops |
| `Network or AWS API failure for 'aws ...'` | Connection problem, throttling or a fault of the service | Run the command again |

### The session expires during a run

Scenarios stop after three failed calls to the Kubernetes API in a row. `make destroy` stops before the next step, and `make verify-clean` reports `ERR`. Sign in again and repeat the command. After a scenario, remove its resources first:

```bash
aws login --profile karpenter
make test-cleanup SCENARIO=11-node-repair
```

Sign in again before scenario 11 or a cleanup if your session ends soon.

## Terraform state

| Message | Cause | Solution |
|---|---|---|
| `terraform/backend.hcl is missing or was written for another deployment` | `config.env` has changed, or the bucket has not been prepared | `make bootstrap` |
| `Terraform is not initialised for ...` | Terraform still uses the state of another deployment | `make init` |
| `Bucket ... is tagged for another project` | Another project uses the bucket name | Set `TF_STATE_BUCKET` in `config.env` to another name |
| `Access denied for 'aws s3api head-bucket ...'` | Bucket names are unique across all AWS accounts, and another account may own this name | Set `TF_STATE_BUCKET` in `config.env` to another name |
| `... bucket setting(s) do not meet the requirements` | The bucket has a different setting, which the script does not overwrite | Compare it with the [required settings](operations.md#bucket-settings) |
| `The previous state key ... still tracks resources of ...` | An earlier version of this repository created the deployment | [Move the state](operations.md#move-a-state-from-the-previous-key) |
| `The saved plan was not made for ...` | `config.env` or the plan has changed since `make plan` | `make plan` |
| `The Terraform state tracks resources that are not verified as part of ...` | The state belongs to another cluster, account or region, or its resources lack the ownership tags | Compare the values in the message with `config.env`. Do not continue until the difference is explained |
| `Cluster ... exists, but the state at ... does not track it` | The state is stored in another bucket, or the cluster was not created with this repository | Check `TF_STATE_BUCKET` |

### The state bucket has no ownership tags

The message `Bucket ... exists without the ownership tags` usually means that the bucket belongs to another project. It also appears when `make bootstrap` was interrupted directly after it had created the bucket. In this case the bucket is empty and has no tags. Check this first:

```bash
aws s3api list-object-versions --bucket <state bucket> --max-items 1
aws s3api get-bucket-tagging --bucket <state bucket>
```

Continue only if the first command returns no object and the second one reports `NoSuchTagSet`:

```bash
aws s3api put-bucket-tagging --bucket <state bucket> \
  --tagging 'TagSet=[{Key=Project,Value=eks-karpenter-terraform},{Key=ManagedBy,Value=scripts/bootstrap-state.sh}]'
make bootstrap
```

### The state is locked

`Error acquiring the state lock` and `The state is locked by a running Terraform command` mean that another Terraform process is running or that an earlier one was interrupted. Make sure that no other run is active. Then remove the lock with the ID from the error message of Terraform:

```bash
terraform -chdir=terraform force-unlock <lock ID>
```

If you do not have the ID, read it from the lock file:

```bash
aws s3 cp s3://<state bucket>/eks-karpenter-terraform/<region>/<cluster>/terraform.tfstate.tflock - | jq -r '.ID'
```

## Deployment

### The cluster creation fails with UnsupportedAvailabilityZoneException

Amazon EKS does not support every Availability Zone in every account. The VPC uses the first three zones that need no opt-in. Exclude the zone from the error message with the argument `exclude_names` of the data source in [terraform/locals.tf](../terraform/locals.tf).

### A CloudWatch log group already exists

EKS can create the log group again when it writes the last log entries after Terraform has deleted the group. A later deployment then fails with `ResourceAlreadyExistsException`. `make verify-clean` finds this group. Delete it and apply again:

```bash
aws logs delete-log-group --log-group-name /aws/eks/eks-karpenter-demo/cluster
```

### The Helm release times out

The Karpenter pods do not become ready. Check their events and their log:

```bash
make kubeconfig
kubectl -n kube-system describe pods -l app.kubernetes.io/name=karpenter
kubectl -n kube-system logs -l app.kubernetes.io/name=karpenter --tail=50
```

Common causes are system nodes that are not ready and a missing Pod Identity association or permission, which the controller reports as an `AccessDenied` or credentials error. Correct the cause, then run `make plan` and `make apply` again.

### Terraform would install Karpenter again

`Cannot read the Helm releases of ...` means that `make plan` can reach the cluster but not the Helm releases, for example after the session has expired. The script stops, because the Terraform Helm provider would report the releases as deleted. Sign in again and repeat `make plan`.

### Other errors

| Error | Cause | Solution |
|---|---|---|
| `Cannot exceed quota for PolicySize: 6144` | The policy of the Karpenter controller is longer than a managed policy allows | Keep `enable_inline_policy = true` in [terraform/karpenter.tf](../terraform/karpenter.tf) |
| `403 Forbidden` when Helm pulls a Karpenter chart | An expired login for `public.ecr.aws` in the Helm configuration. Terraform and the scripts use a separate registry configuration and are not affected | `helm registry logout public.ecr.aws` |

## Cluster access

| Message or symptom | Cause | Solution |
|---|---|---|
| `This workstation (...) is not allowed to reach the EKS API` | Your public IP address has changed since the last `make apply` | [Update the allowed address](operations.md#change-the-allowed-ip-address). The same steps apply during an interrupted cleanup |
| `kubectl` times out or shows another cluster | The terminal does not use the kubeconfig of the project | `make kubeconfig`, then the `export` command that it prints |
| `Cluster ... exists but lacks the ownership tags` | Another project uses the same cluster name | Set a different `CLUSTER_NAME` in `config.env` |

## Karpenter

### Pods stay pending and no NodeClaim appears

The controller log and the events of the pod contain the reason:

```bash
kubectl -n karpenter-tests describe pod <pod>
kubectl -n kube-system logs -l app.kubernetes.io/name=karpenter --tail=200 \
  | jq -r 'select(.level != "DEBUG") | "\(.time) \(.message) \(.error // "")"'
```

- No NodePool matches the node selector, the affinity or the size of the pod.
- The pod does not tolerate the taint of the NodePool. Scenarios 04 to 11 use a taint of their own.
- The NodePool has reached its limits. Compare `kubectl get nodepools -o wide` with the manifest.
- Fewer instance families than `minValues` remain after all other requirements.

### A NodeClaim does not become ready

```bash
kubectl describe nodeclaim <name>
```

| Observation | Cause | Solution |
|---|---|---|
| `InsufficientInstanceCapacity` or `UnfulfillableCapacity` | EC2 has no capacity for the allowed types | Allow more instance types, zones or On-Demand capacity |
| `AuthFailure.ServiceLinkedRoleCreationNotPermitted` | The Spot service-linked role is missing | [Create the role](implementation-guide.md#account-settings) |
| `VcpuLimitExceeded` or `MaxSpotInstanceCountExceeded` | An EC2 quota of the account is exhausted | Request a higher quota |
| Launched, but not registered | The node cannot join the cluster | Check the access entry of the node role with `aws eks list-access-entries`, and the tag `karpenter.sh/discovery` on the subnets and the security group |

### The EC2NodeClass is not ready

```bash
kubectl get ec2nodeclass default -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}'
```

Common causes are an AMI alias that does not exist, a wrong role name, and subnets or security groups without the discovery tag.

### A node is not consolidated or replaced

The events of the node, the NodeClaim and the NodePool name the reason:

```bash
kubectl get events -A --field-selector source=karpenter
```

| Event | Meaning |
|---|---|
| `Unconsolidatable` | Karpenter found no better option for this node, or a pod prevents the eviction |
| `DisruptionBlocked` with `No allowed disruptions` | The disruption budget of the NodePool allows no further node |
| `DisruptionBlocked` with `Pdb prevents pod evictions` | A PodDisruptionBudget allows no eviction |
| `DisruptionBlocked` with `Pod has "karpenter.sh/do-not-disrupt" annotation` | An annotated pod runs on the node |

## Scenarios

| Symptom | Cause and solution |
|---|---|
| A scenario times out | It removes its resources at the end. Read the log in `tests/results/`, repeat it with `KEEP_RESOURCES=true` and inspect the cluster. Then run `make test-cleanup SCENARIO=<name>` |
| `The default EC2NodeClass is not ready` | Run `make karpenter` |
| 07: `No FIS experiment template in the Terraform outputs` | The Terraform variable `enable_fis_experiment` is `false`. Set it to `true` and apply again |
| 07: the experiment finds no target | It selects only running Spot instances with the tags of this cluster and of the NodePool `spot-interruption`. Check the node and `aws fis get-experiment --id <experiment ID>` |
| 08: the CapacityBuffer API is not found | Karpenter v1.16.0 serves only `autoscaling.x-k8s.io/v1beta1`, although its documentation shows `v1alpha1` |
| 11: the SSM Agent does not come online | The node role needs `AmazonSSMManagedInstanceCore`, and the node needs outbound HTTPS. Check `aws ssm describe-instance-information` |

## Local checks

**kubeconform finds no schema.** The Karpenter schemas in `.schemas/` come from the CRD chart and need network access once. Generate them again after a version change with `make clean lint-manifests`. kubeconform does not evaluate the CEL validation rules of the CRDs. `make karpenter` checks these with a dry run on the API server.

**A guard test fails.** `./tests/guards/run.sh <prefix>` runs only the tests whose names start with the prefix, for example `./tests/guards/run.sh destroy`.

## Cleanup

| Message | Solution |
|---|---|
| `Delete these Services of type LoadBalancer first` | Delete the Services with `kubectl delete service` and run `make destroy` again |
| `Cluster ... is UPDATING. Run make destroy again when it is ACTIVE or gone` | Wait until EKS has finished the running operation |
| `Cluster ... is FAILED. Run make destroy again when it is ACTIVE or gone` | The creation of the cluster has failed. Delete it with `aws eks delete-cluster --name <cluster>`, wait until it is gone and run `make destroy` again |
| `NodeClaims still exist after 900s` | [Find the pod that blocks the drain](cleanup.md#nodeclaims-are-not-deleted) |
| `The EC2NodeClasses were not deleted` | [Read the status of the EC2NodeClass](cleanup.md#an-ec2nodeclass-is-not-deleted) |
| `... no longer exists, but the Karpenter instances above still run` | [Terminate these instances](cleanup.md#the-cluster-no-longer-exists-but-karpenter-instances-still-run) |
| `... no longer exists, but the state still lists its Helm releases` | [Remove the releases from the state](cleanup.md#the-cluster-no-longer-exists-but-the-state-contains-the-helm-releases) |
| `DeleteConflict` for the node role | [Delete the remaining instance profile](cleanup.md#the-cluster-no-longer-exists-but-karpenter-instances-still-run) |
| `LEFT` or `WARN` in `make verify-clean` | [Interpret the result](cleanup.md#verify-the-result) |
