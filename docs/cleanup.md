# Cleanup

This guide explains how `make destroy` removes a deployment, how `make verify-clean` checks the result, what remains on purpose and how to continue after an interruption.

> [!WARNING]
> `make destroy` deletes the cluster with all workloads in it, including your own. Save everything that you want to keep.

## Remove a deployment

```bash
make destroy-preview
make destroy
```

The preview is read-only. It shows the deployment ID, the AWS identity, the location of the state, the Karpenter resources and instances, and the number of Terraform resources of each type. `make destroy` shows the same list and asks for the cluster name. An unattended run passes the deployment ID from the preview instead: `make destroy CONFIRM=<account>/<region>/<cluster>`.

After the confirmation, the script works in this order:

| Step | Action | Reason |
|---|---|---|
| 1 | Delete the namespace `karpenter-tests` and all NodeOverlays | No test pod requests capacity any more |
| 2 | Delete all NodePools and wait until no NodeClaim remains | Karpenter drains and terminates its instances. Terraform does not know them, and their network interfaces would block the deletion of the VPC |
| 3 | Delete the EC2NodeClasses while the controller still runs | Karpenter deletes the instance profiles and launch templates that it created. A remaining instance profile would block the deletion of the node role |
| 4 | Confirm with the EC2 API that no Karpenter instance runs | Terraform starts only after this confirmation |
| 5 | Apply the destroy plan from the preview | Terraform uninstalls Karpenter and deletes the node group, the cluster, the network, the IAM roles, the queue, the event rules, the FIS template and the log groups |
| 6 | Delete the kubeconfig in `.kube/` | It contains only this cluster |
| 7 | Run `make verify-clean` | Independent confirmation of the result |

## Conditions that stop the cleanup

In addition to the general [safeguards](operations.md#safeguards), the script stops before the first deletion when:

- the state tracks resources that do not belong to the deployment, or the cluster exists but the state does not track it
- the cluster is not `ACTIVE`, for example during an update or a deletion
- the Kubernetes API cannot be read, so that a failed call is never taken for a cluster without Karpenter nodes
- a Service of type `LoadBalancer` exists, because its load balancer would remain and block the deletion of the VPC
- the cluster no longer exists, but Karpenter instances still run or the state still contains the Helm releases
- the destroy plan contains any change other than a deletion

It stops before the Terraform deletion when a NodeClaim still exists after 15 minutes, when an EC2NodeClass cannot be deleted or when Karpenter instances still run.

> [!NOTE]
> The script finds load balancers only through Services. If you installed controllers that create other AWS resources, for example load balancers for an Ingress or volumes for a CSI driver, delete these resources before the cluster.

## Verify the result

```bash
make verify-clean
```

This read-only check runs at the end of `make destroy` and can be repeated at any time. It uses only `config.env` and the AWS APIs, so it also works after the state has been deleted.

| Resource | Search criterion |
|---|---|
| EKS cluster | Name |
| EC2 instances, launch templates, EBS volumes, network interfaces, security groups | Tags `kubernetes.io/cluster/<cluster>`, `Cluster` or `eks:cluster-name`. For network interfaces also the tag of the VPC CNI plugin |
| VPC, NAT gateways, Elastic IP addresses | Tag `Cluster` |
| Load balancers | Tags `kubernetes.io/cluster/<cluster>` or `elbv2.k8s.aws/cluster` |
| SQS queue | Name `<cluster>-karpenter` |
| EventBridge rules | Rules with this queue as their target |
| CloudWatch log groups | Prefix `/aws/eks/<cluster>/` and name `/aws/vpc-flow-log/<cluster>` |
| IAM roles and customer managed policies | Name prefix `<cluster>-` together with the tags `Cluster` and `Project` |
| IAM instance profiles | Path `/karpenter/<region>/<cluster>/` |
| FIS experiment templates | Tags `Cluster` and `Project` |
| KMS keys | Tag `Cluster` or alias `eks/<cluster>`, unless the deletion is scheduled |
| All other types | Tags `Cluster` and `Project` in the Resource Groups Tagging API |

Each line of the output starts with a result:

| Result | Meaning | Exit status |
|---|---|---|
| `ok` | No resource of this type remains | 0 |
| `LEFT` | The listed resources remain | 1 |
| `ERR` | The check could not be completed, for example because of denied access or an expired session | 2 |
| `WARN` | Only the tagging API still lists resources | 0 |

The warning usually concerns resources that are already deleted, because the tagging API can list them for hours. After the recorded teardown, it still listed these types:

| Type | Actual state |
|---|---|
| Instances, network interfaces, volumes, security group and flow log | Terminated or no longer found |
| NAT gateway | Deleted |
| Spot requests | Closed |
| EC2 Fleets of type `instant` | Records of earlier launch requests without any capacity |

## Retained resources

| Resource | Why it remains | Removal |
|---|---|---|
| S3 state bucket and the state | Terraform does not manage the bucket, and other deployments can share it | [Delete the Terraform state](#delete-the-terraform-state) |
| KMS key for Kubernetes secrets | AWS KMS requires a waiting period, which is set to seven days | AWS deletes the key automatically |
| Service-linked roles, for example for EC2 Spot and Amazon EKS | They belong to the account, and other workloads can depend on them | Keep them in a shared account |
| AWS identity and profile | They are a prerequisite and not part of the deployment | None |
| Local files | `config.env`, the backend configuration, the Terraform providers, scenario logs and state backups can still be useful | `make clean` deletes rendered manifests, schemas and saved plans. Delete the other files manually |

### Delete the Terraform state

This step is optional. Run it only after `make verify-clean` has reported no remaining resources:

```bash
make delete-state
```

The script refuses to continue while the cluster exists, while the state tracks resources or while the state is locked. It shows the state objects with their number of versions and asks for the cluster name. It then saves every version in `.state-backup/`, which Git ignores, and deletes only the two objects of this deployment: the state and its lock file.

To delete the bucket as well:

```bash
./scripts/delete-state.sh --delete-bucket
```

The bucket is deleted only when it contains no other object and no old version. Otherwise the script keeps it and lists examples of the remaining keys.

> [!CAUTION]
> Do not empty the bucket manually. It can contain the states of other deployments, and versioning cannot protect a state whose versions have been deleted.

The saved versions can contain sensitive values. Delete `.state-backup/` when you no longer need them.

## Recover from an interruption

`make destroy` can be repeated after every interruption. Each run inspects the deployment again and continues with the resources that still exist. This also applies to a deployment that `make apply` created only partly.

The following situations need a manual step. The commands use these variables:

```bash
export AWS_PROFILE=karpenter AWS_REGION=us-east-1
cluster=eks-karpenter-demo
export KUBECONFIG="$PWD/.kube/$cluster.config"
```

### NodeClaims are not deleted

A pod usually blocks the drain, for example because of a PodDisruptionBudget. The events name the pod:

```bash
kubectl get nodeclaims
kubectl describe nodeclaim <name>
kubectl get pods -A --field-selector spec.nodeName=<node>
```

Delete the pod or its workload and run `make destroy` again. Do not remove the finalizer of the NodeClaim manually. It ensures that the instance is terminated before its record disappears.

### An EC2NodeClass is not deleted

Its status and the controller log show the reason, for example a missing IAM permission or a NodeClaim that still uses it:

```bash
kubectl describe ec2nodeclass default
kubectl -n kube-system logs -l app.kubernetes.io/name=karpenter --tail=100
```

### The cluster no longer exists, but Karpenter instances still run

This happens when the cluster was deleted without `make destroy`. List the instances of this cluster, compare them with the message of the script and terminate only these:

```bash
aws ec2 describe-instances \
  --filters "Name=tag:kubernetes.io/cluster/$cluster,Values=owned" "Name=tag-key,Values=karpenter.sh/nodepool" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].[InstanceId,InstanceType,LaunchTime]' --output table
aws ec2 terminate-instances --instance-ids <instance IDs>
aws ec2 wait instance-terminated --instance-ids <instance IDs>
```

Without the controller, the instance profiles and launch templates of Karpenter also remain. An instance profile blocks the deletion of the node role with the error `DeleteConflict`:

```bash
aws iam list-instance-profiles --path-prefix "/karpenter/$AWS_REGION/$cluster/" \
  --query 'InstanceProfiles[].InstanceProfileName' --output text
aws iam remove-role-from-instance-profile --instance-profile-name <name> --role-name "$cluster-karpenter-node"
aws iam delete-instance-profile --instance-profile-name <name>

aws ec2 describe-launch-templates --filters "Name=tag:Cluster,Values=$cluster" \
  --query 'LaunchTemplates[].LaunchTemplateName' --output text
aws ec2 delete-launch-template --launch-template-name <name>
```

Then run `make destroy` again for the remaining Terraform resources.

### The cluster no longer exists, but the state contains the Helm releases

The releases disappeared together with the cluster. Remove them from the state and run `make destroy` again:

```bash
terraform -chdir=terraform state rm helm_release.karpenter helm_release.karpenter_crd
make destroy
```

### The check still finds resources

Each `LEFT` line shows the identifiers. Run `make destroy` first, because the state may still track the resources. Delete the others with the AWS CLI or in the console, in this order: instances, load balancers, NAT gateways, network interfaces, security groups and finally the VPC. Repeat `make verify-clean` until it reports no remaining resources.
