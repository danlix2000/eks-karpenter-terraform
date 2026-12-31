#!/usr/bin/env bash
# Write the project kubeconfig for the verified cluster. The default kubeconfig is not changed.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

main() {
  require_deployment
  use_cluster
  kubectl get nodes
  log ""
  log "Use the cluster in this terminal only with:"
  log "  export KUBECONFIG=${KUBECONFIG}"
}

main "$@"
