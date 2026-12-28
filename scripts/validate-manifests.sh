#!/usr/bin/env bash
# Render the manifests with offline values and validate them with kubeconform
# against Kubernetes and Karpenter schemas. Needs no AWS access.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Latest Kubernetes version published in the kubeconform schema repository
readonly SCHEMA_KUBERNETES_VERSION="${SCHEMA_KUBERNETES_VERSION:-1.34.12}"

main() {
  require_tools kubeconform
  [[ -f "${SCHEMA_DIR}/karpenter.sh/nodepool_v1.json" ]] || "${LIB_DIR}/generate-schemas.sh"
  "${LIB_DIR}/render-manifests.sh" --offline
  kubeconform -strict -summary -output text \
    -kubernetes-version "${SCHEMA_KUBERNETES_VERSION}" \
    -schema-location default \
    -schema-location "${SCHEMA_DIR}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    "${RENDERED_DIR}"
}

main "$@"
