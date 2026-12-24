#!/usr/bin/env bash
# Unit, contract, and Kbuild checks for src/max17048/hackberrypi-max17048.c.

MAX17048_SRC_DIR="${REPO_DIR}/src/max17048"
MAX17048_SRC="${MAX17048_SRC_DIR}/hackberrypi-max17048.c"
MAX17048_MAKEFILE="${MAX17048_SRC_DIR}/Makefile"
MAX17048_MOCK_DIR="${TESTS_DIR}/max17048"
MAX17048_KDIR="/lib/modules/$(uname -r)/build"

_max17048_run_c_case() {
  local case_name="$1"
  local pm_sleep="${2:-1}"
  local tmpdir
  local rc=0

  assert_file_exists "$MAX17048_SRC" "driver source missing" || return 1
  assert_file_exists "${MAX17048_MOCK_DIR}/test_max17048.c" \
    "C mock test missing" || return 1

  tmpdir="$(mktemp -d)"
  if ! gcc -std=gnu11 -Wall -Wextra -Werror -Wshadow -Wstrict-prototypes \
    -fsanitize=address,undefined \
    -DMOCK_CONFIG_PM_SLEEP="${pm_sleep}" \
    -I"${MAX17048_MOCK_DIR}/mock_headers" \
    "${MAX17048_MOCK_DIR}/test_max17048.c" \
    -o "${tmpdir}/test_max17048"; then
    rm -rf "$tmpdir"
    fail_assertion "failed to compile C mock harness for ${case_name}"
    return 1
  fi

  "${tmpdir}/test_max17048" "$case_name" || rc=$?
  rm -rf "$tmpdir"
  assert_eq "0" "$rc" "C mock test failed: ${case_name}"
}

test_max17048_license_and_language() {
  local content
  assert_file_exists "$MAX17048_SRC" "driver source missing" || return 1
  content="$(cat "$MAX17048_SRC")"

  assert_contains "$content" "// SPDX-License-Identifier: GPL-2.0-only" \
    "missing SPDX GPL-2.0-only header" || return 1
  assert_contains "$content" 'MODULE_LICENSE("GPL");' \
    "missing MODULE_LICENSE GPL" || return 1
  assert_contains "$content" \
    'MODULE_DESCRIPTION("MAX17048 fuel gauge driver for HackberryPi CM5");' \
    "missing MODULE_DESCRIPTION" || return 1
  assert_not_contains "$content" "Copyright" "unexpected Copyright notice" \
    || return 1
  assert_not_contains "$content" "MODULE_AUTHOR" "unexpected MODULE_AUTHOR" \
    || return 1
  assert_not_contains "$content" "GPL-3" "unexpected GPL-3 reference" \
    || return 1
  assert_not_contains "$content" "CNflysky" "unexpected author remnant" \
    || return 1
  assert_not_contains "$content" "adrianchen91" "unexpected author remnant" \
    || return 1
  if LC_ALL=C grep -q $'[^ -~\t]' "$MAX17048_SRC"; then
    fail_assertion "non-ASCII character found in driver source"
    return 1
  fi
}

test_max17048_no_blacklisted_symbols() {
  local sym
  local -a banned=(
    MAX17048_VCELL_LSB_NUM MAX17048_VCELL_LSB_DEN MAX17048_SOC_LSB_INV
    MAX17048_CRATE_LSB_NUM MAX17048_CRATE_LSB_DEN MAX17048_CRATE_NOISE_THR
    MAX17048_FULL_SOC_THR MAX17048_TTE_CONST_NUM MAX17048_TTE_CONST_DEN
    MAX17048_TTE_RATE_THR MAX17048_TTE_TUNING_FACTOR
    MAX17048_CAP_FULL_THR MAX17048_CAP_CRIT_THR MAX17048_CAP_LOW_THR
    MAX17048_DEFAULT_CAP_UAH MAX17048_MAX_CAP_UAH MAX17048_MAX_ENERGY_UWH
    charge_full_design_uah energy_full_design_uwh ac_adapter
    max17048_read_reg max17048_get_crate max17048_get_current
    max17048_get_time_to_empty max17048_get_time_to_full
    battery_get_property max17048_ac_get_property max17048_ac_props
    max17048_ac_desc max17048_work max17048_irq_handler max17048_remove
    max17048-mains POWER_SUPPLY_PROP_CURRENT_NOW
    POWER_SUPPLY_PROP_TIME_TO_EMPTY_NOW POWER_SUPPLY_PROP_TIME_TO_FULL_NOW
  )

  assert_file_exists "$MAX17048_SRC" "driver source missing" || return 1
  for sym in "${banned[@]}"; do
    if grep -qwF "$sym" "$MAX17048_SRC"; then
      fail_assertion "blacklisted symbol found: ${sym}"
      return 1
    fi
  done
}

test_max17048_contract_symbols() {
  local content
  assert_file_exists "$MAX17048_SRC" "driver source missing" || return 1
  content="$(cat "$MAX17048_SRC")"

  assert_contains "$content" '.name = "max17048"' "missing driver name" \
    || return 1
  assert_contains "$content" '"hackberrypi,max17048-battery"' \
    "missing compatible string" || return 1
  assert_contains "$content" 'MODULE_DEVICE_TABLE(of, max17048_of_ids);' \
    "missing OF MODULE_DEVICE_TABLE" || return 1
  assert_contains "$content" 'MODULE_DEVICE_TABLE(i2c, max17048_i2c_ids);' \
    "missing I2C MODULE_DEVICE_TABLE" || return 1
  assert_contains "$content" '.name = "battery"' \
    "missing battery power_supply name" || return 1
  assert_contains "$content" 'REGMAP_ENDIAN_BIG' \
    "missing REGMAP_ENDIAN_BIG" || return 1
  assert_contains "$content" 'INIT_DEFERRABLE_WORK' \
    "missing INIT_DEFERRABLE_WORK" || return 1
  assert_contains "$content" 'DEFINE_SIMPLE_DEV_PM_OPS' \
    "missing DEFINE_SIMPLE_DEV_PM_OPS" || return 1
  assert_not_contains "$content" 'i2c_check_functionality' \
    "unexpected i2c_check_functionality call" || return 1
  assert_not_contains "$content" 'LINUX_VERSION_CODE' \
    "unexpected LINUX_VERSION_CODE check" || return 1
  assert_not_contains "$content" 'battery-capacity' \
    "unexpected legacy battery-capacity property" || return 1
  assert_not_contains "$content" 'max17048-mains' \
    "unexpected virtual AC device" || return 1
}

test_max17048_rmmod_safe_contract() {
  local content
  assert_file_exists "$MAX17048_SRC" "driver source missing" || return 1
  content="$(cat "$MAX17048_SRC")"

  assert_contains "$content" 'devm_add_action_or_reset' \
    "missing devm_add_action_or_reset" || return 1
  assert_not_contains "$content" 'request_irq' \
    "unexpected IRQ registration" || return 1
  assert_not_contains "$content" 'timer_setup' \
    "unexpected timer" || return 1
  assert_not_contains "$content" 'kthread' \
    "unexpected kthread" || return 1
}

test_max17048_kbuild_compile() {
  local tmpdir
  local log
  local rc=0

  assert_file_exists "$MAX17048_SRC" "driver source missing" || return 1
  assert_file_exists "$MAX17048_MAKEFILE" "driver Makefile missing" || return 1
  assert_file_exists "$MAX17048_KDIR" "kernel headers missing" || return 1

  tmpdir="$(mktemp -d)"
  cp "$MAX17048_SRC" "$MAX17048_MAKEFILE" "$tmpdir/"
  log="$(make -C "$tmpdir" KDIR="$MAX17048_KDIR" modules 2>&1)" || rc=$?
  rm -rf "$tmpdir"

  assert_eq "0" "$rc" "kbuild failed: ${log}" || return 1
  assert_not_contains "${log,,}" "warning:" "kbuild warning: ${log}"
}

test_max17048_ko_modinfo() {
  local tmpdir
  local info
  local kver
  local kver_re
  local rc=0

  assert_file_exists "$MAX17048_SRC" "driver source missing" || return 1
  assert_file_exists "$MAX17048_MAKEFILE" "driver Makefile missing" || return 1
  assert_file_exists "$MAX17048_KDIR" "kernel headers missing" || return 1

  kver="$(uname -r)"
  kver_re="${kver//./\\.}"
  kver_re="${kver_re//+/\\+}"
  tmpdir="$(mktemp -d)"
  cp "$MAX17048_SRC" "$MAX17048_MAKEFILE" "$tmpdir/"
  make -C "$tmpdir" KDIR="$MAX17048_KDIR" modules >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    info="$(modinfo "${tmpdir}/hackberrypi-max17048.ko" 2>&1)" || rc=$?
  fi
  rm -rf "$tmpdir"

  assert_eq "0" "$rc" "kbuild or modinfo failed" || return 1
  assert_contains "$info" "license:        GPL" "unexpected license" || return 1
  assert_not_contains "$info" "author:" "unexpected author field" || return 1
  assert_contains "$info" \
    "description:    MAX17048 fuel gauge driver for HackberryPi CM5" \
    "unexpected description" || return 1
  if ! grep -Eq '^alias:[[:space:]]+of:N\*T\*Chackberrypi,max17048-battery' \
    <<<"$info"; then
    fail_assertion "missing anchored OF modalias"
    return 1
  fi
  if ! grep -Eq '^alias:[[:space:]]+i2c:max17048$' <<<"$info"; then
    fail_assertion "missing anchored i2c modalias"
    return 1
  fi
  if ! grep -Eq "^vermagic:[[:space:]]+${kver_re}" <<<"$info"; then
    fail_assertion "vermagic mismatch for ${kver}"
    return 1
  fi
  if ! grep -Eq '^depends:[[:space:]]+regmap-i2c$' <<<"$info"; then
    fail_assertion "unexpected depends field"
    return 1
  fi
}

test_max17048_ko_symbols() {
  local tmpdir
  local all_syms
  local global_syms
  local undef_syms
  local rc=0

  assert_file_exists "$MAX17048_SRC" "driver source missing" || return 1
  assert_file_exists "$MAX17048_MAKEFILE" "driver Makefile missing" || return 1
  assert_file_exists "$MAX17048_KDIR" "kernel headers missing" || return 1

  tmpdir="$(mktemp -d)"
  cp "$MAX17048_SRC" "$MAX17048_MAKEFILE" "$tmpdir/"
  make -C "$tmpdir" KDIR="$MAX17048_KDIR" modules >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    all_syms="$(nm "${tmpdir}/hackberrypi-max17048.ko" 2>&1)" || rc=$?
    global_syms="$(nm --defined-only -g "${tmpdir}/hackberrypi-max17048.ko" 2>&1)" \
      || rc=$?
    undef_syms="$(nm -u "${tmpdir}/hackberrypi-max17048.ko" 2>&1)" || rc=$?
  fi
  rm -rf "$tmpdir"

  assert_eq "0" "$rc" "kbuild or nm failed" || return 1
  assert_not_contains "$all_syms" "__ksymtab_" "unexpected exported symbol" \
    || return 1
  assert_not_contains "$global_syms" "max17048_" \
    "unexpected exported max17048 symbol" || return 1
  assert_not_contains "$undef_syms" "request_irq" \
    "unexpected request_irq dependency" || return 1
  assert_not_contains "$undef_syms" "devm_request_irq" \
    "unexpected devm_request_irq dependency" || return 1
  assert_not_contains "$undef_syms" "request_threaded_irq" \
    "unexpected IRQ symbol" || return 1
  assert_not_contains "$undef_syms" "devm_request_threaded_irq" \
    "unexpected devm_request_threaded_irq dependency" || return 1
  assert_not_contains "$undef_syms" "kthread_" \
    "unexpected kthread symbol" || return 1
  assert_contains "$undef_syms" "i2c_register_driver" \
    "missing i2c_register_driver dependency" || return 1
  assert_contains "$undef_syms" "devm_power_supply_register" \
    "missing devm_power_supply_register dependency" || return 1
  assert_contains "$undef_syms" "__devm_regmap_init_i2c" \
    "missing __devm_regmap_init_i2c dependency" || return 1
  assert_contains "$undef_syms" "regmap_read" \
    "missing regmap_read dependency" || return 1
  assert_contains "$undef_syms" "device_property_read_u32_array" \
    "missing device_property_read_u32_array dependency" || return 1
  assert_contains "$undef_syms" "_dev_info" \
    "missing _dev_info dependency" || return 1
  assert_contains "$undef_syms" "_dev_warn" \
    "missing _dev_warn dependency" || return 1
  assert_contains "$undef_syms" "dev_err_probe" \
    "missing dev_err_probe dependency" || return 1
  assert_contains "$undef_syms" "queue_delayed_work_on" \
    "missing queue_delayed_work_on dependency" || return 1
  assert_contains "$undef_syms" "cancel_delayed_work_sync" \
    "missing cancel_delayed_work_sync dependency" || return 1
  assert_contains "$undef_syms" "power_supply_changed" \
    "missing power_supply_changed dependency" || return 1
  assert_contains "$undef_syms" "__devm_add_action" \
    "missing __devm_add_action dependency"
}

test_max17048_c_mock_suite() {
  _max17048_run_c_case "all" "1"
}

test_max17048_pm_sleep_disabled() {
  _max17048_run_c_case "pm_suspend_resume" "0"
}
