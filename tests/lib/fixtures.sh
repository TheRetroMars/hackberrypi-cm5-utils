#!/usr/bin/env bash
# Reusable fake repo, bootfs, and rootfs fixture builders (never touching real disks).

create_fake_repo() {
  local dest_dir="$1"
  shift

  local include_dts=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-dts)
        include_dts=0
        ;;
      *)
        printf 'create_fake_repo: unknown option %s\n' "$1" >&2
        return 1
        ;;
    esac
    shift
  done

  mkdir -p "$dest_dir"

  if [[ "$include_dts" -eq 1 ]]; then
    mkdir -p "${dest_dir}/src/dts"
    cat >"${dest_dir}/src/dts/hackberrypicm5.dts" <<'EOF'
/dts-v1/;
/plugin/;

/ {
  compatible = "brcm,bcm2712";
};
EOF
  fi

  if [[ -f "${SCRIPT_UNDER_TEST:-}" ]]; then
    cp -f "$SCRIPT_UNDER_TEST" "${dest_dir}/hackberrypi_cm5_patch_pi_os.sh"
    chmod +x "${dest_dir}/hackberrypi_cm5_patch_pi_os.sh"
  fi
}

create_fake_bootfs() {
  local dest_dir="$1"
  shift

  local with_issue=1
  local bad_issue=0
  local with_config=1
  local with_cmdline=1
  local cmdline_mode="resize"
  local with_overlays=1
  local dtb_name="bcm2712-rpi-cm5l-cm5io.dtb"
  local with_dtb=1
  local with_existing_dtbo=0
  local with_all_section=1

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-issue)
        with_issue=0
        ;;
      --bad-issue)
        bad_issue=1
        ;;
      --no-config)
        with_config=0
        ;;
      --no-cmdline)
        with_cmdline=0
        ;;
      --no-resize)
        cmdline_mode="no-resize"
        ;;
      --resized-only)
        cmdline_mode="resized-only"
        ;;
      --no-overlays)
        with_overlays=0
        ;;
      --no-dtb)
        with_dtb=0
        ;;
      --cm5-nonl-dtb)
        dtb_name="bcm2712-rpi-cm5-cm5io.dtb"
        ;;
      --with-existing-dtbo)
        with_existing_dtbo=1
        ;;
      --no-all-section)
        with_all_section=0
        ;;
      *)
        printf 'create_fake_bootfs: unknown option %s\n' "$1" >&2
        return 1
        ;;
    esac
    shift
  done

  mkdir -p "$dest_dir"

  if [[ "$with_issue" -eq 1 ]]; then
    if [[ "$bad_issue" -eq 1 ]]; then
      printf 'Some other OS image\n' >"${dest_dir}/issue.txt"
    else
      printf 'Raspberry Pi reference 2026-12-16\nGenerated using pi-gen\n' >"${dest_dir}/issue.txt"
    fi
  fi

  if [[ "$with_cmdline" -eq 1 ]]; then
    case "$cmdline_mode" in
      resize)
        printf 'console=serial0,115200 root=PARTUUID=1234-02 rootwait quiet splash resize\n' >"${dest_dir}/cmdline.txt"
        ;;
      no-resize)
        printf 'console=serial0,115200 root=PARTUUID=1234-02 rootwait quiet splash\n' >"${dest_dir}/cmdline.txt"
        ;;
      resized-only)
        printf 'console=serial0,115200 root=PARTUUID=1234-02 rootwait quiet resized\n' >"${dest_dir}/cmdline.txt"
        ;;
    esac
  fi

  if [[ "$with_config" -eq 1 ]]; then
    cat >"${dest_dir}/config.txt" <<'EOF'
# Boot configuration
dtparam=i2c_arm=on
dtparam=i2c1=on,baudrate=400000
dtparam=spi=on
display_auto_detect=1
# dtparam=audio=on
auto_initramfs=1
dtoverlay=vc4-kms-v3d
dtoverlay=vc4-kms-dpi-hyperpixel4sq,rotate=0
dtoverlay=hackberrypi

[cm5]
dtoverlay=dwc2,dr_mode=host
EOF
    if [[ "$with_all_section" -eq 1 ]]; then
      printf '\n[all]\n' >>"${dest_dir}/config.txt"
    fi
  fi

  if [[ "$with_overlays" -eq 1 ]]; then
    mkdir -p "${dest_dir}/overlays"
    if [[ "$with_existing_dtbo" -eq 1 ]]; then
      printf 'OLD_DTBO_CONTENT\n' >"${dest_dir}/overlays/hackberrypicm5.dtbo"
    fi
  fi

  if [[ "$with_dtb" -eq 1 ]]; then
    printf 'FAKE_CM5_DTB\n' >"${dest_dir}/${dtb_name}"
  fi
}

create_fake_rootfs() {
  local dest_dir="$1"
  shift

  local id_val="debian"
  local codename="trixie"
  local arch="arm64"
  local with_base_files=1
  local with_ssh_dir=1
  local with_ssh_key=0
  local with_modules=1

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --codename)
        codename="$2"
        shift
        ;;
      --no-debian)
        id_val="ubuntu"
        ;;
      --arch)
        arch="$2"
        shift
        ;;
      --no-base-files)
        with_base_files=0
        ;;
      --no-ssh-dir)
        with_ssh_dir=0
        ;;
      --with-ssh-key)
        with_ssh_key=1
        ;;
      --no-modules)
        with_modules=0
        ;;
      *)
        printf 'create_fake_rootfs: unknown option %s\n' "$1" >&2
        return 1
        ;;
    esac
    shift
  done

  mkdir -p "${dest_dir}/etc" "${dest_dir}/var/lib/dpkg" "${dest_dir}/lib/modules"

  cat >"${dest_dir}/etc/os-release" <<EOF
PRETTY_NAME="Debian GNU/Linux 13 (${codename})"
NAME="Debian GNU/Linux"
ID=${id_val}
VERSION_CODENAME=${codename}
EOF

  cat >"${dest_dir}/var/lib/dpkg/status" <<'EOF'
Package: bash
Status: install ok installed
Architecture: arm64
Version: 5.2.37-1

EOF

  if [[ "$with_base_files" -eq 1 ]]; then
    cat >>"${dest_dir}/var/lib/dpkg/status" <<EOF
Package: base-files
Status: install ok installed
Architecture: ${arch}
Version: 13.8

EOF
  fi

  if [[ "$with_ssh_dir" -eq 1 ]]; then
    mkdir -p "${dest_dir}/etc/ssh"
    if [[ "$with_ssh_key" -eq 1 ]]; then
      printf 'PRIVATE_KEY_PLACEHOLDER\n' >"${dest_dir}/etc/ssh/ssh_host_ed25519_key"
    fi
  fi

  if [[ "$with_modules" -eq 1 ]]; then
    mkdir -p "${dest_dir}/lib/modules/6.18.65+rpt-rpi-2712"
  fi
}
