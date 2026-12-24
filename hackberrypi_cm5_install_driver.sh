#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Post-boot builder, installer, and loader for hackberrypi-max17048 on CM5.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
REPO_DIR="${SCRIPT_DIR}"
SRC_DIR="${REPO_DIR}/src/max17048"
DT_ROOT="/proc/device-tree"
MODULES_ROOT="/lib/modules"
SYS_ROOT="/sys"
PROC_MODULES="/proc/modules"
BACKUP_DIR="${REPO_DIR}/backup"
BUILD_TMPDIR=""

log_info() {
  printf '[INFO] %s\n' "$1" >&2
}

log_warn() {
  printf '[WARN] %s\n' "$1" >&2
}

cleanup_build_dir() {
  local rc=$?
  if [[ -n "$BUILD_TMPDIR" ]] && [[ -d "$BUILD_TMPDIR" ]]; then
    rm -rf -- "$BUILD_TMPDIR"
  fi
  return "$rc"
}

check_root_and_sources() {
  local src_c="${SRC_DIR}/hackberrypi-max17048.c"
  local src_mk="${SRC_DIR}/Makefile"

  if [[ "$(id -u)" -ne 0 ]]; then
    log_warn "Run as root: sudo bash hackberrypi_cm5_install_driver.sh"
    return 1
  fi
  if [[ ! -f "$src_c" ]] || [[ ! -f "$src_mk" ]]; then
    log_warn "Missing driver source or Makefile under ${SRC_DIR}"
    return 1
  fi
  return 0
}

check_platform_and_dt() {
  local compat_file="${DT_ROOT}/compatible"
  local compat_text=""

  if [[ ! -r "$compat_file" ]]; then
    log_warn "Cannot read ${compat_file}"
    return 1
  fi
  compat_text="$(tr '\0' '\n' <"$compat_file")"
  if ! grep -qxF "brcm,bcm2712" <<<"$compat_text" \
    || ! grep -qxF "raspberrypi,5-compute-module" <<<"$compat_text"; then
    log_warn "Unsupported platform; expected BCM2712 Raspberry Pi CM5"
    return 1
  fi

  if ! grep -rlZ "hackberrypi,max17048-battery" "$DT_ROOT" \
    >/dev/null 2>&1; then
    log_warn "hackberrypicm5.dtbo is not active; check config.txt and reboot"
    return 1
  fi
  return 0
}

check_toolchain() {
  local kver="$1"
  local kdir="${MODULES_ROOT}/${kver}/build"
  local cmd
  local missing=0

  if [[ ! -d "$kdir" ]]; then
    log_warn "Missing kernel headers: ${kdir}"
    missing=1
  fi
  for cmd in gcc make depmod modprobe rmmod install; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      log_warn "Missing required command: ${cmd}"
      missing=1
    fi
  done
  if [[ "$missing" -ne 0 ]]; then
    log_warn "Install: linux-headers-${kver} build-essential kmod"
    return 1
  fi
  return 0
}

find_module_files() {
  local dir="$1"
  local ext
  local path

  [[ -d "$dir" ]] || return 0
  for ext in ko ko.xz ko.zst; do
    path="${dir}/hackberrypi-max17048.${ext}"
    if [[ -e "$path" ]]; then
      printf '%s\n' "$path"
    fi
  done
}

check_existing_modules() {
  local kver="$1"
  local updates_dir="${MODULES_ROOT}/${kver}/updates"
  local extra_dir="${MODULES_ROOT}/${kver}/extra"
  local kernel_dir="${MODULES_ROOT}/${kver}/kernel/drivers/power/supply"
  local found
  local reply=""

  found="$(find_module_files "$updates_dir")"
  if [[ -n "$found" ]]; then
    log_warn "Existing module under updates/ may shadow extra/: ${found}"
  fi
  if [[ -d "$kernel_dir" ]]; then
    if [[ -n "$(find "$kernel_dir" -maxdepth 1 \
      -name 'max17040_battery.ko*' -print -quit)" ]]; then
      log_info "Stock max17040_battery exists; extra/ takes precedence"
    fi
  fi

  found="$(find_module_files "$extra_dir")"
  if [[ -n "$found" ]]; then
    printf 'Existing module(s) found:\n%s\n' "$found"
    printf 'Rebuild and overwrite? [y/N]: '
    if ! IFS= read -r reply; then
      log_info "Aborted (no input)"
      return 2
    fi
    if [[ "$reply" != "y" ]] && [[ "$reply" != "Y" ]]; then
      log_info "Aborted by user"
      return 2
    fi
    return 10
  fi
  return 0
}

build_module_in_tmpdir() {
  local kver="$1"
  local kdir="${MODULES_ROOT}/${kver}/build"

  BUILD_TMPDIR="$(mktemp -d)"
  cp -- "${SRC_DIR}/hackberrypi-max17048.c" "${SRC_DIR}/Makefile" \
    "$BUILD_TMPDIR/"
  make -C "$BUILD_TMPDIR" KDIR="$kdir" modules
  if [[ ! -f "${BUILD_TMPDIR}/hackberrypi-max17048.ko" ]]; then
    log_warn "Build completed but hackberrypi-max17048.ko not found"
    return 1
  fi
  return 0
}

backup_and_remove_old() {
  local extra_dir="$1"
  local ts
  local file
  local base
  local dest

  ts="$(date +%Y%m%d%H%M%S)"
  mkdir -p -- "$BACKUP_DIR"
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    base="$(basename "$file")"
    dest="${BACKUP_DIR}/${base}.${ts}.bak"
    cp -p -- "$file" "$dest"
    if [[ -n "${SUDO_USER:-}" ]]; then
      chown "${SUDO_USER}:${SUDO_USER}" "$BACKUP_DIR" "$dest" 2>/dev/null \
        || log_warn "Could not reset ownership on ${dest}"
    fi
    rm -f -- "$file"
  done < <(find_module_files "$extra_dir")
  return 0
}

install_module() {
  local kver="$1"
  local had_existing="$2"
  local extra_dir="${MODULES_ROOT}/${kver}/extra"
  local ko_src="${BUILD_TMPDIR}/hackberrypi-max17048.ko"
  local ko_dst="${extra_dir}/hackberrypi-max17048.ko"

  if [[ "$had_existing" -eq 1 ]]; then
    backup_and_remove_old "$extra_dir"
  fi
  install -D -m 0644 -o 0 -g 0 "$ko_src" "$ko_dst"
  depmod -a "$kver"
  return 0
}

is_module_loaded() {
  [[ -r "$PROC_MODULES" ]] || return 1
  grep -q '^hackberrypi_max17048 ' "$PROC_MODULES"
}

load_module() {
  local had_existing="$1"

  if is_module_loaded; then
    if [[ "$had_existing" -eq 1 ]]; then
      if ! rmmod hackberrypi_max17048; then
        log_warn "Module is in use; reboot to load the updated driver"
        return 0
      fi
      modprobe hackberrypi-max17048
    else
      log_info "hackberrypi_max17048 is already loaded"
    fi
  else
    modprobe hackberrypi-max17048
  fi
  return 0
}

verify_battery_sysfs() {
  local attempt
  local dev_dir
  local drv_link=""
  local drv_name=""
  local psy_dir="${SYS_ROOT}/class/power_supply/battery"
  local prop
  local val

  for attempt in 1 2 3 4 5; do
    for dev_dir in "${SYS_ROOT}/bus/i2c/devices/"*-0036; do
      if [[ -L "${dev_dir}/driver" ]]; then
        drv_link="$(readlink "${dev_dir}/driver")"
        drv_name="$(basename "$drv_link")"
        if [[ "$drv_name" == "max17048" ]] && [[ -d "$psy_dir" ]]; then
          log_info "Bound ${dev_dir} -> drivers/${drv_name}"
          for prop in status capacity voltage_now; do
            if [[ -r "${psy_dir}/${prop}" ]]; then
              val="$(cat "${psy_dir}/${prop}")"
              log_info "battery/${prop} = ${val}"
            fi
          done
          return 0
        fi
      fi
    done
    if [[ "$attempt" -lt 5 ]]; then
      sleep 1
    fi
  done

  log_warn "Battery sysfs node not ready; check dmesg for probe errors"
  return 1
}

main() {
  local kver
  local exist_rc=0
  local had_existing=0

  check_root_and_sources
  check_platform_and_dt
  kver="$(uname -r)"
  check_toolchain "$kver"

  check_existing_modules "$kver" || exist_rc=$?
  if [[ "$exist_rc" -eq 2 ]]; then
    return 0
  fi
  if [[ "$exist_rc" -eq 10 ]]; then
    had_existing=1
  elif [[ "$exist_rc" -ne 0 ]]; then
    return "$exist_rc"
  fi

  build_module_in_tmpdir "$kver"
  install_module "$kver" "$had_existing"
  load_module "$had_existing"
  verify_battery_sysfs
  return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  trap cleanup_build_dir EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  main "$@"
fi
