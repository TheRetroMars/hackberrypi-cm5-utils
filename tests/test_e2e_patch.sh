#!/usr/bin/env bash
# Mocked end-to-end tests for hackberrypi_cm5_patch_pi_os.sh.

setup_e2e_scenario() {
  local bootfs_dir="$1"
  local rootfs_dir="$2"

  export MOCK_FINDMNT_ROOT_SRC="/dev/nvme0n1p2"
  export MOCK_FINDMNT_BOOTFW_PRESENT=1
  export MOCK_FINDMNT_BOOTFW_SRC="/dev/nvme0n1p1"
  export MOCK_LSBLK_PKNAME_MAP="/dev/nvme0n1p1=nvme0n1;/dev/nvme0n1p2=nvme0n1;/dev/sdb1=sdb;/dev/sdb2=sdb"
  export MOCK_LSBLK_LABEL_MAP="/dev/sdb1=bootfs;/dev/sdb2=rootfs"
  export MOCK_DF_AVAIL_KB=65536

  local scan_file="${TEST_WORK_DIR}/e2e_scan.txt"
  cat >"$scan_file" <<EOF
/ /dev/nvme0n1p2 ext4 rw,relatime
/boot/firmware /dev/nvme0n1p1 vfat rw,relatime
${bootfs_dir} /dev/sdb1 vfat rw,relatime
${rootfs_dir} /dev/sdb2 ext4 rw,relatime
EOF
  export MOCK_FINDMNT_SCAN_FILE="$scan_file"

  local map_file="${TEST_WORK_DIR}/e2e_target_map.txt"
  cat >"$map_file" <<EOF
${bootfs_dir}|/dev/sdb1 vfat rw,relatime
${rootfs_dir}|/dev/sdb2 ext4 rw,relatime
EOF
  export MOCK_FINDMNT_TARGET_MAP_FILE="$map_file"
}

test_e2e_dry_run_no_write() {
  local repo="${TEST_WORK_DIR}/repo"
  local bootfs="${TEST_WORK_DIR}/bootfs"
  local rootfs="${TEST_WORK_DIR}/rootfs"

  create_fake_repo "$repo"
  create_fake_bootfs "$bootfs"
  create_fake_rootfs "$rootfs"
  assert_file_exists "${repo}/hackberrypi_cm5_patch_pi_os.sh" "script under test must exist" || return 1

  setup_e2e_scenario "$bootfs" "$rootfs"

  local before_sha
  before_sha=$(sha256sum "${bootfs}/config.txt")

  local output
  output=$(printf '1\n' | bash "${repo}/hackberrypi_cm5_patch_pi_os.sh" --dry-run 2>&1)
  local rc=$?

  assert_eq "0" "$rc" "--dry-run exits 0"
  assert_contains "$output" "config.txt" "preview mentions config.txt"
  assert_contains "$output" "backup" "preview mentions backup dir"

  local after_sha
  after_sha=$(sha256sum "${bootfs}/config.txt")
  assert_eq "$before_sha" "$after_sha" "--dry-run does not modify config.txt"
  assert_file_not_exists "${bootfs}/overlays/hackberrypicm5.dtbo" "--dry-run does not create dtbo"
  assert_file_not_exists "${repo}/backup" "--dry-run does not create backup directory"
}

test_e2e_interactive_abort_on_non_yes() {
  local repo="${TEST_WORK_DIR}/repo"
  local bootfs="${TEST_WORK_DIR}/bootfs"
  local rootfs="${TEST_WORK_DIR}/rootfs"

  create_fake_repo "$repo"
  create_fake_bootfs "$bootfs"
  create_fake_rootfs "$rootfs"
  assert_file_exists "${repo}/hackberrypi_cm5_patch_pi_os.sh" "script under test must exist" || return 1

  setup_e2e_scenario "$bootfs" "$rootfs"

  local before_sha
  before_sha=$(sha256sum "${bootfs}/config.txt")

  local rc=0
  printf '1\nn\n' | bash "${repo}/hackberrypi_cm5_patch_pi_os.sh" >/dev/null 2>&1 || rc=$?

  if [[ "$rc" -eq 0 ]]; then
    fail_assertion "expected non-zero exit on interactive abort"
  fi

  local after_sha
  after_sha=$(sha256sum "${bootfs}/config.txt")
  assert_eq "$before_sha" "$after_sha" "abort leaves config.txt untouched"
  assert_file_not_exists "${bootfs}/overlays/hackberrypicm5.dtbo" "abort does not create dtbo"
}

test_e2e_normal_write_backup_and_reminder() {
  local repo="${TEST_WORK_DIR}/repo"
  local bootfs="${TEST_WORK_DIR}/bootfs"
  local rootfs="${TEST_WORK_DIR}/rootfs"

  create_fake_repo "$repo"
  create_fake_bootfs "$bootfs" --with-existing-dtbo
  create_fake_rootfs "$rootfs"
  assert_file_exists "${repo}/hackberrypi_cm5_patch_pi_os.sh" "script under test must exist" || return 1

  setup_e2e_scenario "$bootfs" "$rootfs"

  local orig_cfg_sha
  orig_cfg_sha=$(sha256sum "${bootfs}/config.txt")

  local output
  output=$(printf '1\ny\n' | bash "${repo}/hackberrypi_cm5_patch_pi_os.sh" 2>&1)
  local rc=$?

  assert_eq "0" "$rc" "normal write exits 0"
  assert_contains "$output" "hackberrypi_cm5_install_driver.sh" "Step 8 reminder printed"

  local new_cfg
  new_cfg=$(cat "${bootfs}/config.txt")
  assert_contains "$new_cfg" "dtoverlay=hackberrypicm5" "config.txt updated"

  local new_dtbo
  new_dtbo=$(cat "${bootfs}/overlays/hackberrypicm5.dtbo")
  assert_contains "$new_dtbo" "MOCK_DTBO_BINARY_PAYLOAD" "dtbo written"

  local mock_log
  mock_log=$(cat "$TEST_MOCK_LOG")
  assert_contains "$mock_log" "sync" "sync called"
  assert_not_contains "$mock_log" "-o /dev/null" "fdtoverlay does not write to /dev/null"

  local backup_cfg
  backup_cfg=$(find "${repo}/backup" -name "config.txt" | head -n 1)
  assert_file_exists "$backup_cfg" "centralized backup of config.txt created"
  local backup_sha
  backup_sha=$(sha256sum "$backup_cfg")
  assert_eq "${orig_cfg_sha%% *}" "${backup_sha%% *}" "backup config.txt matches original"

  local backup_dtbo
  backup_dtbo=$(find "${repo}/backup" -name "hackberrypicm5.dtbo" | head -n 1)
  assert_file_exists "$backup_dtbo" "existing dtbo backed up"
}

test_e2e_mid_write_trap_rollback() {
  local repo="${TEST_WORK_DIR}/repo"
  local bootfs="${TEST_WORK_DIR}/bootfs"
  local rootfs="${TEST_WORK_DIR}/rootfs"

  create_fake_repo "$repo"
  create_fake_bootfs "$bootfs"
  create_fake_rootfs "$rootfs"
  assert_file_exists "${repo}/hackberrypi_cm5_patch_pi_os.sh" "script under test must exist" || return 1

  setup_e2e_scenario "$bootfs" "$rootfs"
  export MOCK_MV_FAIL_PATTERN="hackberrypicm5.dtbo"

  local orig_cfg_sha
  orig_cfg_sha=$(sha256sum "${bootfs}/config.txt")

  local rc=0
  printf '1\nyes\n' | bash "${repo}/hackberrypi_cm5_patch_pi_os.sh" >/dev/null 2>&1 || rc=$?

  if [[ "$rc" -eq 0 ]]; then
    fail_assertion "expected non-zero exit on mid-write mv failure"
  fi

  local after_cfg_sha
  after_cfg_sha=$(sha256sum "${bootfs}/config.txt")
  assert_eq "$orig_cfg_sha" "$after_cfg_sha" "trap restored config.txt to original content"
  assert_file_not_exists "${bootfs}/overlays/hackberrypicm5.dtbo" "trap removed partial dtbo"
}
