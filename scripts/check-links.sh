#!/usr/bin/env bash
# Check that every relative link, image and anchor in the documentation exists. Links to other sites
# are not requested, so the result does not depend on the network.
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

problems=0
checked=0

# without_code <file>: the lines outside of fenced code blocks.
without_code() {
  awk '/^ *```/ { fenced = !fenced; next } !fenced' "$1"
}

# anchors <file>: the anchors that GitHub generates from the headings.
anchors() {
  without_code "$1" | awk '/^#+ / {
    heading = tolower($0)
    sub(/^#+ +/, "", heading)
    gsub(/\]\([^)]*\)/, "", heading)
    gsub(/[^a-z0-9 _-]/, "", heading)
    gsub(/ /, "-", heading)
    count = seen[heading]++
    print heading (count ? "-" count : "")
  }'
}

# links <file>: the targets of Markdown links and images and of HTML src and href attributes.
links() {
  without_code "$1" | { grep -oE '\]\([^) ]+\)|(src|href)="[^"]+"' || true; } \
    | sed -E 's/^\]\((.*)\)$/\1/; s/^(src|href)="(.*)"$/\2/'
}

report() {
  log "  FAIL  $1: $2"
  problems=$((problems + 1))
}

main() {
  local file link path anchor target
  while IFS= read -r file; do
    while IFS= read -r link; do
      [[ ! "${link}" =~ ^[a-z]+: ]] || continue
      checked=$((checked + 1))
      path="${link%%#*}"
      anchor=""
      [[ "${link}" != *"#"* ]] || anchor="${link#*#}"
      target="${file}"
      [[ -z "${path}" ]] || target="$(dirname "${file}")/${path}"
      if [[ ! -e "${target}" ]]; then
        report "${file#"${REPO_ROOT}/"}" "${link} does not exist"
      elif [[ -n "${anchor}" ]] && ! grep -qxF -- "${anchor}" < <(anchors "${target}"); then
        report "${file#"${REPO_ROOT}/"}" "${link} has no matching heading"
      fi
    done < <(links "${file}")
  done < <(find "${REPO_ROOT}/README.md" "${REPO_ROOT}/docs" -name '*.md' | sort)

  log "Checked ${checked} links: ${problems} broken"
  ((problems == 0)) || exit 1
}

main "$@"
