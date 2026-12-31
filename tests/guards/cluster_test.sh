#!/usr/bin/env bash
# kubectl and Helm only reach the verified cluster of this deployment, through the project kubeconfig
# and an explicit context.

# Commands that use the cluster
readonly COMMANDS=(
  "scripts/kubeconfig.sh"
  "scripts/apply-karpenter.sh"
  "scripts/run-scenario.sh 01-provisioning"
  "tests/scenarios/01-provisioning/run.sh"
  "scripts/destroy.sh --confirm ${DEPLOYMENT}"
)

every_command_is_refused() {
  local command arguments
  for command in "${COMMANDS[@]}"; do
    read -ra arguments <<<"${command}"
    expect_refused "$1" bash "${arguments[@]}"
  done
}

test_project_kubeconfig_only() {
  run make kubeconfig
  expect_status 0
  expect_isolated
  expect_call '^kubectl .* get nodes'
  [[ "$(stat -c %a ".kube/${CLUSTER}.config")" == 600 ]] || problem "the project kubeconfig is readable by others"
}

test_context_of_another_cluster() {
  printf 'https://OTHER.gr7.%s.eks.amazonaws.com\n' "${REGION}" >"${STUB_DATA}/kubeconfig-server"
  every_command_is_refused "does not lead to the endpoint of the verified cluster"
  refute_call '^kubectl .* (get|logs|wait)'
}

test_cluster_of_another_project() {
  respond eks describe-cluster "$(cluster_json "" another-project)"
  every_command_is_refused "lacks the ownership tags"
  refute_call '^kubectl '
}

test_cluster_without_tags() {
  respond eks describe-cluster "$(cluster_json | jq 'del(.cluster.tags)')"
  every_command_is_refused "lacks the ownership tags"
  refute_call '^kubectl '
}

test_cluster_in_another_region_or_account() {
  respond eks describe-cluster "$(cluster_json "arn:aws:eks:${OTHER_REGION}:${ACCOUNT}:cluster/${CLUSTER}")"
  every_command_is_refused "Unexpected AWS response for cluster ${CLUSTER}"
  respond eks describe-cluster "$(cluster_json "arn:aws:eks:${REGION}:${OTHER_ACCOUNT}:cluster/${CLUSTER}")"
  every_command_is_refused "Unexpected AWS response for cluster ${CLUSTER}"
  refute_call '^kubectl '
}

test_cluster_cannot_be_read() {
  respond_error eks describe-cluster AccessDeniedException
  every_command_is_refused "Access denied"
  refute_call '^kubectl '
}

test_workstation_not_allowed() {
  respond eks describe-cluster "$(cluster_json | jq '.cluster.resourcesVpcConfig.publicAccessCidrs = ["198.51.100.7/32"]')"
  every_command_is_refused "is not allowed to reach the EKS API"
  refute_call '^kubectl '
}

test_inherited_cluster_settings_are_not_used() {
  export KUBECONFIG="${HOME}/.kube/config" KUBE_CONFIG_PATH="${HOME}/.kube/config" KUBE_CTX="${OTHER_CLUSTER}"
  export KUBE_HOST=https://example.com HELM_KUBECONTEXT="${OTHER_CLUSTER}" KUBERNETES_MASTER=https://example.com
  run make kubeconfig
  expect_status 0
  run make plan
  expect_status 0
  run make karpenter
  expect_status 0
  expect_call '^kubectl .* apply'
  expect_isolated
}

test_kubectl_before_verification() {
  # The unquoted function call belongs to the script under test
  # shellcheck disable=SC2016
  expect_refused "kubectl was called before the cluster was verified" \
    bash -c 'set -euo pipefail; source scripts/lib.sh; load_config; kubectl get nodes'
  refute_call 'kubectl'
}

# Every kubectl call goes through the wrapper in scripts/lib.sh, and every Helm call through the
# offline wrapper. This finds calls that bypass them, also in the Makefile.
test_no_direct_calls() {
  local calls
  calls="$(grep -nE '(^|[^-_[:alnum:]"])(command|exec|env|sudo) +(kubectl|helm)|^[[:space:]]*helm |\$\((kubectl|helm) .*--(context|kubeconfig)|/kubectl' \
    Makefile scripts/*.sh tests/lib.sh tests/scenarios/*/run.sh | grep -vE '^scripts/lib\.sh:|kubectl version --client' || true)"
  [[ -z "${calls}" ]] || problem "direct calls: ${calls}"
  ! grep -nE 'kubectl|helm ' Makefile | grep -v '##' || problem "the Makefile calls kubectl or helm directly"
}
