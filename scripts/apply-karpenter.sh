#!/usr/bin/env bash
# Render and apply the default EC2NodeClass and the general NodePool, wait until
# Karpenter reports both as ready, then check every test manifest with a server-side
# dry run so the CRD validation rules run before the scenarios do. Warnings count as
# failures, because a Pod Security violation in a Deployment is only a warning here.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

main() {
  require_tools kubectl terraform envsubst curl
  require_deployment
  use_cluster

  "${LIB_DIR}/render-manifests.sh"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/karpenter/"

  info "Waiting for the EC2NodeClass and NodePool to become ready"
  kubectl wait --for=condition=Ready ec2nodeclass/default --timeout=180s
  kubectl wait --for=condition=Ready nodepool/general --timeout=180s
  kubectl get ec2nodeclasses,nodepools

  info "Creating the test namespace and validating the test manifests with a server-side dry run"
  kubectl apply -f "${RENDERED_DIR}/kubernetes/workloads/namespace.yaml"
  kubectl apply --dry-run=server --warnings-as-errors -f "${RENDERED_DIR}/kubernetes/workloads/" >/dev/null
  kubectl apply --dry-run=server --warnings-as-errors --recursive -f "${RENDERED_DIR}/tests/scenarios/" >/dev/null
  info "All test manifests passed the server-side dry run"
}

main "$@"
