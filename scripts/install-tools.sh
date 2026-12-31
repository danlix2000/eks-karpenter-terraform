#!/usr/bin/env bash
# Install pinned releases of the lint and test tools on Linux x86-64. The SHA-256 checksum of every
# download is verified before the file is unpacked. CI installs all of its tools with this script.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# tool|version|SHA-256 checksum|URL|file in the archive
readonly TOOLS="
gitleaks|8.30.1|551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb|https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_linux_x64.tar.gz|gitleaks
helm|4.3.3|6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656|https://get.helm.sh/helm-v4.3.3-linux-amd64.tar.gz|linux-amd64/helm
kubeconform|0.8.0|9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883|https://github.com/yannh/kubeconform/releases/download/v0.8.0/kubeconform-linux-amd64.tar.gz|kubeconform
shellcheck|0.12.0|28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754|https://github.com/koalaman/shellcheck/releases/download/v0.12.0/shellcheck-v0.12.0.linux.x86_64.tar.xz|shellcheck-v0.12.0/shellcheck
terraform|1.17.3|c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510|https://releases.hashicorp.com/terraform/1.17.3/terraform_1.17.3_linux_amd64.zip|terraform
tflint|0.66.0|22be11cadc25cd02401e94c0ccc91aa63467debb8485c2a755d98f4c0a9d1e2e|https://github.com/terraform-linters/tflint/releases/download/v0.66.0/tflint_linux_amd64.zip|tflint
trivy|0.77.0|c9504e6ff8184b91e8e7266c84ad8538f76347f1e5488e07cb083855883cd9a6|https://github.com/aquasecurity/trivy/releases/download/v0.77.0/trivy_0.77.0_Linux-64bit.tar.gz|trivy
yq|4.55.1|6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9|https://github.com/mikefarah/yq/releases/download/v4.55.1/yq_linux_amd64|yq
"

work_directory=""

usage() {
  cat <<USAGE
Usage: $(basename "$0") <directory> <tool>...

Download pinned releases, verify their checksums and install them into the
directory, which must be on the PATH.

Tools: $(awk -F'|' 'NF { printf "%s ", $1 }' <<<"${TOOLS}")
USAGE
}

install_tool() {
  local name="$1" directory="$2" entry version checksum url member download
  entry="$(grep "^${name}|" <<<"${TOOLS}")" || fail "Unknown tool ${name}"
  IFS='|' read -r _ version checksum url member <<<"${entry}"
  download="${work_directory}/${name}.download"

  curl -fsSL --proto '=https' --retry 3 --max-time 300 -o "${download}" "${url}" || fail "Cannot download ${url}"
  sha256sum --check --status <<<"${checksum}  ${download}" || fail "Checksum mismatch for ${name} ${version}"
  case "${url}" in
    *.zip) unzip -q -o "${download}" "${member}" -d "${work_directory}" ;;
    *.tar.gz | *.tar.xz) tar -xf "${download}" -C "${work_directory}" "${member}" ;;
    *) cp "${download}" "${work_directory}/${member}" ;;
  esac
  install -m 0755 "${work_directory}/${member}" "${directory}/${name}"
  log "Installed ${name} ${version}"
}

main() {
  local directory="${1:-}" name
  if [[ -z "${directory}" || "${directory}" == "--help" || "${directory}" == "-h" ]] || (($# < 2)); then
    usage
    [[ "${directory}" == -* ]] || exit 2
    exit 0
  fi
  shift
  [[ "$(uname -sm)" == "Linux x86_64" ]] || fail "The pinned releases are for Linux x86-64 only"
  require_tools curl sha256sum tar unzip install

  mkdir -p "${directory}"
  work_directory="$(mktemp -d)"
  trap 'rm -rf "${work_directory}"' EXIT
  for name in "$@"; do
    install_tool "${name}" "${directory}"
  done
}

main "$@"
