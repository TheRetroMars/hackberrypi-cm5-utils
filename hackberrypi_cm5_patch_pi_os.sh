#!/usr/bin/env bash
# Offline pre-boot patcher for Raspberry Pi OS Trixie on HackberryPi CM5.

SCRIPT_DIR=""
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
readonly REPO_DIR="$SCRIPT_DIR"
readonly DTS_PATH="${REPO_DIR}/src/dts/hackberrypicm5.dts"
readonly MIN_BOOTFS_FREE_KB=4096
readonly MAX_PKNAME_DEPTH=16

DRY_RUN=0
TMP_DIR=""
BACKUP_DIR=""
WRITE_STARTED=0
WRITE_COMMITTED=0
TARGET_DISK=""
TARGET_BOOTFS=""
TARGET_ROOTFS=""

BOOT_EXCLUDED_DISKS=()
CANDIDATE_PAIRS=()
CREATED_FILES=()
STAGING_FILES=()
BACKUP_RESTORE_SRCS=()
BACKUP_RESTORE_DSTS=()

log_info() {
  local message="$1"
  printf '[INFO] %s\n' "$message" >&2
  return 0
}

log_warn() {
  local message="$1"
  printf '[WARN] %s\n' "$message" >&2
  return 0
}

unescape_findmnt_field() {
  local raw="$1"
  local out=""
  local prefix=""
  local hex=""
  local decoded=""

  while [[ "$raw" == *\\x* ]]; do
    prefix="${raw%%\\x*}"
    out+="$prefix"
    raw="${raw#"$prefix"\\x}"
    if [[ "${#raw}" -ge 2 ]] && [[ "${raw:0:2}" =~ ^[0-9a-fA-F]{2}$ ]]; then
      hex="${raw:0:2}"
      printf -v decoded '%b' "\\x${hex}"
      out+="$decoded"
      raw="${raw:2}"
    else
      out+="\\x"
    fi
  done
  out+="$raw"
  printf '%s\n' "$out"
  return 0
}

require_commands() {
  local cmd
  local cmd_path
  for cmd in "$@"; do
    cmd_path=""
    if ! cmd_path=$(command -v "$cmd" 2>/dev/null); then
      log_warn "Required command not found: ${cmd}"
      return 1
    fi
    if [[ -z "$cmd_path" ]] || [[ ! -x "$cmd_path" ]]; then
      log_warn "Command is not executable: ${cmd}"
      return 1
    fi
  done
  return 0
}

normalize_findmnt_source() {
  local source_str="$1"
  if [[ -z "$source_str" ]]; then
    return 1
  fi
  printf '%s\n' "${source_str%%\[*\]}"
  return 0
}

strip_dev_prefix() {
  local dev_name="$1"
  printf '%s\n' "${dev_name#/dev/}"
  return 0
}

resolve_top_pkname() {
  local dev_path="$1"
  local cur
  local parent
  local depth=0

  if [[ -z "$dev_path" ]]; then
    return 1
  fi

  cur="$dev_path"
  while ((depth < MAX_PKNAME_DEPTH)); do
    parent=""
    if ! parent=$(lsblk -dno PKNAME "$cur" 2>/dev/null); then
      return 1
    fi
    if [[ "$parent" == *$'\n'* ]]; then
      log_warn "Device ${cur} returned multiple parents; aborting"
      return 1
    fi
    parent="${parent#"${parent%%[![:space:]]*}"}"
    parent="${parent%"${parent##*[![:space:]]}"}"
    if [[ -z "$parent" ]]; then
      strip_dev_prefix "$cur"
      return 0
    fi
    parent="/dev/${parent#/dev/}"
    if [[ "$parent" == "$cur" ]]; then
      log_warn "Device ${cur} returned self-loop parent; aborting"
      return 1
    fi
    cur="$parent"
    depth=$((depth + 1))
  done

  log_warn "PKNAME depth exceeded ${MAX_PKNAME_DEPTH} for ${dev_path}"
  return 1
}

get_mount_info() {
  local mount_path="$1"
  local flag="${2:--T}"
  local raw_line
  local raw_src
  local fstype
  local options
  local norm_src

  if ! raw_line=$(
    findmnt -no SOURCE,FSTYPE,OPTIONS "$flag" "$mount_path" 2>/dev/null
  ); then
    return 1
  fi
  if [[ -z "$raw_line" ]]; then
    return 1
  fi

  read -r raw_src fstype options <<<"$raw_line"
  if ! norm_src=$(normalize_findmnt_source "$raw_src"); then
    return 1
  fi

  printf '%s|%s|%s\n' "$norm_src" "$fstype" "$options"
  return 0
}

check_rw_mount_and_fstype() {
  local mount_path="$1"
  local expected_fstype="$2"
  local info
  local fstype
  local options
  local opt
  local has_rw=0
  local has_ro=0
  local IFS

  if ! info=$(get_mount_info "$mount_path" -T); then
    log_warn "Failed to read mount info: ${mount_path}"
    return 1
  fi

  IFS='|' read -r _ fstype options <<<"$info"
  if [[ "$fstype" != "$expected_fstype" ]]; then
    log_warn "Filesystem mismatch (${mount_path}):" \
      "expected ${expected_fstype}, got ${fstype}"
    return 1
  fi

  IFS=','
  for opt in $options; do
    if [[ "$opt" == "rw" ]]; then
      has_rw=1
    elif [[ "$opt" == "ro" ]]; then
      has_ro=1
    fi
  done

  if [[ "$has_rw" -ne 1 ]] || [[ "$has_ro" -eq 1 ]]; then
    log_warn "Mount is not rw (${mount_path}): ${options}"
    return 1
  fi
  return 0
}

require_file_contains() {
  local file_path="$1"
  local pattern="$2"
  local grep_flags="${3:--qE}"

  if [[ ! -r "$file_path" ]]; then
    return 1
  fi
  if ! grep "$grep_flags" -- "$pattern" "$file_path"; then
    return 1
  fi
  return 0
}

find_first_existing_file() {
  local candidate
  for candidate in "$@"; do
    if [[ -e "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

list_candidate_mounts() {
  local scan_output
  local line
  local target
  local raw_src
  local fstype
  local options
  local norm_src
  local seen_sources=""

  if ! scan_output=$(
    findmnt -rno TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null
  ); then
    return 1
  fi

  while IFS= read -r line; do
    if [[ -z "$line" ]]; then
      continue
    fi
    read -r target raw_src fstype options <<<"$line"
    target=$(unescape_findmnt_field "$target")
    if [[ "$target" == *$'\n'* ]] || [[ "$target" == *"|"* ]]; then
      log_warn "Skipping mount path with unsupported characters"
      continue
    fi
    if [[ "$fstype" != "vfat" ]] && [[ "$fstype" != "ext4" ]]; then
      continue
    fi
    if [[ "$target" == "/" ]] || [[ "$target" == "/boot/firmware" ]]; then
      continue
    fi
    if ! norm_src=$(normalize_findmnt_source "$raw_src"); then
      continue
    fi
    if [[ "$norm_src" == /dev/loop* ]]; then
      continue
    fi
    if [[ "$seen_sources" == *"|${norm_src}|"* ]]; then
      continue
    fi
    seen_sources="${seen_sources}|${norm_src}|"
    printf '%s|%s|%s|%s\n' "$target" "$norm_src" "$fstype" "$options"
  done <<<"$scan_output"
  return 0
}

check_dpkg_base_files_arm64() {
  local status_file="$1"
  if [[ ! -r "$status_file" ]]; then
    return 1
  fi
  awk '
    BEGIN { RS = ""; FS = "\n"; found = 0 }
    {
      is_base = 0
      is_arm64 = 0
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^Package:[[:space:]]*base-files[[:space:]]*$/) {
          is_base = 1
        }
        if ($i ~ /^Architecture:[[:space:]]*arm64[[:space:]]*$/) {
          is_arm64 = 1
        }
      }
      if (is_base && is_arm64) {
        found = 1
        exit 0
      }
    }
    END { exit (found ? 0 : 1) }
  ' "$status_file"
}

transform_config_txt() {
  local input_config="$1"
  local output_config="$2"

  if [[ ! -r "$input_config" ]]; then
    return 1
  fi

  awk '
    BEGIN {
      in_all = 0
      saw_all = 0
      emitted_overlay = 0
    }
    {
      line = $0
      sub(/\r$/, "", line)

      if (line ~ /^[[:space:]]*\[[^][]+\][[:space:]]*(#.*)?$/) {
        if (in_all == 1 && emitted_overlay == 0) {
          print "dtoverlay=hackberrypicm5"
          emitted_overlay = 1
        }
        sec = line
        sub(/^[[:space:]]*\[/, "", sec)
        sub(/\][[:space:]]*(#.*)?$/, "", sec)
        sec = tolower(sec)
        if (sec == "all") {
          in_all = 1
          saw_all = 1
        } else {
          in_all = 0
        }
        print line
        next
      }

      if (line ~ /^[[:space:]]*#/) {
        print line
        next
      }

      trimmed = line
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", trimmed)

      if (trimmed ~ /^dtparam=i2c_arm=on([,[:space:]]|$)/ ||
          trimmed ~ /^dtparam=i2c1=on([,[:space:]]|$)/ ||
          trimmed ~ /^dtparam=spi=on([,[:space:]]|$)/ ||
          trimmed ~ /^display_auto_detect=1([[:space:]]|$)/ ||
          trimmed ~ /^dtoverlay=vc4-kms-dpi-hyperpixel4sq([,=[:space:]]|$)/ ||
          trimmed ~ /^dtoverlay=hackberrypi([,=[:space:]]|$)/) {
        print "# " line
        next
      }

      if (trimmed ~ /^dtoverlay=hackberrypicm5([,=[:space:]]|$)/) {
        if (in_all == 1 && emitted_overlay == 0) {
          print "dtoverlay=hackberrypicm5"
          emitted_overlay = 1
        }
        next
      }

      print line
    }
    END {
      if (saw_all == 0) {
        print ""
        print "[all]"
        print "dtoverlay=hackberrypicm5"
      } else if (emitted_overlay == 0) {
        print "dtoverlay=hackberrypicm5"
      }
    }
  ' "$input_config" >"$output_config"
}

cleanup_and_rollback() {
  local exit_code=$?
  local idx
  local staging_file
  local created_file
  local backup_src
  local restore_dst

  set +e

  for staging_file in "${STAGING_FILES[@]}"; do
    if [[ -n "$staging_file" ]] && [[ -e "$staging_file" ]]; then
      rm -f -- "$staging_file" 2>/dev/null || true
    fi
  done

  if [[ "$WRITE_STARTED" -eq 1 ]] && [[ "$WRITE_COMMITTED" -eq 0 ]]; then
    log_warn "Write failed mid-way; rolling back changes"
    for created_file in "${CREATED_FILES[@]}"; do
      if [[ -n "$created_file" ]] && [[ -e "$created_file" ]]; then
        rm -f -- "$created_file" 2>/dev/null || true
      fi
    done

    for idx in "${!BACKUP_RESTORE_SRCS[@]}"; do
      backup_src="${BACKUP_RESTORE_SRCS[$idx]}"
      restore_dst="${BACKUP_RESTORE_DSTS[$idx]}"
      if ! cp --no-preserve=mode,ownership -f -- \
        "$backup_src" "$restore_dst" 2>/dev/null; then
        log_warn "Failed to restore ${restore_dst};" \
          "backup kept at ${backup_src}"
      fi
    done
  fi

  if [[ -n "$TMP_DIR" ]] && [[ -d "$TMP_DIR" ]]; then
    rm -rf -- "$TMP_DIR" 2>/dev/null || true
  fi

  exit "$exit_code"
}

setup_traps() {
  trap cleanup_and_rollback EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  return 0
}

verify_copied_sha256() {
  local src_file="$1"
  local dst_file="$2"
  local stage_label="${3:-write}"
  local src_sha
  local dst_sha

  if [[ ! -s "$dst_file" ]]; then
    log_warn "${stage_label} target file missing or empty: ${dst_file}"
    return 1
  fi
  if ! src_sha=$(sha256sum "$src_file"); then
    log_warn "Failed to compute source SHA256: ${src_file}"
    return 1
  fi
  if ! dst_sha=$(sha256sum "$dst_file"); then
    log_warn "Failed to compute ${stage_label} SHA256: ${dst_file}"
    return 1
  fi

  src_sha="${src_sha%% *}"
  dst_sha="${dst_sha%% *}"
  if [[ "$src_sha" != "$dst_sha" ]]; then
    log_warn "SHA256 mismatch after ${stage_label}" \
      "(${dst_file}): expected ${src_sha}, actual ${dst_sha}"
    return 1
  fi

  log_info "SHA256 verified (${stage_label}): ${dst_file} -> ${dst_sha}"
  return 0
}

backup_file() {
  local target_path="$1"
  local backup_rel_name="$2"
  local backup_path="${BACKUP_DIR}/${backup_rel_name}"
  local backup_parent

  backup_parent=$(dirname "$backup_path")
  if ! mkdir -p "$backup_parent"; then
    return 1
  fi
  if ! cp --no-preserve=mode,ownership -f -- "$target_path" "$backup_path"; then
    return 1
  fi
  if ! verify_copied_sha256 "$target_path" "$backup_path" "backup"; then
    return 1
  fi

  BACKUP_RESTORE_SRCS+=("$backup_path")
  BACKUP_RESTORE_DSTS+=("$target_path")
  return 0
}

atomic_write_vfat() {
  local src_file="$1"
  local dst_file="$2"
  local dst_dir
  local dst_base
  local tmp_target

  dst_dir=$(dirname "$dst_file")
  dst_base=$(basename "$dst_file")
  tmp_target="${dst_dir}/.${dst_base}.tmp.$$"

  if [[ ! -d "$dst_dir" ]]; then
    return 1
  fi

  STAGING_FILES+=("$tmp_target")
  if ! cp --no-preserve=mode,ownership -f -- "$src_file" "$tmp_target"; then
    return 1
  fi
  if [[ ! -s "$tmp_target" ]]; then
    return 1
  fi

  if [[ ! -e "$dst_file" ]]; then
    CREATED_FILES+=("$dst_file")
  fi

  if ! mv -f -- "$tmp_target" "$dst_file"; then
    return 1
  fi
  return 0
}

parse_args() {
  DRY_RUN=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run)
        if [[ "$DRY_RUN" -eq 1 ]]; then
          log_warn "Duplicate option: --dry-run can only be passed once"
          return 1
        fi
        DRY_RUN=1
        ;;
      *)
        log_warn "Unknown argument: ${1} (only --dry-run is supported)"
        return 1
        ;;
    esac
    shift
  done
  return 0
}

check_prerequisites() {
  if ! require_commands findmnt lsblk dtc diff mktemp sha256sum sync \
    grep awk df cp mv rm date; then
    return 1
  fi
  if [[ ! -r "$DTS_PATH" ]]; then
    log_warn "DTS file missing or unreadable: ${DTS_PATH}"
    return 1
  fi
  return 0
}

is_disk_excluded() {
  local disk_name="$1"
  local excluded
  for excluded in "${BOOT_EXCLUDED_DISKS[@]}"; do
    if [[ "$excluded" == "$disk_name" ]]; then
      return 0
    fi
  done
  return 1
}

build_boot_disk_exclusions() {
  local root_src
  local norm_root_src
  local root_disk
  local bootfw_src
  local norm_bootfw_src
  local bootfw_disk

  BOOT_EXCLUDED_DISKS=()

  if ! root_src=$(findmnt -no SOURCE / 2>/dev/null); then
    log_warn "Failed to get source device for /"
    return 1
  fi
  if ! norm_root_src=$(normalize_findmnt_source "$root_src"); then
    return 1
  fi
  if ! root_disk=$(resolve_top_pkname "$norm_root_src"); then
    log_warn "Failed to resolve disk for /: ${norm_root_src}"
    return 1
  fi
  BOOT_EXCLUDED_DISKS+=("$root_disk")

  if findmnt -M /boot/firmware >/dev/null 2>&1; then
    if ! bootfw_src=$(findmnt -no SOURCE /boot/firmware 2>/dev/null); then
      log_warn "Failed to get source device for /boot/firmware"
      return 1
    fi
    if ! norm_bootfw_src=$(normalize_findmnt_source "$bootfw_src"); then
      log_warn "Failed to normalize /boot/firmware source: ${bootfw_src}"
      return 1
    fi
    if ! bootfw_disk=$(resolve_top_pkname "$norm_bootfw_src"); then
      log_warn "Failed to resolve /boot/firmware disk: ${norm_bootfw_src}"
      return 1
    fi
    if ! is_disk_excluded "$bootfw_disk"; then
      BOOT_EXCLUDED_DISKS+=("$bootfw_disk")
    fi
  fi

  return 0
}

discover_candidate_pairs() {
  local mounts_output
  local line
  local target
  local source
  local fstype
  local disk
  local -a disks=()
  local -A vfat_count=()
  local -A ext4_count=()
  local -A vfat_target=()
  local -A ext4_target=()
  local -A vfat_source=()
  local -A ext4_source=()
  local seen_disks=""

  CANDIDATE_PAIRS=()

  if ! mounts_output=$(list_candidate_mounts); then
    return 1
  fi

  while IFS= read -r line; do
    if [[ -z "$line" ]]; then
      continue
    fi
    IFS='|' read -r target source fstype _ <<<"$line"
    if ! disk=$(resolve_top_pkname "$source"); then
      continue
    fi
    if [[ -z "$disk" ]] || is_disk_excluded "$disk"; then
      continue
    fi

    if [[ "$seen_disks" != *"|${disk}|"* ]]; then
      seen_disks="${seen_disks}|${disk}|"
      disks+=("$disk")
    fi

    if [[ "$fstype" == "vfat" ]]; then
      vfat_count["$disk"]=$((${vfat_count["$disk"]:-0} + 1))
      vfat_target["$disk"]="$target"
      vfat_source["$disk"]="$source"
    elif [[ "$fstype" == "ext4" ]]; then
      ext4_count["$disk"]=$((${ext4_count["$disk"]:-0} + 1))
      ext4_target["$disk"]="$target"
      ext4_source["$disk"]="$source"
    fi
  done <<<"$mounts_output"

  for disk in "${disks[@]}"; do
    local vc="${vfat_count["$disk"]:-0}"
    local ec="${ext4_count["$disk"]:-0}"
    if ((vc > 1 || ec > 1)); then
      log_warn "Skipping disk ${disk}:" \
        "multiple vfat(${vc}) or ext4(${ec}) partitions"
      continue
    fi
    if ((vc == 1 && ec == 1)); then
      local v_tgt="${vfat_target["$disk"]}"
      local e_tgt="${ext4_target["$disk"]}"
      local v_src="${vfat_source["$disk"]}"
      local e_src="${ext4_source["$disk"]}"
      CANDIDATE_PAIRS+=("${disk}|${v_tgt}|${e_tgt}|${v_src}|${e_src}")
    fi
  done

  if [[ "${#CANDIDATE_PAIRS[@]}" -eq 0 ]]; then
    log_warn "No eligible non-boot (vfat + ext4) disk pair found"
    return 1
  fi
  return 0
}

select_candidate_pair() {
  local idx
  local pair
  local disk
  local bootfs
  local rootfs
  local boot_src
  local root_src
  local boot_label
  local root_label
  local choice

  printf '\nDetected candidate target disk pairs:\n'
  for idx in "${!CANDIDATE_PAIRS[@]}"; do
    pair="${CANDIDATE_PAIRS[$idx]}"
    IFS='|' read -r disk bootfs rootfs boot_src root_src <<<"$pair"
    boot_label=$(lsblk -dno LABEL "$boot_src" 2>/dev/null || true)
    root_label=$(lsblk -dno LABEL "$root_src" 2>/dev/null || true)
    printf '  %d) disk=%s\n' "$((idx + 1))" "$disk"
    printf '     bootfs: %s (%s, label=%s)\n' \
      "$bootfs" "$boot_src" "${boot_label:-none}"
    printf '     rootfs: %s (%s, label=%s)\n' \
      "$rootfs" "$root_src" "${root_label:-none}"
  done

  printf 'Select target number [1-%d]: ' "${#CANDIDATE_PAIRS[@]}"
  if ! read -r choice; then
    return 1
  fi
  if [[ ! "$choice" =~ ^[0-9]+$ ]]; then
    log_warn "Invalid selection number: ${choice}"
    return 1
  fi
  if ((choice < 1 || choice > ${#CANDIDATE_PAIRS[@]})); then
    log_warn "Selection out of range: ${choice}"
    return 1
  fi

  pair="${CANDIDATE_PAIRS[$((choice - 1))]}"
  IFS='|' read -r TARGET_DISK TARGET_BOOTFS TARGET_ROOTFS _ _ <<<"$pair"
  return 0
}

validate_target_safety() {
  local bootfs_path="$1"
  local rootfs_path="$2"
  local boot_info
  local root_info
  local boot_src
  local root_src
  local boot_disk
  local root_disk
  local df_output
  local avail_kb

  if ! boot_info=$(get_mount_info "$bootfs_path" -T); then
    log_warn "Failed to read mount info for bootfs: ${bootfs_path}"
    return 1
  fi
  if ! root_info=$(get_mount_info "$rootfs_path" -T); then
    log_warn "Failed to read mount info for rootfs: ${rootfs_path}"
    return 1
  fi

  IFS='|' read -r boot_src _ _ <<<"$boot_info"
  IFS='|' read -r root_src _ _ <<<"$root_info"

  if ! boot_disk=$(resolve_top_pkname "$boot_src"); then
    return 1
  fi
  if ! root_disk=$(resolve_top_pkname "$root_src"); then
    return 1
  fi

  if [[ -z "$boot_disk" ]] || [[ -z "$root_disk" ]]; then
    log_warn "Top-level physical disk for target cannot be empty"
    return 1
  fi
  if [[ "$boot_disk" != "$root_disk" ]]; then
    log_warn "bootfs (${boot_disk}) and rootfs (${root_disk})" \
      "are not on the same disk"
    return 1
  fi
  if is_disk_excluded "$boot_disk"; then
    log_warn "Target disk ${boot_disk} is in boot exclusions;" \
      "refusing operation"
    return 1
  fi

  if ! check_rw_mount_and_fstype "$bootfs_path" "vfat"; then
    return 1
  fi
  if ! check_rw_mount_and_fstype "$rootfs_path" "ext4"; then
    return 1
  fi

  if [[ ! -w "$bootfs_path" ]]; then
    log_warn "bootfs is not writable: ${bootfs_path}"
    return 1
  fi

  if ! df_output=$(df -Pk "$bootfs_path" 2>/dev/null); then
    log_warn "Failed to check free space on bootfs: ${bootfs_path}"
    return 1
  fi
  avail_kb=$(awk 'NR == 2 { print $4 }' <<<"$df_output")
  if [[ ! "$avail_kb" =~ ^[0-9]+$ ]] || ((avail_kb < MIN_BOOTFS_FREE_KB)); then
    log_warn "Insufficient bootfs free space" \
      "(${avail_kb:-0} KiB < ${MIN_BOOTFS_FREE_KB} KiB)"
    return 1
  fi

  return 0
}

validate_trixie_image() {
  local bootfs_path="$1"
  local rootfs_path="$2"
  local mod_matches
  local mod_dir
  local has_mod_dir=0

  if ! require_file_contains "${bootfs_path}/issue.txt" \
    "Raspberry Pi reference"; then
    log_warn "bootfs missing valid issue.txt"
    return 1
  fi
  if [[ ! -f "${bootfs_path}/config.txt" ]]; then
    log_warn "bootfs missing config.txt"
    return 1
  fi
  if ! require_file_contains "${bootfs_path}/cmdline.txt" "(^|[[:space:]])resize([[:space:]]|$)"; then
    log_warn "bootfs cmdline.txt missing resize (not a fresh image)"
    return 1
  fi
  if [[ ! -d "${bootfs_path}/overlays" ]]; then
    log_warn "bootfs missing overlays directory"
    return 1
  fi
  if ! find_first_existing_file \
    "${bootfs_path}/bcm2712-rpi-cm5l-cm5io.dtb" \
    "${bootfs_path}/bcm2712-rpi-cm5-cm5io.dtb" >/dev/null; then
    log_warn "bootfs missing CM5 base DTB"
    return 1
  fi

  if ! require_file_contains "${rootfs_path}/etc/os-release" "^ID=(\"?)debian(\"?)$"; then
    log_warn "rootfs is not Debian"
    return 1
  fi
  if ! require_file_contains "${rootfs_path}/etc/os-release" "^VERSION_CODENAME=(\"?)trixie(\"?)$"; then
    log_warn "rootfs is not Trixie"
    return 1
  fi
  if ! check_dpkg_base_files_arm64 "${rootfs_path}/var/lib/dpkg/status"; then
    log_warn "rootfs base-files architecture is not arm64"
    return 1
  fi
  if [[ ! -d "${rootfs_path}/etc/ssh" ]]; then
    log_warn "rootfs missing etc/ssh directory"
    return 1
  fi
  if compgen -G "${rootfs_path}/etc/ssh/ssh_host_*_key" >/dev/null 2>&1; then
    log_warn "rootfs already has ssh_host_*_key (not a fresh image)"
    return 1
  fi

  if mod_matches=$(compgen -G "${rootfs_path}/lib/modules/*[-+]rpt-rpi-2712" 2>/dev/null); then
    while IFS= read -r mod_dir; do
      if [[ -d "$mod_dir" ]]; then
        has_mod_dir=1
        break
      fi
    done <<<"$mod_matches"
  fi
  if [[ "$has_mod_dir" -ne 1 ]]; then
    log_warn "rootfs missing *[-+]rpt-rpi-2712 kernel modules"
    return 1
  fi

  return 0
}

build_staged_artifacts() {
  local bootfs_path="$1"
  local dtbo_out
  local cfg_out
  local base_dtb

  TMP_DIR=$(mktemp -d)
  dtbo_out="${TMP_DIR}/hackberrypicm5.dtbo"
  cfg_out="${TMP_DIR}/config.txt.new"

  if ! dtc -@ -I dts -O dtb -o "$dtbo_out" "$DTS_PATH"; then
    log_warn "dtc compilation failed: ${DTS_PATH}"
    return 1
  fi
  if [[ ! -s "$dtbo_out" ]]; then
    log_warn "Compiled hackberrypicm5.dtbo is empty"
    return 1
  fi

  if command -v fdtoverlay >/dev/null 2>&1; then
    if ! base_dtb=$(find_first_existing_file \
      "${bootfs_path}/bcm2712-rpi-cm5l-cm5io.dtb" \
      "${bootfs_path}/bcm2712-rpi-cm5-cm5io.dtb"); then
      return 1
    fi
    if ! fdtoverlay -i "$base_dtb" \
      -o "${TMP_DIR}/fdtoverlay_check.dtb" "$dtbo_out"; then
      log_warn "fdtoverlay offline check failed"
      return 1
    fi
  fi

  if ! transform_config_txt "${bootfs_path}/config.txt" "$cfg_out"; then
    log_warn "Failed to generate new config.txt"
    return 1
  fi

  return 0
}

preview_and_confirm() {
  local bootfs_path="$1"
  local rootfs_path="$2"
  local diff_rc=0
  local timestamp
  local dtbo_sha
  local cfg_sha
  local answer

  timestamp=$(date '+%Y%m%d_%H%M%S')
  BACKUP_DIR="${REPO_DIR}/backup/${timestamp}"

  dtbo_sha=$(sha256sum "${TMP_DIR}/hackberrypicm5.dtbo")
  cfg_sha=$(sha256sum "${TMP_DIR}/config.txt.new")

  printf '\n=== Change Preview ===\n'
  printf 'Target disk:   %s\n' "${TARGET_DISK:-unknown}"
  printf 'Target bootfs: %s\n' "$bootfs_path"
  printf 'Target rootfs: %s\n' "$rootfs_path"
  printf 'Backup dir:    %s\n' "$BACKUP_DIR"
  printf '\n--- diff -u config.txt ---\n'
  diff -u "${bootfs_path}/config.txt" "${TMP_DIR}/config.txt.new" || diff_rc=$?
  if ((diff_rc > 1)); then
    log_warn "diff failed"
    return 1
  fi

  printf '\n--- Planned Files and SHA256 ---\n'
  printf '  %s/config.txt -> %s\n' "$bootfs_path" "${cfg_sha%% *}"
  printf '  %s/overlays/hackberrypicm5.dtbo -> %s\n' \
    "$bootfs_path" "${dtbo_sha%% *}"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "--dry-run mode: preview only, no files modified"
    return 0
  fi

  printf '\nApply these changes? Type y or yes to continue: '
  if ! read -r answer; then
    return 1
  fi
  if [[ "$answer" != "y" ]] && [[ "$answer" != "yes" ]]; then
    log_warn "Write operation canceled by user"
    return 1
  fi
  return 0
}

apply_patch() {
  local bootfs_path="$1"
  local dst_cfg="${bootfs_path}/config.txt"
  local dst_dtbo="${bootfs_path}/overlays/hackberrypicm5.dtbo"

  WRITE_STARTED=1
  WRITE_COMMITTED=0

  if ! mkdir -p "$BACKUP_DIR"; then
    return 1
  fi

  if ! backup_file "$dst_cfg" "config.txt"; then
    return 1
  fi
  if [[ -f "$dst_dtbo" ]]; then
    if ! backup_file "$dst_dtbo" "overlays/hackberrypicm5.dtbo"; then
      return 1
    fi
  fi

  if ! atomic_write_vfat "${TMP_DIR}/config.txt.new" "$dst_cfg"; then
    return 1
  fi
  if ! atomic_write_vfat "${TMP_DIR}/hackberrypicm5.dtbo" "$dst_dtbo"; then
    return 1
  fi

  if ! sync; then
    return 1
  fi

  if ! verify_copied_sha256 "${TMP_DIR}/config.txt.new" "$dst_cfg" "write"; then
    return 1
  fi
  if ! verify_copied_sha256 "${TMP_DIR}/hackberrypicm5.dtbo" \
    "$dst_dtbo" "write"; then
    return 1
  fi

  WRITE_COMMITTED=1
  return 0
}

print_completion_reminder() {
  printf '\n=== Offline Patch Complete; Next Steps After Boot ===\n'
  printf '1. Ensure the left red switch is slid toward the CM5 interior\n'
  printf '   (check this first if keyboard/trackpad do not respond).\n'
  printf '2. After first boot, clone this repo in user space.\n'
  printf '3. Run sudo bash hackberrypi_cm5_install_driver.sh to build and\n'
  printf '   load the fuel gauge driver.\n'
  return 0
}

main() {
  parse_args "$@" || return 1
  check_prerequisites || return 1
  build_boot_disk_exclusions || return 1
  discover_candidate_pairs || return 1
  select_candidate_pair || return 1
  validate_target_safety "$TARGET_BOOTFS" "$TARGET_ROOTFS" || return 1
  validate_trixie_image "$TARGET_BOOTFS" "$TARGET_ROOTFS" || return 1
  build_staged_artifacts "$TARGET_BOOTFS" || return 1
  preview_and_confirm "$TARGET_BOOTFS" "$TARGET_ROOTFS" || return 1

  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi

  apply_patch "$TARGET_BOOTFS" || return 1
  print_completion_reminder
  return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  setup_traps
  main "$@"
fi
