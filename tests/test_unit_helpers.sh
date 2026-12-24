#!/usr/bin/env bash
# Unit tests for hackberrypi_cm5_patch_pi_os.sh helper and step functions.

test_unit_parse_args_valid_and_invalid() {
  source_script_under_test || return 1

  DRY_RUN=0
  assert_exit_code 0 parse_args
  assert_eq "0" "$DRY_RUN" "no args keeps DRY_RUN=0"

  DRY_RUN=0
  assert_exit_code 0 parse_args --dry-run
  assert_eq "1" "$DRY_RUN" "--dry-run sets DRY_RUN=1"

  assert_exit_code 1 parse_args --dry-run --dry-run
  assert_exit_code 1 parse_args -y
  assert_exit_code 1 parse_args --force
  assert_exit_code 1 parse_args extra_arg
}

test_unit_require_commands_and_missing_dtc() {
  source_script_under_test || return 1

  assert_exit_code 0 require_commands findmnt lsblk dtc sync df mv

  hide_system_cmd dtc
  assert_exit_code 1 require_commands findmnt lsblk dtc
}

test_unit_normalize_findmnt_source_btrfs() {
  source_script_under_test || return 1

  local out
  out=$(normalize_findmnt_source "/dev/nvme0n1p2[/@]")
  assert_eq "/dev/nvme0n1p2" "$out" "strips btrfs subvolume suffix"

  out=$(normalize_findmnt_source "/dev/sda1")
  assert_eq "/dev/sda1" "$out" "keeps standard device path"

  assert_exit_code 1 normalize_findmnt_source ""
}

test_unit_resolve_top_pkname_single_and_multilevel() {
  source_script_under_test || return 1

  export MOCK_LSBLK_PKNAME_MAP="/dev/sda1=sda;/dev/cryptroot=dm-0;/dev/dm-0=nvme0n1p2;/dev/nvme0n1p2=nvme0n1"
  : >"$TEST_MOCK_LOG"

  local top
  top=$(resolve_top_pkname "/dev/sda1")
  assert_eq "sda" "$top" "single-level partition resolves to sda"

  top=$(resolve_top_pkname "/dev/cryptroot")
  assert_eq "nvme0n1" "$top" "multi-level stacked device resolves to nvme0n1"

  local mock_log
  mock_log=$(cat "$TEST_MOCK_LOG")
  assert_contains "$mock_log" "lsblk -dno PKNAME /dev/cryptroot" "first hop uses -dno with /dev/"
  assert_contains "$mock_log" "lsblk -dno PKNAME /dev/dm-0" "second hop normalizes /dev/dm-0"
  assert_contains "$mock_log" "lsblk -dno PKNAME /dev/nvme0n1p2" "third hop normalizes /dev/nvme0n1p2"
  assert_contains "$mock_log" "lsblk -dno PKNAME /dev/nvme0n1" "final hop queries /dev/nvme0n1"

  assert_exit_code 1 resolve_top_pkname ""
  assert_exit_code 1 resolve_top_pkname "sda1"
  assert_exit_code 1 resolve_top_pkname "/dev/nonexistent"

  export MOCK_LSBLK_PKNAME_MAP="/dev/selfloop=selfloop"
  assert_exit_code 1 resolve_top_pkname "/dev/selfloop"
}

test_unit_boot_disk_exclusions_variants() {
  source_script_under_test || return 1

  export MOCK_FINDMNT_ROOT_SRC="/dev/nvme0n1p2[/@]"
  export MOCK_FINDMNT_BOOTFW_PRESENT=1
  export MOCK_FINDMNT_BOOTFW_SRC="/dev/sda1"
  export MOCK_LSBLK_PKNAME_MAP="/dev/nvme0n1p2=nvme0n1;/dev/sda1=sda"

  BOOT_EXCLUDED_DISKS=()
  assert_exit_code 0 build_boot_disk_exclusions
  assert_exit_code 0 is_disk_excluded "nvme0n1"
  assert_exit_code 0 is_disk_excluded "sda"
  assert_exit_code 1 is_disk_excluded "sdb"

  export MOCK_FINDMNT_BOOTFW_PRESENT=0
  BOOT_EXCLUDED_DISKS=()
  assert_exit_code 0 build_boot_disk_exclusions
  assert_exit_code 0 is_disk_excluded "nvme0n1"
  assert_exit_code 1 is_disk_excluded "sda"

  export MOCK_FINDMNT_BOOTFW_PRESENT=1
  export MOCK_FINDMNT_BOOTFW_SRC="/dev/missing99"
  BOOT_EXCLUDED_DISKS=()
  assert_exit_code 1 build_boot_disk_exclusions
}

test_unit_discover_candidate_pairs_filters_and_multiparts() {
  source_script_under_test || return 1

  export MOCK_FINDMNT_ROOT_SRC="/dev/nvme0n1p2"
  export MOCK_FINDMNT_BOOTFW_PRESENT=1
  export MOCK_FINDMNT_BOOTFW_SRC="/dev/nvme0n1p1"
  export MOCK_LSBLK_PKNAME_MAP="/dev/nvme0n1p1=nvme0n1;/dev/nvme0n1p2=nvme0n1;/dev/sdb1=sdb;/dev/sdb2=sdb;/dev/sdc1=sdc;/dev/sdc2=sdc;/dev/sdc3=sdc"

  local scan_file="${TEST_WORK_DIR}/scan.txt"
  cat >"$scan_file" <<'EOF'
/ /dev/nvme0n1p2 ext4 rw,relatime
/boot/firmware /dev/nvme0n1p1 vfat rw,relatime
/proc proc proc rw,nosuid
/mnt/loop /dev/loop0p1 vfat rw
/mnt/boot /dev/sdb1 vfat rw,relatime
/mnt/boot_bind /dev/sdb1 vfat rw,relatime
/mnt/root /dev/sdb2 ext4 rw,relatime
/mnt/multi_vfat1 /dev/sdc1 vfat rw
/mnt/multi_vfat2 /dev/sdc2 vfat rw
/mnt/multi_ext4 /dev/sdc3 ext4 rw
EOF
  export MOCK_FINDMNT_SCAN_FILE="$scan_file"

  BOOT_EXCLUDED_DISKS=()
  CANDIDATE_PAIRS=()
  build_boot_disk_exclusions
  assert_exit_code 0 discover_candidate_pairs

  assert_eq "1" "${#CANDIDATE_PAIRS[@]}" "only sdb is valid single-pair candidate (sdc multi-vfat rejected)"
  assert_contains "${CANDIDATE_PAIRS[0]}" "/mnt/boot" "paired bootfs present"
  assert_contains "${CANDIDATE_PAIRS[0]}" "/mnt/root" "paired rootfs present"
}

test_unit_validate_target_safety_rejections() {
  source_script_under_test || return 1

  local bootfs="${TEST_WORK_DIR}/bootfs"
  local rootfs="${TEST_WORK_DIR}/rootfs"
  create_fake_bootfs "$bootfs"
  create_fake_rootfs "$rootfs"

  # shellcheck disable=SC2034
  BOOT_EXCLUDED_DISKS=("nvme0n1")
  export MOCK_LSBLK_PKNAME_MAP="/dev/sdb1=sdb;/dev/sdb2=sdb;/dev/sdc2=sdc;/dev/nvme0n1p1=nvme0n1;/dev/nvme0n1p2=nvme0n1"
  export MOCK_DF_AVAIL_KB=65536

  local map_file="${TEST_WORK_DIR}/target_map.txt"
  export MOCK_FINDMNT_TARGET_MAP_FILE="$map_file"

  cat >"$map_file" <<EOF
${bootfs}|/dev/sdb1 vfat rw,relatime
${rootfs}|/dev/sdb2 ext4 rw,relatime
EOF
  assert_exit_code 0 validate_target_safety "$bootfs" "$rootfs"

  # Cross-disk rejection
  cat >"$map_file" <<EOF
${bootfs}|/dev/sdb1 vfat rw,relatime
${rootfs}|/dev/sdc2 ext4 rw,relatime
EOF
  assert_exit_code 1 validate_target_safety "$bootfs" "$rootfs"

  # Boot disk match rejection
  cat >"$map_file" <<EOF
${bootfs}|/dev/nvme0n1p1 vfat rw,relatime
${rootfs}|/dev/nvme0n1p2 ext4 rw,relatime
EOF
  assert_exit_code 1 validate_target_safety "$bootfs" "$rootfs"

  # Read-only mount rejection
  cat >"$map_file" <<EOF
${bootfs}|/dev/sdb1 vfat ro,relatime
${rootfs}|/dev/sdb2 ext4 rw,relatime
EOF
  assert_exit_code 1 validate_target_safety "$bootfs" "$rootfs"

  # Low free space (< 4096 KiB) rejection
  cat >"$map_file" <<EOF
${bootfs}|/dev/sdb1 vfat rw,relatime
${rootfs}|/dev/sdb2 ext4 rw,relatime
EOF
  export MOCK_DF_AVAIL_KB=2048
  assert_exit_code 1 validate_target_safety "$bootfs" "$rootfs"
}

test_unit_validate_trixie_image_checks() {
  source_script_under_test || return 1

  local bootfs="${TEST_WORK_DIR}/bootfs_ok"
  local rootfs="${TEST_WORK_DIR}/rootfs_ok"
  create_fake_bootfs "$bootfs"
  create_fake_rootfs "$rootfs"
  assert_exit_code 0 validate_trixie_image "$bootfs" "$rootfs"

  # Non-L CM5 DTB variant also accepted
  local bootfs_nonl="${TEST_WORK_DIR}/bootfs_nonl"
  create_fake_bootfs "$bootfs_nonl" --cm5-nonl-dtb
  assert_exit_code 0 validate_trixie_image "$bootfs_nonl" "$rootfs"

  # Negative bootfs cases
  local b_bad_res="${TEST_WORK_DIR}/b_bad_res"
  create_fake_bootfs "$b_bad_res" --resized-only
  assert_exit_code 1 validate_trixie_image "$b_bad_res" "$rootfs"

  local b_no_dtb="${TEST_WORK_DIR}/b_no_dtb"
  create_fake_bootfs "$b_no_dtb" --no-dtb
  assert_exit_code 1 validate_trixie_image "$b_no_dtb" "$rootfs"

  # Negative rootfs cases
  local r_bookworm="${TEST_WORK_DIR}/r_bookworm"
  create_fake_rootfs "$r_bookworm" --codename bookworm
  assert_exit_code 1 validate_trixie_image "$bootfs" "$r_bookworm"

  local r_armhf="${TEST_WORK_DIR}/r_armhf"
  create_fake_rootfs "$r_armhf" --arch armhf
  assert_exit_code 1 validate_trixie_image "$bootfs" "$r_armhf"

  local r_ssh="${TEST_WORK_DIR}/r_ssh"
  create_fake_rootfs "$r_ssh" --with-ssh-key
  assert_exit_code 1 validate_trixie_image "$bootfs" "$r_ssh"

  local r_nomod="${TEST_WORK_DIR}/r_nomod"
  create_fake_rootfs "$r_nomod" --no-modules
  assert_exit_code 1 validate_trixie_image "$bootfs" "$r_nomod"
}

test_unit_transform_config_txt_rules() {
  source_script_under_test || return 1

  local bootfs="${TEST_WORK_DIR}/bootfs_cfg"
  create_fake_bootfs "$bootfs"
  local out_cfg="${TEST_WORK_DIR}/config.txt.new"

  assert_exit_code 0 transform_config_txt "${bootfs}/config.txt" "$out_cfg"

  local content
  content=$(cat "$out_cfg")
  assert_contains "$content" "# dtparam=i2c_arm=on" "i2c_arm commented"
  assert_contains "$content" "# dtparam=i2c1=on,baudrate=400000" "i2c1 with comma args commented"
  assert_contains "$content" "# dtparam=spi=on" "spi commented"
  assert_contains "$content" "# display_auto_detect=1" "display_auto_detect commented"
  assert_contains "$content" "auto_initramfs=1" "auto_initramfs preserved"
  assert_contains "$content" "dtoverlay=vc4-kms-v3d" "vc4-kms-v3d preserved"
  assert_not_contains "$content" $'\ndtoverlay=vc4-kms-dpi-hyperpixel4sq' "hyperpixel4sq disabled"
  assert_not_contains "$content" $'\ndtoverlay=hackberrypi\n' "hackberrypi disabled"
  assert_contains "$content" "dtoverlay=hackberrypicm5" "hackberrypicm5 added"

  # Verify [all] created at EOF if missing
  local bootfs_no_all="${TEST_WORK_DIR}/bootfs_no_all"
  create_fake_bootfs "$bootfs_no_all" --no-all-section
  local out_no_all="${TEST_WORK_DIR}/config_no_all.txt.new"
  assert_exit_code 0 transform_config_txt "${bootfs_no_all}/config.txt" "$out_no_all"
  local content_no_all
  content_no_all=$(cat "$out_no_all")
  assert_contains "$content_no_all" "[all]" "[all] created when missing"
  assert_contains "$content_no_all" "dtoverlay=hackberrypicm5" "overlay added under [all]"

  # Verify [ALL] with inline comment is recognized
  local cfg_comment="${TEST_WORK_DIR}/config_comment.txt"
  local out_comment="${TEST_WORK_DIR}/config_comment.txt.new"
  cat >"$cfg_comment" <<'EOF'
[ALL] # global comment
dtoverlay=vc4-kms-v3d
EOF
  assert_exit_code 0 transform_config_txt "$cfg_comment" "$out_comment"
  local content_comment
  content_comment=$(cat "$out_comment")
  assert_contains "$content_comment" $'[ALL] # global comment\ndtoverlay=vc4-kms-v3d\ndtoverlay=hackberrypicm5' "[ALL] with comment receives overlay"
  assert_not_contains "$content_comment" $'\n[all]\n' "duplicate lowercase [all] not appended"
}

test_unit_findmnt_space_mountpoint_unescape() {
  source_script_under_test || return 1

  local decoded
  decoded=$(unescape_findmnt_field '/mnt/my\x20boot\x5cdir')
  assert_eq '/mnt/my boot\dir' "$decoded" "unescapes hex space and backslash cleanly"

  local bootfs="${TEST_WORK_DIR}/my boot"
  local rootfs="${TEST_WORK_DIR}/my root"
  create_fake_bootfs "$bootfs"
  create_fake_rootfs "$rootfs"

  export MOCK_FINDMNT_ROOT_SRC="/dev/nvme0n1p2"
  export MOCK_FINDMNT_BOOTFW_PRESENT=0
  export MOCK_LSBLK_PKNAME_MAP="/dev/nvme0n1p2=nvme0n1;/dev/sdb1=sdb;/dev/sdb2=sdb;/dev/sdc1=sdc"
  export MOCK_DF_AVAIL_KB=65536

  local scan_file="${TEST_WORK_DIR}/scan_space.txt"
  cat >"$scan_file" <<EOF
/ /dev/nvme0n1p2 ext4 rw,relatime
${TEST_WORK_DIR}/my\x20boot /dev/sdb1 vfat rw,relatime
${TEST_WORK_DIR}/my\x20root /dev/sdb2 ext4 rw,relatime
${TEST_WORK_DIR}/bad|pipe /dev/sdc1 vfat rw,relatime
EOF
  export MOCK_FINDMNT_SCAN_FILE="$scan_file"

  # shellcheck disable=SC2034
  BOOT_EXCLUDED_DISKS=("nvme0n1")
  CANDIDATE_PAIRS=()
  assert_exit_code 0 discover_candidate_pairs
  assert_eq "1" "${#CANDIDATE_PAIRS[@]}" "space mountpoint paired cleanly and pipe mountpoint skipped"
  assert_contains "${CANDIDATE_PAIRS[0]}" "${bootfs}|${rootfs}" "decoded space paths stored in pair"

  local map_file="${TEST_WORK_DIR}/target_space_map.txt"
  cat >"$map_file" <<EOF
${bootfs}|/dev/sdb1 vfat rw,relatime
${rootfs}|/dev/sdb2 ext4 rw,relatime
EOF
  export MOCK_FINDMNT_TARGET_MAP_FILE="$map_file"
  assert_exit_code 0 validate_target_safety "$bootfs" "$rootfs"
}

run_check_prereq_for_repo() {
  local repo_dir="$1"
  local hide_cmd="${2:-}"
  (
    export SCRIPT_UNDER_TEST="${repo_dir}/hackberrypi_cm5_patch_pi_os.sh"
    source_script_under_test || exit 1
    if [[ -n "$hide_cmd" ]]; then
      hide_system_cmd "$hide_cmd"
    fi
    check_prerequisites
  )
}

test_unit_check_prerequisites_dts_and_cmds() {
  local repo_ok="${TEST_WORK_DIR}/repo_ok"
  local repo_nodts="${TEST_WORK_DIR}/repo_nodts"

  create_fake_repo "$repo_ok"
  create_fake_repo "$repo_nodts" --no-dts

  assert_exit_code 0 run_check_prereq_for_repo "$repo_ok"
  assert_exit_code 1 run_check_prereq_for_repo "$repo_nodts"
  assert_exit_code 1 run_check_prereq_for_repo "$repo_ok" "dtc"
}
