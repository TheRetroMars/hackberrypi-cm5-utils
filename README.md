# HackberryPi CM5 Tools

Make the screen, touch, and battery fuel gauge work on HackberryPi CM5 with
Raspberry Pi OS Trixie (Linux 6.18+). Simple, safe, and clean.

## 1. Quick Start (3 Steps)

1. Before first boot (on Linux, mount the new Trixie partitions; do not pick
   your current boot disk):
   - Make sure dtc is installed and the mount is writable (rw). Use sudo if
     needed.
   - Preview first (no files change):
     bash hackberrypi_cm5_patch_pi_os.sh --dry-run
   - Check the diff and SHA256, then run and type y or yes:
     bash hackberrypi_cm5_patch_pi_os.sh
   - Unmount safely, then put the disk back into the CM5.
2. Check the hardware switch before boot:
   - Slide the left red switch toward the CM5. If not, the keyboard and
     trackpad will not work.
3. After boot (copy this repo to your home folder on the CM5):
   - Install build tools if missing:
     linux-headers-$(uname -r), build-essential, kmod
   - Build and load the driver (the script has no +x bit; use sudo bash):
     sudo bash hackberrypi_cm5_install_driver.sh

## 2. Why Use This Project?

Some common setups write to fuel gauge registers, add fake current or time
left values, or let the desktop show wild power spikes. This project takes a
cleaner and safer path:

- Honest numbers that do not jump around:
  - Reports only real hardware data. No fake current, temp, or time left.
  - Stops UPower from showing fake power spikes (we saw 11-23 W before).
- Read-only chip access:
  - Never writes to MAX17048 registers. Keeps the chip in its default state.
  - Shares the I2C bus safely with the touch screen.
- No extra background service:
  - No daemon to install. The driver loads at boot after install.
- Safe image patching:
  - Blocks your active boot disk so you cannot patch the wrong drive.
  - Shows a diff and SHA256 first, and waits for y or yes.
  - Saves a backup in backup/ and rolls back if a write stops halfway.
- Clean system:
  - Builds in a temp folder (mktemp -d) and removes it after the build.
  - Asks before replacing an old driver and backs up the old file first.
- Tested well:
  - Built for Linux 6.18+ with zero W=1 warnings.
  - Includes 33 offline tests and static checks, plus real CM5 boot tests.

## 3. Common Tasks

### 3.1 Patch a New Image
- Only --dry-run is supported (once per run). Other flags are rejected.
- Works only on a fresh, never-booted Raspberry Pi OS Trixie image.
- Backups are saved under backup/ in this repo.

### 3.2 Install, Update, or Remove the Battery Driver
- Install or update:
  sudo bash hackberrypi_cm5_install_driver.sh
- Checks root, CM5 board, active device tree (DT) node, and kernel headers.
- If an old extra/ module (.ko, .ko.xz, or .ko.zst) is found, it asks:
  Rebuild and overwrite? [y/N]:
- Type y or Y to back up, rebuild, install, and reload.
- If the module is busy and cannot unload, reboot to load the new one.
- Temporary unload (rmmod uses underscores; modinfo/modprobe use dashes):
  sudo rmmod hackberrypi_max17048
- After unload, the battery node disappears until reboot or sudo modprobe.
- Permanent disable:
  remove extra/hackberrypi-max17048.ko, then run sudo depmod -a

### 3.3 Check That It Works
1. Kernel log and chip info:
   - journalctl -k -n 40 --no-pager
   - Expected line:
     MAX17048 ver 0x0012, vreset 3000 mV, id 0x0c, hib=1,
     hibrt 0x8030, RI=1
2. Desktop battery view (UPower):
   - upower -d
   - energy-full and energy-full-design should stay at 18.5 Wh.
   - energy should move smoothly with SOC percent (no voltage-sag spikes).
3. Installed module path and deps:
   - modinfo hackberrypi-max17048
   - Path should be under extra/ with depends: regmap-i2c.
4. Direct sysfs files:
   - cat /sys/class/power_supply/battery/status
   - cat /sys/class/power_supply/battery/capacity
   - cat /sys/class/power_supply/battery/voltage_now

### 3.4 Run Offline Tests
- bash tests/run_tests.sh
- Runs 33 tests plus shellcheck and shfmt checks.
- Needs current kernel headers, make, gcc with ASan/UBSan (memory checks),
  shellcheck, and shfmt.

## 4. Supported Hardware and System
- Board: HackberryPi CM5 (BCM2712)
- OS: Raspberry Pi OS Trixie (arm64)
- Kernel: Linux 6.18+ (tested on 6.18.65+rpt-rpi-2712)
- Screen: 720x720 18-bit RGB666 DPI
- Touch: FT5406 (I2C 0x48, GPIO 27 pull-up)
- Fuel gauge: MAX17048 (I2C 0x36, shares i2c-gpio GPIO 10/11 with touch)
- Battery: LiPo 5000 mAh / 3.7 V / 18.5 Wh (2.75-4.2 V, no NTC wire)

## 5. Files
- hackberrypi_cm5_patch_pi_os.sh: offline image patch script
- hackberrypi_cm5_install_driver.sh: driver build/install script (no +x)
- src/dts/hackberrypicm5.dts: device tree overlay source
- src/max17048/hackberrypi-max17048.c: read-only MAX17048 driver
- src/max17048/Makefile: Kbuild Makefile (W=1 enabled)
- tests/: offline test suite (entry: run_tests.sh)
- backup/: auto-saved backups before writes
- DESIGN.md: architecture, key choices, and hardware limits

## 6. Good-to-Know Limits
- Battery icon can take 4 to 5 minutes to update after plug/unplug:
  - Measured on a real CM5: 4 to 5 minutes to show the new state.
  - Likely tied to slow hardware CRATE updates in Hibernate mode (hib=1).
- RI=1 in kernel log after reboot:
  - The driver is read-only and never clears STATUS.RI. It does not always
    mean a recent power fault.
- Suspend / Hibernation is off and not advised on this setup:
  - Kernel 6.18.65+rpt-rpi-2712 disables CONFIG_SUSPEND and
    CONFIG_HIBERNATION.
  - Users saw bad DPI display output after sleep, so PM callbacks were only
    checked by code review and mock tests.
- No temp, current, or time-left fields:
  - The battery has no NTC wire and the board has no current-sense resistor.
    This project leaves them out instead of making up numbers.

## 7. License
- All code written in this project uses GPL-2.0-only.
- See the SPDX-License-Identifier line at the top of each source file.
