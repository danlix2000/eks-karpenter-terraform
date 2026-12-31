#!/usr/bin/env bash
# Run the guard tests offline, several at a time.
# Usage: run.sh [prefix...], for example run.sh destroy or run.sh destroy.preview state.init
set -euo pipefail

# shellcheck source=tests/guards/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

work_directory=""

# list_tests [prefix...]: the selected tests as <file>.<name>, from <file>_test.sh and test_<name>.
list_tests() {
  local file name prefix
  for file in "${GUARDS_DIR}"/*_test.sh; do
    while IFS= read -r name; do
      name="$(basename "${file}" _test.sh).${name}"
      for prefix in "${@:-}"; do
        if [[ "${name}" == "${prefix}"* ]]; then
          printf '%s\n' "${name}"
          break
        fi
      done
    done < <(sed -nE 's/^test_([a-z_]+)\(\) \{$/\1/p' "${file}")
  done
}

# run_test <file>.<name>: run one test in a copy of the template and store its result.
run_test() {
  local sandbox="${work_directory}/$1"
  cp -R "${work_directory}/template" "${sandbox}"
  if (
    enter_sandbox "${sandbox}"
    # shellcheck source=/dev/null
    source "${GUARDS_DIR}/${1%%.*}_test.sh"
    "test_${1#*.}"
  ) >"${work_directory}/output.$1" 2>&1; then
    printf 'ok    %s\n' "$1" >"${work_directory}/result.$1"
  else
    {
      printf 'FAIL  %s\n' "$1"
      cat "${work_directory}/output.$1"
    } >"${work_directory}/result.$1"
  fi
  rm -rf "${sandbox}"
}

main() {
  local tests name jobs failed=0
  mapfile -t tests < <(list_tests "$@")
  ((${#tests[@]} > 0)) || {
    printf 'No test matches: %s\n' "$*" >&2
    exit 2
  }
  jobs="$(nproc)"
  work_directory="$(mktemp -d)"
  trap 'rm -rf "${work_directory}"' EXIT
  (prepare_template "${work_directory}/template")

  for name in "${tests[@]}"; do
    while (($(jobs -rp | wc -l) >= jobs)); do
      wait -n || true
    done
    run_test "${name}" &
  done
  wait

  # A test that left no result counts as failed
  for name in "${tests[@]}"; do
    cat "${work_directory}/result.${name}" 2>/dev/null || printf 'FAIL  %s: no result\n' "${name}"
    grep -q '^ok ' "${work_directory}/result.${name}" 2>/dev/null || failed=$((failed + 1))
  done
  printf '\nGuard tests: %s run, %s failed\n' "${#tests[@]}" "${failed}"
  ((failed == 0))
}

main "$@"
