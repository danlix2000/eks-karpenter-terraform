#!/usr/bin/env bash
# Delete the Terraform state of the deployment in config.env after make destroy. Removes only the
# versions of this deployment's state objects. The bucket itself is deleted only on request, and
# only when nothing else is stored in it.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/state-lib.sh
source "${LIB_DIR}/state-lib.sh"

versions=""

usage() {
  cat <<USAGE
Usage: $(basename "$0") [--delete-bucket] [--confirm <account>/<region>/<cluster>] [--help]

Back up and delete every version of the Terraform state of the deployment in
config.env. Refuses while the state tracks resources or is locked.

Options:
  --delete-bucket  Also delete the state bucket when it holds no other objects
  --confirm <id>   Confirm without a prompt. The ID must match the deployment
                   that the preview shows
  --help           Show this help
USAGE
}

# check_state_empty <key>: stop unless the latest version of a state object tracks no resources. The
# object may be missing, for example after an earlier run that did not finish.
check_state_empty() {
  local facts
  fetch_state "$1" || return 0
  facts="$(state_facts <<<"${FETCHED_STATE}")" || fail "Cannot interpret the state at $1"
  (($(jq '.resources' <<<"${facts}") == 0)) \
    || fail "The state at $1 still tracks $(jq '.resources' <<<"${facts}") resources. Run make destroy first."
}

# read_versions: list the object versions and delete markers of the given keys as JSON lines. S3 can
# only filter by prefix, so other keys that share the prefix are removed here.
read_versions() {
  local key
  versions=""
  for key in "$@"; do
    bucket_lookup "" list-object-versions --prefix "${key}"
    versions+="$(jq -c --arg key "${key}" '
      ((.Versions // [])[] | {Key, VersionId, Size, marker: false}),
      ((.DeleteMarkers // [])[] | {Key, VersionId, Size: 0, marker: true})
      | select(.Key == $key)' <<<"${AWS_RESPONSE:-{\}}")"$'\n'
  done
  versions="$(sed '/^$/d' <<<"${versions}")"
}

back_up_versions() {
  local directory="$1" version key id number=0
  mkdir -p "${directory}"
  chmod 700 "${directory}"
  while IFS= read -r version; do
    key="$(jq -r '.Key' <<<"${version}")"
    id="$(jq -r '.VersionId' <<<"${version}")"
    number=$((number + 1))
    bucket_lookup "" get-object --key "${key}" --version-id "${id}" \
      "${directory}/$(printf '%04d' "${number}")-$(basename "${key}")"
  done < <(jq -c 'select(.marker | not)' <<<"${versions}")
  log "Saved ${number} state versions in ${directory#"${REPO_ROOT}/"}. They can contain sensitive values."
}

delete_versions() {
  local batch
  while IFS= read -r batch; do
    aws_lookup "" s3api delete-objects --bucket "${TF_STATE_BUCKET}" --expected-bucket-owner "${AWS_ACCOUNT_ID}" \
      --delete "${batch}"
    [[ "$(jq '.Errors // [] | length' <<<"${AWS_RESPONSE:-{\}}")" == 0 ]] || fail "Some versions were not deleted: ${AWS_RESPONSE}"
  done < <(jq -sc '[.[] | {Key, VersionId}] | range(0; length; 500) as $start
    | {Objects: .[$start:$start + 500], Quiet: true}' <<<"${versions}")
}

delete_empty_bucket() {
  local keys
  bucket_lookup "" list-object-versions --max-items 1000
  keys="$(jq -r '[((.Versions // []) + (.DeleteMarkers // []))[].Key] | unique[:10][] | "  \(.)"' <<<"${AWS_RESPONSE:-{\}}")"
  if [[ -n "${keys}" ]]; then
    log "Kept bucket ${TF_STATE_BUCKET}, because it holds other objects or old versions of them, such as:"
    log "${keys}"
    return
  fi
  bucket_lookup "" delete-bucket
  log "Deleted bucket ${TF_STATE_BUCKET}"
}

main() {
  local delete_bucket=false confirmation="" keys key status=0
  while (($# > 0)); do
    case "$1" in
      --delete-bucket) delete_bucket=true ;;
      --confirm)
        confirmation="${2:?--confirm needs a deployment ID}"
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        exit 2
        ;;
    esac
    shift
  done

  require_deployment
  find_state_bucket || fail "State bucket ${TF_STATE_BUCKET} does not exist, so there is no state to delete"
  if find_cluster; then
    fail "Cluster ${CLUSTER_NAME} still exists. Run make destroy first."
  fi
  key="$(state_key)"
  keys=("${key}" "${key}.tflock")
  bucket_lookup 404 head-object --key "${key}.tflock" || status=$?
  ((status == NOT_FOUND)) || fail "The state is locked by a running Terraform command. If none is running, see docs/troubleshooting.md."
  check_state_empty "${key}"
  read_versions "${keys[@]}"

  log "Deployment:  ${DEPLOYMENT_ID}"
  log "Identity:    ${IDENTITY_ARN}"
  log "Bucket:      ${TF_STATE_BUCKET}"
  log "To be deleted, all versions included:"
  for key in "${keys[@]}"; do
    log "  ${key} ($(jq -s --arg key "${key}" '[.[] | select(.Key == $key)] | length' <<<"${versions}") versions and delete markers)"
  done
  if [[ "${delete_bucket}" == true ]]; then
    log "  the bucket itself, if it holds no other objects"
  fi
  confirm_deployment "${confirmation}"

  if [[ -n "${versions}" ]]; then
    back_up_versions "${REPO_ROOT}/.state-backup/${DEPLOYMENT_ID}/$(date -u +%Y%m%dT%H%M%SZ)"
    delete_versions
    log "Deleted the state of ${DEPLOYMENT_ID}"
  fi
  [[ "${delete_bucket}" == false ]] || delete_empty_bucket
}

main "$@"
