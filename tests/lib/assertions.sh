#!/usr/bin/env bash
# Pure Bash assertion helpers (no external test frameworks).

CURRENT_TEST_NAME="${CURRENT_TEST_NAME:-unknown}"
CURRENT_TEST_FAILED="${CURRENT_TEST_FAILED:-0}"

fail_assertion() {
  local message="$1"
  printf '[FAIL] %s: %s\n' "$CURRENT_TEST_NAME" "$message" >&2
  CURRENT_TEST_FAILED=1
  return 1
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local message="${3:-values differ}"

  if [[ "$expected" == "$actual" ]]; then
    return 0
  fi

  local exp_fmt
  local act_fmt
  exp_fmt=$(printf '%q' "$expected")
  act_fmt=$(printf '%q' "$actual")
  fail_assertion "${message} (expected=${exp_fmt}, actual=${act_fmt})"
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local message="${3:-expected substring not found}"

  if [[ "$haystack" == *"$needle"* ]]; then
    return 0
  fi

  fail_assertion "${message} (missing=${needle})"
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local message="${3:-unexpected substring found}"

  if [[ "$haystack" != *"$needle"* ]]; then
    return 0
  fi

  fail_assertion "${message} (unexpected=${needle})"
}

assert_file_exists() {
  local path="$1"
  local message="${2:-expected file or directory to exist}"

  if [[ -e "$path" ]]; then
    return 0
  fi

  fail_assertion "${message} (path=${path})"
}

assert_file_not_exists() {
  local path="$1"
  local message="${2:-expected file or directory not to exist}"

  if [[ ! -e "$path" ]]; then
    return 0
  fi

  fail_assertion "${message} (path=${path})"
}

assert_exit_code() {
  local expected_code="$1"
  shift

  local had_errexit=0
  case $- in
    *e*)
      had_errexit=1
      set +e
      ;;
  esac

  "$@"
  local actual_code=$?

  if [[ "$had_errexit" -eq 1 ]]; then
    set -e
  fi

  if [[ "$actual_code" -eq "$expected_code" ]]; then
    return 0
  fi

  fail_assertion "unexpected exit code for '$*' (expected=${expected_code}, actual=${actual_code})"
}
