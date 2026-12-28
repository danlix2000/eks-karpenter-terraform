# Troubleshooting

Common problems and how to fix them. Run commands from the repository root with `AWS_PROFILE=karpenter` and `AWS_REGION=us-east-1` set, or through the Makefile.

## AWS credentials

**`No valid credentials for profile karpenter`**

The `aws login` session lasts up to 12 hours. Sign in again:

```bash
aws login --profile karpenter
aws sts get-caller-identity --profile karpenter
```

**`ExpiredToken` or `Unauthorized` while a scenario or the destroy runs**

The `aws login` session ended during the run. Scenario waits stop after three failed Kubernetes API calls in a row, `make destroy` stops before `terraform destroy`, and `make verify-clean` reports `check failed` instead of `ok`. Sign in again, remove what the interrupted scenario left behind, then run it again:

```bash
aws login --profile karpenter
make test-cleanup SCENARIO=11-node-repair
make test SCENARIO=11-node-repair
```

Before a long step such as scenario 11 or `make destroy`, sign in again if less than two hours of the session remain.

**`AWS_ACCESS_KEY_ID is set and would override the karpenter profile`**

Credential environment variables take precedence over the profile, so the scripts refuse to run with them. Unset them:

```bash
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
```

## Terraform

**`terraform/backend.hcl not found`**

Run `make bootstrap` (or `./scripts/bootstrap-state.sh`). It writes the file with the bucket name for the current account.

**`Error acquiring the state lock`**

Another Terraform process holds the S3 lockfile, or an earlier run was interrupted. Make sure no other run is active, then remove the lock with the ID from the error message:

```bash
terraform -chdir=terraform force-unlock <lock-id>
```

**`UnsupportedAvailabilityZoneException` when the cluster is created**

EKS does not support every Availability Zone in every account. The VPC uses the first three zones that need no opt-in, from the `aws_availability_zones` data source. Check which zone EKS rejects and exclude it with the data source `exclude_names` argument.

**`ResourceAlreadyExistsException` for a CloudWatch log group**

EKS recreates `/aws/eks/<cluster>/cluster` if control plane logging was still active after Terraform deleted the log group. Delete the log group, then apply again:

```bash
aws logs delete-log-group --log-group-name /aws/eks/eks-karpenter-demo/cluster
```

**Helm release times out during `make apply`**

The Karpenter pods are pending or crash looping. Check them:

```bash
make kubeconfig
kubectl get pods -n kube-system -l app.kubernetes.io/name=karpenter
kubectl describe pods -n kube-system -l app.kubernetes.io/name=karpenter
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter --tail=50
```

Common causes: the system nodes are not ready yet, or the Pod Identity association or the controller policy is missing (the controller logs an `AccessDenied` or `NoCredentialProviders` error). Fix the cause, then run `make plan` and `make apply` again.

**`LimitExceeded: Cannot exceed quota for PolicySize: 6144` for the Karpenter controller policy**

The Karpenter controller policy is longer than the 6,144-character limit of a customer managed policy. `terraform/karpenter.tf` sets `enable_inline_policy = true`, which attaches the same statements as an inline role policy (limit 10,240 characters). Keep that setting when you change the module configuration.

**`403 Forbidden` when Helm pulls a Karpenter chart**

The charts in `oci://public.ecr.aws/karpenter` are public and are pulled without a login. An expired `public.ecr.aws` login in a Helm registry config causes this error. The Terraform Helm provider uses its own registry config in `terraform/.helm/`, and `scripts/generate-schemas.sh` uses an empty one, so neither reads `~/.config/helm`. For the Helm CLI itself, remove the stale login:

```bash
helm registry logout public.ecr.aws
```

## Cluster access

**`You must be logged in to the server` or a timeout from `kubectl`**

The public endpoint accepts only the IP address that was detected at `make plan`. If your public IP changed, for example after switching networks, the scripts report that this workstation is not allowed. Update the allowed CIDR:

```bash
make plan
make apply
```

The plan changes only `endpoint_public_access_cidrs`.

## Karpenter provisioning

**Pods stay `Pending` and no NodeClaim is created**

Check the Karpenter log for the reason:

```bash
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter --tail=200 | jq -r 'select(.level != "DEBUG") | "\(.time) \(.message)"'
```

Common causes:

- The pod requirements do not match any NodePool, for example a node selector for a label that no NodePool sets. The log shows `incompatible with nodepool`.
- A NodePool limit is reached. The log names the NodePool limit that blocks the launch. Compare `kubectl get nodepools -o wide` with the `limits` in the manifest.
- The pod does not tolerate the taint of a scenario NodePool.

**NodeClaims are created but never become `Ready`**

```bash
kubectl describe nodeclaim <name>
```

- `UnfulfillableCapacity` or `InsufficientInstanceCapacity`: no capacity for the allowed instance types. Broaden the NodePool requirements, or allow on-demand.
- `AuthFailure.ServiceLinkedRoleCreationNotPermitted` or a Spot launch error: the Spot service-linked role is missing. Create it with `aws iam create-service-linked-role --aws-service-name spot.amazonaws.com`.
- The instance starts but does not join: check that the node role has its access entry (`aws eks list-access-entries --cluster-name eks-karpenter-demo`) and that the subnets and security group carry the `karpenter.sh/discovery` tag.

**EC2NodeClass is not `Ready`**

```bash
kubectl get ec2nodeclass default -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}'
```

A missing AMI alias, a misspelt role name or subnets and security groups without the discovery tag are the usual causes.

## Scenarios

**A scenario timed out**

The scenario removes its resources on exit. Read the log in `tests/results/`, then run the scenario again with `KEEP_RESOURCES=true` to inspect the state, and clean up afterwards:

```bash
KEEP_RESOURCES=true make test SCENARIO=05-drift
make test-cleanup SCENARIO=05-drift
```

**Scenario 07: `No FIS experiment template in the Terraform outputs`**

Set `enable_fis_experiment = true` (the default) and apply again.

**Scenario 07: the FIS experiment fails with no targets**

The template targets running instances tagged `karpenter.sh/nodepool=spot-interruption`. The scenario NodePool must be Spot only and its node must be running before the experiment starts. Check the experiment with `aws fis get-experiment --id <id>`.

**Scenario 08: the CapacityBuffer API is not found**

The Karpenter v1.16 documentation shows `autoscaling.x-k8s.io/v1alpha1`, but the v1.16.0 CRD chart serves only `v1beta1`. Check the served versions with:

```bash
kubectl get crd capacitybuffers.autoscaling.x-k8s.io -o jsonpath='{.spec.versions[*].name}'
```

**Scenario 11: SSM Agent is not online**

The node role needs `AmazonSSMManagedInstanceCore` and the node needs outbound HTTPS through the NAT gateway. Check with `aws ssm describe-instance-information`.

## Validation

**kubeconform cannot find a schema**

`scripts/validate-manifests.sh` generates the Karpenter schemas in `.schemas/` from the `karpenter-crd` chart on first use, which needs Helm, yq and network access. Regenerate them after a Karpenter version change:

```bash
make clean
./scripts/validate-manifests.sh
```

kubeconform checks the structure of the manifests but not the CEL validation rules in the CRDs. `make karpenter` covers those with a server-side dry run against the cluster.

## Destroy

**`make destroy` stops with `NodeClaims still exist`**

A NodeClaim cannot finish termination, usually because a pod blocks the drain. Find it:

```bash
kubectl get nodeclaims
kubectl describe nodeclaim <name>
kubectl get pods -A --field-selector spec.nodeName=<node>
```

Delete the blocking pod, wait for the NodeClaim to go, then run `make destroy` again. Do not run `terraform destroy` while Karpenter instances still exist: they block the deletion of the subnets and security groups.

**`DeleteConflict` for the Karpenter node IAM role**

Karpenter creates instance profiles for the node role and deletes them when the EC2NodeClass is deleted. `make destroy` deletes the EC2NodeClasses while the controller is still running for this reason. If an instance profile was left behind, remove it:

```bash
aws iam list-instance-profiles-for-role --role-name eks-karpenter-demo-karpenter-node
aws iam remove-role-from-instance-profile --instance-profile-name <name> --role-name eks-karpenter-demo-karpenter-node
aws iam delete-instance-profile --instance-profile-name <name>
```

Then run `make destroy` again.

**`make verify-clean` reports leftovers**

Each finding shows the resource ID. Delete the resources in the AWS console or with the AWS CLI, starting with EC2 instances, then load balancers, network interfaces, security groups and finally the VPC. Run `make verify-clean` until it passes.

**`make verify-clean` warns that the tagging API still lists resources**

The Resource Groups Tagging API can keep listing deleted resources for hours. After the recorded teardown it still listed an instance that was terminated during the test scenarios. The warning does not fail the check, because the checks above it query each service directly. To confirm a listed resource, ask its own service, for example:

```bash
aws ec2 describe-instances --instance-ids <id> --query 'Reservations[].Instances[].State.Name'
```

EC2 Fleet entries of type `instant` are records of the launch requests that Karpenter makes. They have no capacity attached and cost nothing.
