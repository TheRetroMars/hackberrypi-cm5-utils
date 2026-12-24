#!/usr/bin/env bash
# Manual target bootfs integration tests for hackberrypicm5.dtbo against real CM5 DTBs.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TESTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TARGET_BOOTFS="${1:-/media/pi/bootfs}"

# shellcheck source=tests/lib/assertions.sh
source "${TESTS_DIR}/lib/assertions.sh"
# shellcheck source=tests/lib/test_harness.sh
source "${TESTS_DIR}/lib/test_harness.sh"

compile_real_dtbo() {
  local dtbo_out="$1"
  local dts_file="${REPO_ROOT}/src/dts/hackberrypicm5.dts"
  local dtc_out=""

  assert_file_exists "$dts_file" "standardized DTS file exists" || return 1
  remove_mock_cmd "dtc"
  if ! command -v dtc >/dev/null 2>&1; then
    fail_assertion "real system dtc command not found"
    return 1
  fi

  if ! dtc_out=$(dtc -@ -I dts -O dtb -o "$dtbo_out" "$dts_file" 2>&1); then
    fail_assertion "dtc compilation failed: ${dtc_out}"
    return 1
  fi
  assert_eq "" "$dtc_out" "dtc emits no warnings" || return 1
  return 0
}

test_target_bootfs_ready() {
  if [[ ! -d "$TARGET_BOOTFS" ]]; then
    fail_assertion "target bootfs not mounted: ${TARGET_BOOTFS}"
    return 1
  fi
  if [[ ! -f "${TARGET_BOOTFS}/bcm2712-rpi-cm5l-cm5io.dtb" ]] && [[ ! -f "${TARGET_BOOTFS}/bcm2712-rpi-cm5-cm5io.dtb" ]]; then
    fail_assertion "no CM5 base DTB found under ${TARGET_BOOTFS}"
    return 1
  fi
  return 0
}

test_target_fdtoverlay_all_cm5_dtbs() {
  local dtbo_out="${TEST_WORK_DIR}/hackberrypicm5.dtbo"
  local dtb_name
  local base_dtb
  local merged_dtb
  local fdtoverlay_out=""
  local checked=0

  compile_real_dtbo "$dtbo_out" || return 1
  remove_mock_cmd "fdtoverlay"
  if ! command -v fdtoverlay >/dev/null 2>&1; then
    fail_assertion "real system fdtoverlay command not found"
    return 1
  fi

  for dtb_name in \
    bcm2712-rpi-cm5l-cm5io.dtb \
    bcm2712-rpi-cm5-cm5io.dtb \
    bcm2712-rpi-cm5l-cm4io.dtb \
    bcm2712-rpi-cm5-cm4io.dtb; do
    base_dtb="${TARGET_BOOTFS}/${dtb_name}"
    if [[ ! -f "$base_dtb" ]]; then
      continue
    fi
    merged_dtb="${TEST_WORK_DIR}/merged_${dtb_name}"
    if ! fdtoverlay_out=$(fdtoverlay -i "$base_dtb" -o "$merged_dtb" "$dtbo_out" 2>&1); then
      fail_assertion "fdtoverlay failed for ${dtb_name}: ${fdtoverlay_out}"
      return 1
    fi
    assert_eq "" "$fdtoverlay_out" "fdtoverlay emits no warnings for ${dtb_name}" || return 1
    checked=$((checked + 1))
  done

  if [[ "$checked" -eq 0 ]]; then
    fail_assertion "no CM5 DTB checked in ${TARGET_BOOTFS}"
    return 1
  fi
  return 0
}

apply_dtmerge_step() {
  local base_dtb="$1"
  local out_dtb="$2"
  local overlay_path="$3"
  shift 3
  local step_out=""

  if ! step_out=$(dtmerge "$base_dtb" "$out_dtb" "$overlay_path" "$@" 2>&1); then
    fail_assertion "dtmerge failed for ${overlay_path##*/}: ${step_out}"
    return 1
  fi
  assert_eq "" "$step_out" "dtmerge emits no output for ${overlay_path##*/}" || return 1
  return 0
}

# Use Raspberry Pi dtmerge here because upstream vc4-kms-v3d-pi5.dtbo uses __dormant__/__overrides__ unsupported by fdtoverlay.
test_target_dtmerge_stacked_overlays() {
  local dtbo_out="${TEST_WORK_DIR}/hackberrypicm5.dtbo"
  local base_dtb="${TARGET_BOOTFS}/bcm2712-rpi-cm5l-cm5io.dtb"
  local cur_dtb
  local next_dtb
  local merged_dtb="${TEST_WORK_DIR}/merged_stacked.dtb"
  local before_warn="${TEST_WORK_DIR}/dtc_before_warn.txt"
  local after_warn="${TEST_WORK_DIR}/dtc_after_warn.txt"
  local decompiled_dts="${TEST_WORK_DIR}/merged_stacked.dts"
  local overlay_name
  local overlay_path
  local step=1
  local new_warnings=""
  local dts_content=""

  if [[ ! -f "$base_dtb" ]]; then
    base_dtb="${TARGET_BOOTFS}/bcm2712-rpi-cm5-cm5io.dtb"
  fi
  assert_file_exists "$base_dtb" "base CM5 DTB exists for stacked check" || return 1

  compile_real_dtbo "$dtbo_out" || return 1
  if ! command -v dtmerge >/dev/null 2>&1; then
    fail_assertion "real system dtmerge command not found"
    return 1
  fi

  cur_dtb="$base_dtb"
  for overlay_name in vc4-kms-v3d-pi5.dtbo nospi10.dtbo dwc2.dtbo; do
    overlay_path="${TARGET_BOOTFS}/overlays/${overlay_name}"
    if [[ ! -f "$overlay_path" ]]; then
      continue
    fi
    next_dtb="${TEST_WORK_DIR}/merged_step_${step}.dtb"
    if [[ "$overlay_name" == "dwc2.dtbo" ]]; then
      apply_dtmerge_step "$cur_dtb" "$next_dtb" "$overlay_path" "dr_mode=host" || return 1
    else
      apply_dtmerge_step "$cur_dtb" "$next_dtb" "$overlay_path" || return 1
    fi
    cur_dtb="$next_dtb"
    step=$((step + 1))
  done

  apply_dtmerge_step "$cur_dtb" "$merged_dtb" "$dtbo_out" || return 1

  # Diff warnings before vs after hackberrypicm5.dtbo so pre-existing upstream base-DTB warnings do not cause false failures.
  if ! dtc -I dtb -O dts -o /dev/null "$cur_dtb" 2>"$before_warn"; then
    fail_assertion "dtc decompile failed before hackberrypicm5 overlay"
    return 1
  fi
  if ! dtc -I dtb -O dts -o /dev/null "$merged_dtb" 2>"$after_warn"; then
    fail_assertion "dtc decompile failed after hackberrypicm5 overlay"
    return 1
  fi
  new_warnings=$(grep -Fxv -f "$before_warn" "$after_warn" || true)
  assert_eq "" "$new_warnings" "hackberrypicm5.dtbo introduces no new dtc warnings" || return 1

  if ! dtc -I dtb -O dts -o "$decompiled_dts" "$merged_dtb" 2>/dev/null; then
    fail_assertion "failed to decompile stacked DTB text output"
    return 1
  fi
  dts_content=$(cat "$decompiled_dts")
  assert_contains "$dts_content" "hackberrypi,max17048-battery" "stacked DTS includes fuel gauge" || return 1
  assert_contains "$dts_content" "edt,edt-ft5406" "stacked DTS includes touch controller" || return 1
  assert_contains "$dts_content" "panel-dpi" "stacked DTS includes DPI panel" || return 1
  assert_contains "$dts_content" "bias-pull-up" "stacked DTS includes GPIO27 pull-up" || return 1
  if [[ -f "${TARGET_BOOTFS}/overlays/dwc2.dtbo" ]]; then
    assert_contains "$dts_content" 'dr_mode = "host"' "stacked DTS retains dwc2 host mode" || return 1
  fi
  return 0
}

main() {
  run_test test_target_bootfs_ready
  run_test test_target_fdtoverlay_all_cm5_dtbs
  run_test test_target_dtmerge_stacked_overlays
  print_test_summary
}

main
