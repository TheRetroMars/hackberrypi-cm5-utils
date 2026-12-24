#!/usr/bin/env bash
# Pure Bash test lifecycle, mktemp -d + trap isolation, and summary reporting.

TESTS_TOTAL=0
TESTS_PASSED=0
TESTS_FAILED=0
FAILED_TEST_NAMES=()

TESTS_DIR="${TESTS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
REPO_ROOT="${REPO_ROOT:-$(cd "${TESTS_DIR}/.." && pwd)}"
SCRIPT_UNDER_TEST="${SCRIPT_UNDER_TEST:-${REPO_ROOT}/hackberrypi_cm5_patch_pi_os.sh}"
MOCKS_SRC_DIR="${MOCKS_SRC_DIR:-${TESTS_DIR}/mocks/bin}"

ORIG_PATH="${ORIG_PATH:-$PATH}"
TEST_WORK_DIR=""
TEST_MOCK_BIN=""
TEST_MOCK_LOG=""
TEST_TMPDIR=""

reset_mock_env() {
  unset MOCK_FINDMNT_ROOT_SRC
  unset MOCK_FINDMNT_BOOTFW_PRESENT
  unset MOCK_FINDMNT_BOOTFW_SRC
  unset MOCK_FINDMNT_SCAN_FILE
  unset MOCK_FINDMNT_TARGET_MAP_FILE
  unset MOCK_FINDMNT_FAIL
  unset MOCK_LSBLK_PKNAME_MAP
  unset MOCK_LSBLK_LABEL_MAP
  unset MOCK_LSBLK_FAIL_ON
  unset MOCK_DTC_FAIL
  unset MOCK_DTC_EMPTY_OUT
  unset MOCK_FDTOVERLAY_FAIL
  unset MOCK_SYNC_FAIL
  unset MOCK_DF_AVAIL_KB
  unset MOCK_DF_FAIL
  unset MOCK_MV_FAIL_PATTERN
}

cleanup_isolated_env() {
  local exit_code=$?
  if [[ -n "${ORIG_PATH:-}" ]]; then
    export PATH="$ORIG_PATH"
  fi
  if [[ -n "$TEST_WORK_DIR" ]] && [[ -d "$TEST_WORK_DIR" ]]; then
    rm -rf -- "$TEST_WORK_DIR"
  fi
  return "$exit_code"
}

setup_isolated_env() {
  reset_mock_env
  TEST_WORK_DIR=$(mktemp -d)
  TEST_MOCK_BIN="${TEST_WORK_DIR}/mock_bin"
  TEST_MOCK_LOG="${TEST_WORK_DIR}/mock.log"
  TEST_TMPDIR="${TEST_WORK_DIR}/tmp"

  mkdir -p "$TEST_MOCK_BIN" "$TEST_TMPDIR"
  : >"$TEST_MOCK_LOG"

  if [[ -d "$MOCKS_SRC_DIR" ]]; then
    cp -f "${MOCKS_SRC_DIR}/"* "$TEST_MOCK_BIN/"
    chmod +x "${TEST_MOCK_BIN}/"*
  fi

  export PATH="${TEST_MOCK_BIN}:${ORIG_PATH}"
  export TMPDIR="$TEST_TMPDIR"
  export TEST_WORK_DIR
  export TEST_MOCK_BIN
  export TEST_MOCK_LOG
}

remove_mock_cmd() {
  local cmd_name="$1"
  rm -f -- "${TEST_MOCK_BIN}/${cmd_name}"
}

hide_system_cmd() {
  local cmd_name="$1"
  local filtered_path=""
  local dir
  local IFS=':'

  remove_mock_cmd "$cmd_name"
  for dir in $ORIG_PATH; do
    if [[ -n "$dir" ]] && [[ -x "${dir}/${cmd_name}" ]]; then
      continue
    fi
    if [[ -z "$filtered_path" ]]; then
      filtered_path="$dir"
    else
      filtered_path="${filtered_path}:${dir}"
    fi
  done
  export PATH="${TEST_MOCK_BIN}:${filtered_path}"
}

source_script_under_test() {
  if [[ ! -f "$SCRIPT_UNDER_TEST" ]]; then
    fail_assertion "script under test not found: ${SCRIPT_UNDER_TEST}"
    return 1
  fi
  # shellcheck source=/dev/null
  source "$SCRIPT_UNDER_TEST"
}

run_test() {
  local test_fn="$1"
  TESTS_TOTAL=$((TESTS_TOTAL + 1))

  local status=0
  (
    export CURRENT_TEST_NAME="$test_fn"
    CURRENT_TEST_FAILED=0
    trap cleanup_isolated_env EXIT INT TERM
    setup_isolated_env
    "$test_fn"
    if [[ "$CURRENT_TEST_FAILED" -ne 0 ]]; then
      exit 1
    fi
  ) || status=$?

  if [[ "$status" -eq 0 ]]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf 'PASS %s\n' "$test_fn"
  else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    FAILED_TEST_NAMES+=("$test_fn")
    printf 'FAIL %s\n' "$test_fn"
  fi
}

print_test_summary() {
  printf '\n=== Test Summary ===\n'
  printf 'Total:  %d\n' "$TESTS_TOTAL"
  printf 'Passed: %d\n' "$TESTS_PASSED"
  printf 'Failed: %d\n' "$TESTS_FAILED"

  if [[ "$TESTS_FAILED" -gt 0 ]]; then
    local name
    printf 'Failed tests:\n'
    for name in "${FAILED_TEST_NAMES[@]}"; do
      printf '  - %s\n' "$name"
    done
    return 1
  fi

  return 0
}
