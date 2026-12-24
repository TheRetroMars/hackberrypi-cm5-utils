#!/usr/bin/env bash
# Isolated unit and flow tests for hackberrypi_cm5_install_driver.sh.

INSTALL_SCRIPT="${REPO_DIR}/hackberrypi_cm5_install_driver.sh"

_install_setup_fake_env() {
  local root="$TEST_WORK_DIR/fake"
  local kver="6.18.65+rpt-rpi-2712"

  mkdir -p \
    "${root}/repo/src/max17048" \
    "${root}/dt/i2c-gpio/battery@36" \
    "${root}/modules/${kver}/build" \
    "${root}/modules/${kver}/extra" \
    "${root}/modules/${kver}/kernel/drivers/power/supply" \
    "${root}/sys/bus/i2c/devices/13-0036" \
    "${root}/sys/class/power_supply/battery"

  printf '/* driver */\n' >"${root}/repo/src/max17048/hackberrypi-max17048.c"
  printf 'obj-m += hackberrypi-max17048.o\n' \
    >"${root}/repo/src/max17048/Makefile"
  printf 'brcm,bcm2712\0raspberrypi,5-compute-module\0' \
    >"${root}/dt/compatible"
  printf 'hackberrypi,max17048-battery\0' \
    >"${root}/dt/i2c-gpio/battery@36/compatible"
  : >"${root}/modules/${kver}/kernel/drivers/power/supply/max17040_battery.ko.xz"
  : >"${root}/proc_modules"

  ln -s "../../../../../bus/i2c/drivers/max17048" \
    "${root}/sys/bus/i2c/devices/13-0036/driver"
  printf 'Full\n' >"${root}/sys/class/power_supply/battery/status"
  printf '100\n' >"${root}/sys/class/power_supply/battery/capacity"
  printf '4200000\n' >"${root}/sys/class/power_supply/battery/voltage_now"

  cat >"${TEST_MOCK_BIN}/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then
  printf '%s\n' "${MOCK_UID:-0}"
  exit 0
fi
command id "$@"
EOF
  cat >"${TEST_MOCK_BIN}/uname" <<'EOF'
#!/usr/bin/env bash
printf '6.18.65+rpt-rpi-2712\n'
EOF
  cat >"${TEST_MOCK_BIN}/make" <<'EOF'
#!/usr/bin/env bash
printf 'make %s\n' "$*" >>"$TEST_MOCK_LOG"
dir=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-C" ]]; then
    dir="$2"
    shift 2
  else
    shift
  fi
done
if [[ -n "$dir" ]]; then
  printf 'fake-ko' >"${dir}/hackberrypi-max17048.ko"
fi
EOF
  cat >"${TEST_MOCK_BIN}/install" <<'EOF'
#!/usr/bin/env bash
printf 'install %s\n' "$*" >>"$TEST_MOCK_LOG"
src="${*: -2:1}"
dst="${*: -1}"
mkdir -p "$(dirname "$dst")"
cp "$src" "$dst"
EOF
  cat >"${TEST_MOCK_BIN}/depmod" <<'EOF'
#!/usr/bin/env bash
printf 'depmod %s\n' "$*" >>"$TEST_MOCK_LOG"
EOF
  cat >"${TEST_MOCK_BIN}/modprobe" <<'EOF'
#!/usr/bin/env bash
printf 'modprobe %s\n' "$*" >>"$TEST_MOCK_LOG"
EOF
  cat >"${TEST_MOCK_BIN}/rmmod" <<'EOF'
#!/usr/bin/env bash
printf 'rmmod %s\n' "$*" >>"$TEST_MOCK_LOG"
exit "${MOCK_RMMOD_RC:-0}"
EOF
  cat >"${TEST_MOCK_BIN}/chown" <<'EOF'
#!/usr/bin/env bash
printf 'chown %s\n' "$*" >>"$TEST_MOCK_LOG"
EOF
  cat >"${TEST_MOCK_BIN}/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "${TEST_MOCK_BIN}/"*

  export SCRIPT_UNDER_TEST="$INSTALL_SCRIPT"
  source_script_under_test || return 1
  REPO_DIR="${root}/repo"
  export SRC_DIR="${REPO_DIR}/src/max17048"
  DT_ROOT="${root}/dt"
  MODULES_ROOT="${root}/modules"
  SYS_ROOT="${root}/sys"
  PROC_MODULES="${root}/proc_modules"
  BACKUP_DIR="${root}/repo/backup"
  export MOCK_UID=0
}

test_install_driver_rejects_non_root() {
  _install_setup_fake_env || return 1
  export MOCK_UID=1000
  assert_exit_code 1 check_root_and_sources
}

test_install_driver_rejects_missing_dt() {
  _install_setup_fake_env || return 1
  rm -rf "${DT_ROOT}/i2c-gpio"
  assert_exit_code 1 check_platform_and_dt
}

test_install_driver_rejects_wrong_platform() {
  _install_setup_fake_env || return 1
  printf 'brcm,bcm2711\0raspberrypi,4-model-b\0' >"${DT_ROOT}/compatible"
  assert_exit_code 1 check_platform_and_dt
}

test_install_driver_rejects_missing_headers() {
  _install_setup_fake_env || return 1
  rm -rf "${MODULES_ROOT}/6.18.65+rpt-rpi-2712/build"
  assert_exit_code 1 check_toolchain "6.18.65+rpt-rpi-2712"
}

test_install_driver_fresh_install_flow() {
  local log
  local kver="6.18.65+rpt-rpi-2712"

  _install_setup_fake_env || return 1
  main || return 1
  log="$(cat "$TEST_MOCK_LOG")"

  assert_file_exists "${MODULES_ROOT}/${kver}/extra/hackberrypi-max17048.ko" \
    "module not installed" || return 1
  assert_contains "$log" "depmod -a ${kver}" "missing depmod" || return 1
  assert_contains "$log" "modprobe hackberrypi-max17048" \
    "missing modprobe" || return 1
  if [[ -n "$BUILD_TMPDIR" ]] && [[ -d "$BUILD_TMPDIR" ]]; then
    cleanup_build_dir
    assert_file_not_exists "$BUILD_TMPDIR" "build tmpdir leaked" || return 1
  fi
}

test_install_driver_overwrite_abort() {
  local kver="6.18.65+rpt-rpi-2712"
  local rc=0

  _install_setup_fake_env || return 1
  printf 'old-ko' >"${MODULES_ROOT}/${kver}/extra/hackberrypi-max17048.ko"
  printf 'n\n' | check_existing_modules "$kver" || rc=$?
  assert_eq "2" "$rc" "expected abort code 2"
}

test_install_driver_overwrite_backups_and_reloads() {
  local kver="6.18.65+rpt-rpi-2712"
  local log
  local bak_count

  _install_setup_fake_env || return 1
  printf 'old-xz' >"${MODULES_ROOT}/${kver}/extra/hackberrypi-max17048.ko.xz"
  printf 'hackberrypi_max17048 49152 0 - Live 0x0\n' >"$PROC_MODULES"
  export SUDO_USER="marslin"

  printf 'y\n' | main || return 1
  log="$(cat "$TEST_MOCK_LOG")"
  bak_count="$(find "$BACKUP_DIR" -name 'hackberrypi-max17048.ko.xz.*.bak' \
    | wc -l)"

  assert_eq "1" "$bak_count" "expected backup file" || return 1
  assert_file_not_exists \
    "${MODULES_ROOT}/${kver}/extra/hackberrypi-max17048.ko.xz" \
    "stale compressed module not removed" || return 1
  assert_file_exists "${MODULES_ROOT}/${kver}/extra/hackberrypi-max17048.ko" \
    "new module not installed" || return 1
  assert_contains "$log" "chown marslin:marslin" \
    "missing backup chown" || return 1
  assert_contains "$log" "rmmod hackberrypi_max17048" \
    "missing rmmod" || return 1
  assert_contains "$log" "modprobe hackberrypi-max17048" \
    "missing reload modprobe" || return 1
}

test_install_driver_verify_sysfs_fails_when_unbound() {
  _install_setup_fake_env || return 1
  rm -f "${SYS_ROOT}/bus/i2c/devices/13-0036/driver"
  assert_exit_code 1 verify_battery_sysfs
}
