#!/usr/bin/env bash
# Render the manifests with offline values and the karpenter chart with the values that Terraform
# passes to it, then validate everything with kubeconform against Kubernetes and Karpenter schemas.
# Needs no AWS or cluster access.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Published schema version for the Kubernetes minor version of the cluster
readonly SCHEMA_KUBERNETES_VERSION="${SCHEMA_KUBERNETES_VERSION:-1.37.2}"
readonly CHART_VALUES="${TF_DIR}/tests/karpenter-values.yaml"
readonly CHART_OUTPUT="${RENDERED_DIR}/helm/karpenter.yaml"

# The chart has no values schema and ignores unknown keys, so a mistyped feature gate would only show
# up as a gate that stays off.
check_feature_gates() {
  local gate rendered
  rendered="$(yq -r 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[]
    | select(.name == "FEATURE_GATES") | .value' "${CHART_OUTPUT}")"
  while IFS= read -r gate; do
    [[ ",${rendered}," == *",${gate^}=true,"* ]] || fail "Feature gate ${gate} does not reach the Karpenter controller"
  done < <(yq -r '.settings.featureGates | to_entries[] | select(.value) | .key' "${CHART_VALUES}")
}

main() {
  require_tools kubeconform helm yq
  [[ -f "${SCHEMA_DIR}/karpenter.sh/nodepool_v1.json" ]] || "${LIB_DIR}/generate-schemas.sh"
  "${LIB_DIR}/render-manifests.sh" --offline

  mkdir -p "$(dirname "${CHART_OUTPUT}")"
  helm_offline template karpenter oci://public.ecr.aws/karpenter/karpenter --version "${KARPENTER_VERSION}" \
    --namespace kube-system --skip-crds --kube-version "${KUBERNETES_VERSION}" --values "${CHART_VALUES}" \
    >"${CHART_OUTPUT}" || fail "Cannot render the karpenter chart ${KARPENTER_VERSION}"
  check_feature_gates
  log "Rendered the karpenter chart ${KARPENTER_VERSION} into ${CHART_OUTPUT#"${REPO_ROOT}/"}"

  kubeconform -strict -summary -output text \
    -kubernetes-version "${SCHEMA_KUBERNETES_VERSION}" \
    -schema-location default \
    -schema-location "${SCHEMA_DIR}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    "${RENDERED_DIR}"
}

main "$@"
