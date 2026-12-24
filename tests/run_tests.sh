#!/usr/bin/env bash
# Pure Bash test runner for hackberrypi-cm5-utils.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${TESTS_DIR}/.." && pwd)"

# shellcheck source=tests/lib/assertions.sh
source "${TESTS_DIR}/lib/assertions.sh"
# shellcheck source=tests/lib/test_harness.sh
source "${TESTS_DIR}/lib/test_harness.sh"
# shellcheck source=tests/lib/fixtures.sh
source "${TESTS_DIR}/lib/fixtures.sh"

discover_and_run_tests() {
  local test_file
  local test_fn
  local fn_list=()

  for test_file in "${TESTS_DIR}/test_"*.sh; do
    if [[ ! -f "$test_file" ]]; then
      continue
    fi
    # shellcheck source=/dev/null
    source "$test_file"
  done

  while IFS= read -r test_fn; do
    if [[ "$test_fn" == test_* ]]; then
      fn_list+=("$test_fn")
    fi
  done < <(declare -F | awk '{print $3}')

  for test_fn in "${fn_list[@]}"; do
    run_test "$test_fn"
  done
}

run_static_checks() {
  local -a targets=(
    "${REPO_DIR}/hackberrypi_cm5_patch_pi_os.sh"
    "${REPO_DIR}/hackberrypi_cm5_install_driver.sh"
    "${TESTS_DIR}/run_tests.sh"
    "${TESTS_DIR}/lib/"*.sh
    "${TESTS_DIR}/test_"*.sh
    "${TESTS_DIR}/manual/"*.sh
    "${TESTS_DIR}/mocks/bin/"*
  )

  printf '\n=== Static Checks ===\n'
  shellcheck -x "${targets[@]}"
  shfmt -d -i 2 -ci -bn "${targets[@]}"
  printf 'PASS shellcheck and shfmt\n'
}

main() {
  local test_rc=0
  discover_and_run_tests || test_rc=$?
  print_test_summary || test_rc=$?
  run_static_checks
  return "$test_rc"
}

main "$@"
