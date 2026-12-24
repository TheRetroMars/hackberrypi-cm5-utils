#!/usr/bin/env bash
# Real dtc compilation check for src/dts/hackberrypicm5.dts in isolated TEST_WORK_DIR.

test_dts_compile_zero_warnings() {
  local dts_file="${REPO_ROOT}/src/dts/hackberrypicm5.dts"
  local dtbo_out="${TEST_WORK_DIR}/hackberrypicm5.dtbo"
  local dtc_output=""

  assert_file_exists "$dts_file" "standardized DTS file exists" || return 1

  remove_mock_cmd "dtc"
  if ! command -v dtc >/dev/null 2>&1; then
    fail_assertion "real system dtc command not found"
    return 1
  fi

  if ! dtc_output=$(dtc -@ -I dts -O dtb -o "$dtbo_out" "$dts_file" 2>&1); then
    fail_assertion "dtc -@ compilation failed: ${dtc_output}"
    return 1
  fi
  assert_eq "" "$dtc_output" "dtc -@ emits no warnings or errors" || return 1

  if [[ ! -s "$dtbo_out" ]]; then
    fail_assertion "compiled dtbo output is empty: ${dtbo_out}"
    return 1
  fi

  if ! dtc_output=$(dtc -@ -W avoid_unnecessary_addr_size -W unit_address_vs_reg -I dts -O dtb -o /dev/null "$dts_file" 2>&1); then
    fail_assertion "dtc strict warning check failed: ${dtc_output}"
    return 1
  fi
  assert_eq "" "$dtc_output" "dtc strict warning checks emit no warnings" || return 1
}
