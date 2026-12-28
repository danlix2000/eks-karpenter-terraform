#!/usr/bin/env bash
# Generate strict JSON schemas for kubeconform from the Karpenter CRD chart, so
# that the manifests are validated against the exact Karpenter version in use.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK_DIR=""

cleanup() {
  [[ -z "${WORK_DIR}" ]] || rm -rf "${WORK_DIR}"
}

main() {
  local crd group kind version count=0
  require_tools helm yq jq
  WORK_DIR="$(mktemp -d)"
  trap cleanup EXIT

  # An empty registry config makes the pull anonymous, whatever logins exist locally
  helm template karpenter-crd oci://public.ecr.aws/karpenter/karpenter-crd \
    --registry-config "${WORK_DIR}/registry-config.json" \
    --version "${KARPENTER_VERSION}" >"${WORK_DIR}/crds.yaml" 2>/dev/null \
    || fail "Cannot download the karpenter-crd chart ${KARPENTER_VERSION}"

  rm -rf "${SCHEMA_DIR}"
  while IFS= read -r crd; do
    group="$(jq -r '.spec.group' <<<"${crd}")"
    kind="$(jq -r '.spec.names.kind | ascii_downcase' <<<"${crd}")"
    mkdir -p "${SCHEMA_DIR}/${group}"
    while IFS= read -r version; do
      # Reject unknown fields unless the CRD explicitly allows them
      jq --arg version "${version}" '
        .spec.versions[] | select(.name == $version) | .schema.openAPIV3Schema
        | walk(if type == "object" and has("properties") and (has("additionalProperties") | not)
                  and ((.["x-kubernetes-preserve-unknown-fields"] // false) | not)
               then . + {additionalProperties: false} else . end)
      ' <<<"${crd}" >"${SCHEMA_DIR}/${group}/${kind}_${version}.json"
      count=$((count + 1))
    done < <(jq -r '.spec.versions[].name' <<<"${crd}")
  done < <(yq -o=json -I=0 'select(.kind == "CustomResourceDefinition")' "${WORK_DIR}/crds.yaml")

  log "Generated ${count} schemas for Karpenter ${KARPENTER_VERSION} in ${SCHEMA_DIR#"${REPO_ROOT}/"}/"
}

main "$@"
