# HackberryPi CM5 Design Notes

This file explains the layout, key choices, and hardware limits of this
project. Facts, test results, and guesses are kept separate.

## 1. Design Rules
- Small scope: no extra features, flags, or fake devices.
- Read-only safety: the battery driver never writes to chip registers.
- No fake data: no made-up current, temp, time left, or fake AC device.
- Clean system: build in a temp folder; keep source and backups in user
  space.
- Easy to read: follow Linux naming rules; write comments in simple English
  and short lines.

## 2. Two-Step Layout

1. Before boot (offline image patch)
   - Run hackberrypi_cm5_patch_pi_os.sh.
   - Compile src/dts/hackberrypicm5.dts to overlays/hackberrypicm5.dtbo.
   - Update config.txt on bootfs.
   - Turn on the DPI screen, FT5406 touch, and MAX17048 nodes.
2. After boot (build and load battery driver)
   - Run sudo bash hackberrypi_cm5_install_driver.sh.
   - Build hackberrypi-max17048.ko with W=1 in a temp folder.
   - Install to /lib/modules/<ver>/extra/ and run depmod -a.
   - Load the module and check sysfs binding and values.

## 3. Device Tree Overlay
File: src/dts/hackberrypicm5.dts

- i2c-gpio (bit-banged I2C on GPIO 10 and 11, flag 6)
  - flag 6 = GPIO_ACTIVE_HIGH | GPIO_OPEN_DRAIN
  - GPIO 10/11 are free in 18-bit RGB666 DPI mode.
  - delay-us is 4.
- touchscreen@48 (edt,edt-ft5406)
  - Uses RP1 GPIO 27 falling-edge IRQ (interrupts = <27 2>).
  - Enables bias-pull-up on GPIO 27.
  - Touch size is 720x720.
- battery@36 (hackberrypi,max17048-battery)
  - Design size: 5000000 uAh and 18500000 uWh.
  - ALRT pin is not wired to CM5 GPIO, so the driver polls.
- panel-dpi (720x720)
  - Real glass is about 72x72 mm; 144x144 mm keeps 1:1 ratio for desktop
    scaling.
  - bus-format is 0x1024 (MEDIA_BUS_FMT_BGR666_1X24_CPADHI).
  - Clock is 36832000 Hz; h/v sync, DE, and pixelclk are active high.

## 4. MAX17048 Driver
File: src/max17048/hackberrypi-max17048.c

### 4.1 Kernel Target
- Linux 6.18+ only.
- Uses fwnode (dev_fwnode) instead of removed power_supply_config.of_node.
- Uses const enum power_supply_property * in power_supply_desc (.rodata).
- Uses direct includes only; drops unused linux/of.h.

### 4.2 Read-Only Regmap
- reg_bits = 8, reg_stride = 2, val_bits = 16, max_register = 0x1A.
- val_format_endian = REGMAP_ENDIAN_BIG (MAX17048 is big-endian).
- cache_type = REGCACHE_NONE (every read hits the real chip).
- readable_reg list:
  - 0x02 VCELL, 0x04 SOC, 0x06 MODE, 0x08 VERSION
  - 0x0A HIBRT, 0x16 CRATE, 0x18 VRESET/ID, 0x1A STATUS
- writeable_reg always returns false.

### 4.3 Properties and Energy Math
Exposes 17 safe standard properties:
- State and info: STATUS, PRESENT, ONLINE, TECHNOLOGY, MODEL_NAME,
  MANUFACTURER
- Voltage: VOLTAGE_NOW, VOLTAGE_MIN_DESIGN (2.75 V),
  VOLTAGE_MAX_DESIGN (4.2 V)
- Level: CAPACITY, CAPACITY_LEVEL
- Charge and energy: CHARGE_NOW, CHARGE_FULL, CHARGE_FULL_DESIGN,
  ENERGY_NOW, ENERGY_FULL, ENERGY_FULL_DESIGN

Key rules:
- VCELL math: raw * 625 / 8 in uV (78.125 uV/LSB).
- SOC uses the high byte and caps it at 100.
- ENERGY_NOW uses SOC * design_energy / 100 to stop UPower voltage-sag power
  spikes (11-23 W seen before) and fake time left.
- ENERGY_FULL and ENERGY_FULL_DESIGN return design_energy_uwh directly.
- CHARGE_NOW uses SOC * design_charge / 100.
- CHARGE_FULL and CHARGE_FULL_DESIGN return design_charge_uah directly.
- Missing DT capacity (-EINVAL) uses defaults silently. Value 0, over
  INT_MAX, or other errors log dev_warn and fall back to defaults.

### 4.4 STATUS and CAPACITY_LEVEL
- CRATE is signed 16-bit (0.208%/hr/LSB).
- Dead zone is +-4 LSB (+-0.832%/hr):
  - CRATE > 4: CHARGING
  - CRATE < -4: DISCHARGING
  - -4 <= CRATE <= 4: SOC >= 95 is FULL; lower SOC is NOT_CHARGING.
- max17048_get_property() and poll_work share max17048_eval_status():
  - poll_work passes soc_hint to avoid a second SOC read.
  - max17048_get_property() passes NULL and reads SOC only in the dead zone.
- CAPACITY_LEVEL uses SOC only to avoid flicker near the dead zone:
  - >= 99: FULL; <= 5: CRITICAL; <= 15: LOW; others: NORMAL.

### 4.5 Poll Lifecycle and Single Writer
- Uses INIT_DEFERRABLE_WORK on system_power_efficient_wq.
- Poll period is 45000 ms (matches observed Hibernate update time).
- last_soc and last_status start as -1 in probe.
- After probe, only poll_work reads or writes them (never get_property).
- Both probe and resume queue the work with delay 0:
  - First run after probe saves initial values with no extra change uevent.
  - Avoids wasting the first 45 s (change detection: T+90s -> T+45s).
- If any read fails, saved values stay the same and a rate-limited warning
  is printed.
- Every path queues the next 45000 ms poll.
- devm_add_action_or_reset() runs after devm_power_supply_register() so
  LIFO cleanup stops the work before removing the battery device.

### 4.6 Probe Info Log
- Probe reads VERSION (0x08) to check the chip responds. Errors use
  dev_err_probe() so -EPROBE_DEFER is kept.
- Next it reads VRESET/ID (0x18), MODE (0x06 HibStat), HIBRT (0x0A), and
  STATUS (0x1A RI/VR).
- Formats into buf[128] with scnprintf() (max 77 chars without NUL).
- If one read fails, it prints dev_warn and skips only that field.

### 4.7 Power Management
- Uses DEFINE_SIMPLE_DEV_PM_OPS and pm_sleep_ptr().
- suspend calls cancel_delayed_work_sync().
- resume queues poll_work again with delay 0.
- When CONFIG_PM_SLEEP is off, PM callbacks compile out cleanly.

## 5. Script Safety
### 5.1 hackberrypi_cm5_patch_pi_os.sh
- Accepts only --dry-run (once); rejects other flags.
- Skips the active boot disk; checks rw mount, vfat/ext4, and >= 4096 KiB
  free space.
- Checks for a fresh Trixie image (resize present, no ssh_host_*_key).
- Runs an offline fdtoverlay test when fdtoverlay is installed.
- Shows diff and SHA256; writes only after y or yes.
- Backs up to backup/, writes via same-dir temp file + rename, runs sync,
  and checks SHA256 again.
- Rolls back via trap if a write stops early.

### 5.2 hackberrypi_cm5_install_driver.sh
- Mode is 0644 (no +x); run with sudo bash.
- Checks root, CM5 board, active DT node, and kernel headers.
- Warns if updates/ has a module with the same name (may shadow extra/).
- Logs INFO if stock max17040_battery exists (extra/ wins).
- Asks before replacing extra/ modules (.ko, .ko.xz, .ko.zst) and backs
  them up. Tries to restore SUDO_USER ownership on backups.
- Builds in mktemp -d with split EXIT, INT, and TERM cleanup traps.
- Checks *-0036 binding (13-0036 on the tested CM5) and sysfs values.

## 6. Test Plan (33 Tests)
- C mock unit tests (tests/max17048/):
  - Built with -std=gnu11 -Wall -Wextra -Werror -Wshadow -Wstrict-prototypes.
  - Runs with ASan and UBSan.
  - Tests both PM_SLEEP=1 and PM_SLEEP=0.
  - Uses split mock headers and checks the const properties contract.
- Kbuild check: builds with target kernel headers and W=1; checks symbols.
- Script tests: fake root dirs test install, replace, backup, abort, and
  error paths.
- Static checks: shellcheck and shfmt.

## 7. Known Hardware Limits and Tested Facts
- On the tested CM5, MAX17048 is on i2c-13 (0x36) and shares the bus with
  edt_ft5x06 (0x48, DT: edt,edt-ft5406).
- Live probe log (2026-12-24):
  - ver 0x0012, vreset 3000 mV, id 0x0c, hib=1, hibrt 0x8030, RI=1.
- Default HIBRT 0x8030 (per datasheet math):
  - High byte 0x80 = HibThr (26.624%/hr).
  - Low byte 0x30 = ActThr (60 mV).
- Slow CRATE updates:
  - Observed: about 4 to 5 minutes after plug/unplug to reflect new state.
  - Guess: likely tied to Hibernate mode (hib=1) and HIBRT 0x8030.
- No NTC wire: cannot read battery temp, so TEMP is not exposed.
- No current-sense resistor: cannot read real current, so CURRENT_NOW and
  time-left estimates are not exposed.
- Tested kernel config (6.18.65+rpt-rpi-2712):
  - Both CONFIG_SUSPEND and CONFIG_HIBERNATION are off.
  - User reported broken DPI display after sleep on this board, so
    suspend/resume was checked by code review and mocks only.
