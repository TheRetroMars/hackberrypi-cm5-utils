// SPDX-License-Identifier: GPL-2.0-only

/**
 * DOC: HackberryPi CM5 MAX17048 fuel gauge driver
 *
 * Read-only battery driver for the MAX17048 chip on HackberryPi CM5.
 * The chip shares its I2C bus with the touchscreen.
 *
 * Key design choices:
 *
 * - Read-only regmap with a small allowed register list and %REGCACHE_NONE.
 * - Status uses CRATE with a +-4 LSB (+-0.832%/hr) dead zone. Inside that
 *   zone, SOC >= 95% reports %POWER_SUPPLY_STATUS_FULL; lower SOC reports
 *   %POWER_SUPPLY_STATUS_NOT_CHARGING.
 * - Energy values: ENERGY_NOW uses SOC * design_energy / 100 (ENERGY_FULL
 *   and ENERGY_FULL_DESIGN stay at design_energy) to stop fake power spikes
 *   in UPower.
 * - A deferrable work item polls about every 45 seconds (same as the observed
 *   Hibernate update time). It runs right away (delay 0) after probe to save
 *   the first reading, and again after resume to check for changes without
 *   waiting 45 seconds.
 */

#include <linux/array_size.h>
#include <linux/bits.h>
#include <linux/container_of.h>
#include <linux/device.h>
#include <linux/dev_printk.h>
#include <linux/err.h>
#include <linux/errno.h>
#include <linux/i2c.h>
#include <linux/jiffies.h>
#include <linux/limits.h>
#include <linux/math64.h>
#include <linux/minmax.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/pm.h>
#include <linux/power_supply.h>
#include <linux/property.h>
#include <linux/regmap.h>
#include <linux/sprintf.h>
#include <linux/types.h>
#include <linux/workqueue.h>

#define MAX17048_VCELL_REG 0x02
#define MAX17048_SOC_REG 0x04
#define MAX17048_MODE_REG 0x06
#define MAX17048_VERSION_REG 0x08
#define MAX17048_HIBRT_REG 0x0A
#define MAX17048_CRATE_REG 0x16
#define MAX17048_VRESET_ID_REG 0x18
#define MAX17048_STATUS_REG 0x1A

#define MAX17048_MODE_HIBSTAT BIT(12)
#define MAX17048_STATUS_RI BIT(8)
#define MAX17048_STATUS_VR BIT(11)
#define MAX17048_VRESET_SHIFT 9
#define MAX17048_VRESET_MASK 0x7FU
#define MAX17048_VRESET_STEP_MV 40U
#define MAX17048_ID_MASK 0xFFU

#define MAX17048_DEFAULT_CHARGE_UAH 5000000
#define MAX17048_DEFAULT_ENERGY_UWH 18500000
#define MAX17048_VOLTAGE_MIN_DESIGN_UV 2750000
#define MAX17048_VOLTAGE_MAX_DESIGN_UV 4200000
/* 4 * 0.208%/hr = 0.832%/hr deadband per datasheet CRATE accuracy chart. */
#define MAX17048_CRATE_DEADBAND 4
#define MAX17048_SOC_FULL_PERCENT 95
#define MAX17048_SOC_LEVEL_FULL 99
#define MAX17048_SOC_LEVEL_LOW 15
#define MAX17048_SOC_LEVEL_CRITICAL 5
/* Matches observed Hibernate mode (HibStat=1) 45s register update period. */
#define MAX17048_POLL_INTERVAL_MS 45000

/**
 * struct max17048 - Driver data for one MAX17048 chip.
 * @dev: I2C client device.
 * @regmap: Read-only 16-bit big-endian regmap over I2C.
 * @battery: Registered power_supply device named "battery".
 * @poll_work: Deferrable delayed work that checks SOC and status changes.
 * @design_charge_uah: Design charge capacity in uAh.
 * @design_energy_uwh: Design energy capacity in uWh.
 * @last_soc: Last polled SOC percent, or %-1 before the first good read.
 *            Set to %-1 in probe; then used only by @poll_work, never by
 *            max17048_get_property().
 * @last_status: Last polled ``POWER_SUPPLY_STATUS_*`` value, or %-1 before the
 *               first good read. Set to %-1 in probe; then used only by
 *               @poll_work, never by max17048_get_property().
 */
struct max17048 {
	struct device *dev;
	struct regmap *regmap;
	struct power_supply *battery;
	struct delayed_work poll_work;
	u32 design_charge_uah;
	u32 design_energy_uwh;
	int last_soc;
	int last_status;
};

/**
 * max17048_readable_reg() - Check if a register can be read.
 * @dev: Device that owns the regmap (unused).
 * @reg: Register address to check.
 *
 * Allows only the 16-bit registers used for battery readings and probe logs
 * (0x02, 0x04, 0x06, 0x08, 0x0A, 0x16, 0x18, 0x1A).
 *
 * Return: %true if @reg can be read, %false otherwise.
 */
static bool max17048_readable_reg(struct device *dev, unsigned int reg)
{
	(void)dev;
	switch (reg) {
	case MAX17048_VCELL_REG:
	case MAX17048_SOC_REG:
	case MAX17048_MODE_REG:
	case MAX17048_VERSION_REG:
	case MAX17048_HIBRT_REG:
	case MAX17048_CRATE_REG:
	case MAX17048_VRESET_ID_REG:
	case MAX17048_STATUS_REG:
		return true;
	default:
		return false;
	}
}

/**
 * max17048_writeable_reg() - Block all register writes.
 * @dev: Device that owns the regmap (unused).
 * @reg: Register address to check (unused).
 *
 * This driver is read-only so it never changes chip settings.
 *
 * Return: Always %false.
 */
static bool max17048_writeable_reg(struct device *dev, unsigned int reg)
{
	(void)dev;
	(void)reg;
	return false;
}

static const struct regmap_config max17048_regmap_cfg = {
	.reg_bits = 8,
	.reg_stride = 2,
	.val_bits = 16,
	.val_format_endian = REGMAP_ENDIAN_BIG,
	.max_register = MAX17048_STATUS_REG,
	.readable_reg = max17048_readable_reg,
	.writeable_reg = max17048_writeable_reg,
	.cache_type = REGCACHE_NONE,
};

/**
 * max17048_get_vcell() - Read battery voltage from VCELL (0x02).
 * @battery: Driver data.
 *
 * Converts raw 16-bit VCELL (78.125 uV/LSB = 625/8 uV/LSB) to uV.
 *
 * Context: Process context; may sleep during I2C read.
 * Return: Voltage in uV (>= 0) on success, or a negative errno.
 */
static int max17048_get_vcell(struct max17048 *battery)
{
	unsigned int raw = 0;
	int ret;

	ret = regmap_read(battery->regmap, MAX17048_VCELL_REG, &raw);
	if (ret < 0)
		return ret;

	return (int)div_u64((u64)(u16)raw * 625, 8);
}

/**
 * max17048_get_soc() - Read battery percent from SOC (0x04).
 * @battery: Driver data.
 *
 * Takes the high byte of SOC and caps it at 100 (range 0 to 100).
 *
 * Context: Process context; may sleep during I2C read.
 * Return: SOC percent in [0, 100] on success, or a negative errno.
 */
static int max17048_get_soc(struct max17048 *battery)
{
	unsigned int raw = 0;
	int ret;

	ret = regmap_read(battery->regmap, MAX17048_SOC_REG, &raw);
	if (ret < 0)
		return ret;

	return (int)min((u32)(u16)raw >> 8, 100U);
}

/**
 * max17048_eval_status() - Get ``POWER_SUPPLY_STATUS_*`` from CRATE and SOC.
 * @battery: Driver data.
 * @soc_hint: Optional SOC already read in [0, 100]. If %NULL and CRATE is
 *            inside the dead zone, calls max17048_get_soc().
 * @status: Output pointer for the ``POWER_SUPPLY_STATUS_*`` value.
 *
 * Reads CRATE as a signed 16-bit value. Above %MAX17048_CRATE_DEADBAND gives
 * %POWER_SUPPLY_STATUS_CHARGING. Below %-MAX17048_CRATE_DEADBAND gives
 * %POWER_SUPPLY_STATUS_DISCHARGING. Inside the dead zone,
 * SOC >= %MAX17048_SOC_FULL_PERCENT gives %POWER_SUPPLY_STATUS_FULL; lower
 * SOC gives %POWER_SUPPLY_STATUS_NOT_CHARGING.
 *
 * Context: Process context; may sleep during I2C read.
 * Return: %0 on success, or a negative errno if a read fails.
 */
static int max17048_eval_status(struct max17048 *battery, const int *soc_hint,
				int *status)
{
	unsigned int raw = 0;
	s16 crate;
	int soc;
	int ret;

	ret = regmap_read(battery->regmap, MAX17048_CRATE_REG, &raw);
	if (ret < 0)
		return ret;

	crate = (s16)(u16)raw;
	if (crate > MAX17048_CRATE_DEADBAND) {
		*status = POWER_SUPPLY_STATUS_CHARGING;
		return 0;
	}
	if (crate < -MAX17048_CRATE_DEADBAND) {
		*status = POWER_SUPPLY_STATUS_DISCHARGING;
		return 0;
	}

	if (soc_hint) {
		soc = *soc_hint;
	} else {
		soc = max17048_get_soc(battery);
		if (soc < 0)
			return soc;
	}

	if (soc >= MAX17048_SOC_FULL_PERCENT)
		*status = POWER_SUPPLY_STATUS_FULL;
	else
		*status = POWER_SUPPLY_STATUS_NOT_CHARGING;

	return 0;
}

/**
 * max17048_eval_capacity_level() - Map SOC to capacity level enum.
 * @battery: Driver data.
 * @level: Output pointer for the ``POWER_SUPPLY_CAPACITY_LEVEL_*`` value.
 *
 * Uses only SOC levels (%MAX17048_SOC_LEVEL_FULL, %MAX17048_SOC_LEVEL_LOW,
 * %MAX17048_SOC_LEVEL_CRITICAL) so the level does not flip near the CRATE
 * dead zone. Values in between give %POWER_SUPPLY_CAPACITY_LEVEL_NORMAL.
 *
 * Context: Process context; may sleep during I2C read.
 * Return: %0 on success, or a negative errno if SOC read fails.
 */
static int max17048_eval_capacity_level(struct max17048 *battery, int *level)
{
	int soc;

	soc = max17048_get_soc(battery);
	if (soc < 0)
		return soc;

	if (soc >= MAX17048_SOC_LEVEL_FULL)
		*level = POWER_SUPPLY_CAPACITY_LEVEL_FULL;
	else if (soc <= MAX17048_SOC_LEVEL_CRITICAL)
		*level = POWER_SUPPLY_CAPACITY_LEVEL_CRITICAL;
	else if (soc <= MAX17048_SOC_LEVEL_LOW)
		*level = POWER_SUPPLY_CAPACITY_LEVEL_LOW;
	else
		*level = POWER_SUPPLY_CAPACITY_LEVEL_NORMAL;

	return 0;
}

/**
 * max17048_get_property() - power_supply get_property callback.
 * @psy: Registered battery power_supply device.
 * @psp: Property to read.
 * @val: Output value for @psp.
 *
 * CHARGE_NOW and ENERGY_NOW use SOC * design_value / 100 so UPower does not
 * show fake power spikes when voltage drops. CHARGE_FULL,
 * CHARGE_FULL_DESIGN, ENERGY_FULL, and ENERGY_FULL_DESIGN return the fixed
 * design values.
 *
 * Context: Process context; may sleep during I2C read.
 * Return: %0 on success, %-EINVAL if @psp is not supported, or a negative
 *         errno if an I2C read fails.
 */
static int max17048_get_property(struct power_supply *psy,
				 enum power_supply_property psp,
				 union power_supply_propval *val)
{
	struct max17048 *battery = power_supply_get_drvdata(psy);
	int ret;

	switch (psp) {
	case POWER_SUPPLY_PROP_STATUS:
		return max17048_eval_status(battery, NULL, &val->intval);
	case POWER_SUPPLY_PROP_PRESENT:
	case POWER_SUPPLY_PROP_ONLINE:
		val->intval = 1;
		return 0;
	case POWER_SUPPLY_PROP_TECHNOLOGY:
		val->intval = POWER_SUPPLY_TECHNOLOGY_LIPO;
		return 0;
	case POWER_SUPPLY_PROP_VOLTAGE_NOW:
		ret = max17048_get_vcell(battery);
		if (ret < 0)
			return ret;
		val->intval = ret;
		return 0;
	case POWER_SUPPLY_PROP_VOLTAGE_MIN_DESIGN:
		val->intval = MAX17048_VOLTAGE_MIN_DESIGN_UV;
		return 0;
	case POWER_SUPPLY_PROP_VOLTAGE_MAX_DESIGN:
		val->intval = MAX17048_VOLTAGE_MAX_DESIGN_UV;
		return 0;
	case POWER_SUPPLY_PROP_CAPACITY:
		ret = max17048_get_soc(battery);
		if (ret < 0)
			return ret;
		val->intval = ret;
		return 0;
	case POWER_SUPPLY_PROP_CAPACITY_LEVEL:
		return max17048_eval_capacity_level(battery, &val->intval);
	case POWER_SUPPLY_PROP_CHARGE_NOW:
		ret = max17048_get_soc(battery);
		if (ret < 0)
			return ret;
		val->intval = (int)div_u64((u64)ret * battery->design_charge_uah,
					   100);
		return 0;
	case POWER_SUPPLY_PROP_CHARGE_FULL:
	case POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN:
		val->intval = (int)battery->design_charge_uah;
		return 0;
	case POWER_SUPPLY_PROP_ENERGY_NOW:
		ret = max17048_get_soc(battery);
		if (ret < 0)
			return ret;
		/* Linear SOC estimate avoids UPower voltage-sag rate spikes. */
		val->intval = (int)div_u64((u64)ret * battery->design_energy_uwh,
					   100);
		return 0;
	case POWER_SUPPLY_PROP_ENERGY_FULL:
	case POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN:
		val->intval = (int)battery->design_energy_uwh;
		return 0;
	case POWER_SUPPLY_PROP_MODEL_NAME:
		val->strval = "MAX17048";
		return 0;
	case POWER_SUPPLY_PROP_MANUFACTURER:
		val->strval = "Maxim Integrated";
		return 0;
	default:
		return -EINVAL;
	}
}

static const enum power_supply_property max17048_battery_props[] = {
	POWER_SUPPLY_PROP_STATUS,
	POWER_SUPPLY_PROP_PRESENT,
	POWER_SUPPLY_PROP_ONLINE,
	POWER_SUPPLY_PROP_TECHNOLOGY,
	POWER_SUPPLY_PROP_VOLTAGE_NOW,
	POWER_SUPPLY_PROP_VOLTAGE_MIN_DESIGN,
	POWER_SUPPLY_PROP_VOLTAGE_MAX_DESIGN,
	POWER_SUPPLY_PROP_CAPACITY,
	POWER_SUPPLY_PROP_CAPACITY_LEVEL,
	POWER_SUPPLY_PROP_CHARGE_NOW,
	POWER_SUPPLY_PROP_CHARGE_FULL,
	POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN,
	POWER_SUPPLY_PROP_ENERGY_NOW,
	POWER_SUPPLY_PROP_ENERGY_FULL,
	POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN,
	POWER_SUPPLY_PROP_MODEL_NAME,
	POWER_SUPPLY_PROP_MANUFACTURER,
};

static const struct power_supply_desc max17048_battery_desc = {
	.name = "battery",
	.type = POWER_SUPPLY_TYPE_BATTERY,
	.get_property = max17048_get_property,
	.external_power_changed = power_supply_changed,
	.properties = max17048_battery_props,
	.num_properties = ARRAY_SIZE(max17048_battery_props),
};

/**
 * max17048_poll_fn() - Poll worker that watches SOC and status changes.
 * @ws: Embedded &struct work_struct inside &max17048.poll_work.
 *
 * Reads SOC and status. If either read fails, saved values stay the same
 * and a rate-limited warning is printed. The first good run saves
 * &max17048.last_soc and &max17048.last_status without sending
 * power_supply_changed(). Later runs send power_supply_changed() when SOC or
 * status changes. Every run queues the next poll after
 * %MAX17048_POLL_INTERVAL_MS.
 *
 * Context: Workqueue context; may sleep during I2C read.
 */
static void max17048_poll_fn(struct work_struct *ws)
{
	struct max17048 *battery = container_of(ws, struct max17048,
						poll_work.work);
	int status;
	int soc;
	int ret;

	soc = max17048_get_soc(battery);
	if (soc < 0) {
		dev_warn_ratelimited(battery->dev,
				     "Failed to poll SOC: %d\n", soc);
		goto requeue;
	}

	ret = max17048_eval_status(battery, &soc, &status);
	if (ret < 0) {
		dev_warn_ratelimited(battery->dev,
				     "Failed to poll CRATE: %d\n", ret);
		goto requeue;
	}

	if (battery->last_soc < 0 || battery->last_status < 0) {
		battery->last_soc = soc;
		battery->last_status = status;
		goto requeue;
	}

	if (soc != battery->last_soc || status != battery->last_status) {
		battery->last_soc = soc;
		battery->last_status = status;
		power_supply_changed(battery->battery);
	}

requeue:
	queue_delayed_work(system_power_efficient_wq, &battery->poll_work,
			   msecs_to_jiffies(MAX17048_POLL_INTERVAL_MS));
}

/**
 * max17048_cancel_poll() - devm cleanup helper to stop &max17048.poll_work.
 * @data: Pointer to &struct max17048 passed to devm_add_action_or_reset().
 *
 * Added after devm_power_supply_register() so remove or probe error stops
 * the poll work before unregistering the battery device.
 *
 * Context: Process context; may sleep waiting for the work to stop.
 */
static void max17048_cancel_poll(void *data)
{
	struct max17048 *battery = data;

	cancel_delayed_work_sync(&battery->poll_work);
}

/**
 * max17048_log_diag() - Print one probe-time info line about chip state.
 * @dev: Device used for dev_info() and dev_warn().
 * @regmap: Read-only regmap for the chip.
 * @version: Value already read from VERSION (0x08).
 *
 * Reads VRESET/ID (0x18), MODE (0x06, HibStat bit 12), HIBRT (0x0A), and
 * STATUS (0x1A, prints RI=1 or VR=1 when set). If a read fails, it prints a
 * warning and skips only that field. This helper never fails probe.
 *
 * Context: Process context during probe; may sleep during I2C read.
 */
static void max17048_log_diag(struct device *dev, struct regmap *regmap,
			      unsigned int version)
{
	unsigned int raw = 0;
	char buf[128];
	int pos;
	int ret;

	pos = scnprintf(buf, sizeof(buf), "MAX17048 ver 0x%04x", (u16)version);

	ret = regmap_read(regmap, MAX17048_VRESET_ID_REG, &raw);
	if (ret < 0) {
		dev_warn(dev, "Failed to read VRESET/ID: %d\n", ret);
	} else {
		unsigned int vreset_mv = ((raw >> MAX17048_VRESET_SHIFT) &
					  MAX17048_VRESET_MASK) *
					 MAX17048_VRESET_STEP_MV;
		unsigned int otp_id = raw & MAX17048_ID_MASK;

		pos += scnprintf(buf + pos, sizeof(buf) - pos,
				 ", vreset %u mV, id 0x%02x",
				 vreset_mv, otp_id);
	}

	ret = regmap_read(regmap, MAX17048_MODE_REG, &raw);
	if (ret < 0)
		dev_warn(dev, "Failed to read MODE: %d\n", ret);
	else
		pos += scnprintf(buf + pos, sizeof(buf) - pos,
				 ", hib=%u", !!(raw & MAX17048_MODE_HIBSTAT));

	ret = regmap_read(regmap, MAX17048_HIBRT_REG, &raw);
	if (ret < 0)
		dev_warn(dev, "Failed to read HIBRT: %d\n", ret);
	else
		pos += scnprintf(buf + pos, sizeof(buf) - pos,
				 ", hibrt 0x%04x", (u16)raw);

	ret = regmap_read(regmap, MAX17048_STATUS_REG, &raw);
	if (ret < 0) {
		dev_warn(dev, "Failed to read STATUS: %d\n", ret);
	} else {
		if (raw & MAX17048_STATUS_RI)
			pos += scnprintf(buf + pos, sizeof(buf) - pos, ", RI=1");
		if (raw & MAX17048_STATUS_VR)
			pos += scnprintf(buf + pos, sizeof(buf) - pos, ", VR=1");
	}

	dev_info(dev, "%s\n", buf);
}

/**
 * max17048_probe() - Set up a MAX17048 I2C fuel gauge device.
 * @client: I2C client for the MAX17048 chip.
 *
 * Allocates driver data, creates a read-only regmap, and reads VERSION (0x08)
 * to check that the chip answers. Then logs chip info and reads optional
 * design values (missing or bad values fall back to CM5 defaults; bad values
 * print a warning). Finally, registers the battery device, adds the stop
 * helper, and queues the first poll with delay %0.
 *
 * Context: Process context during probe; may sleep.
 * Return: %0 on success, or a negative errno. Uses dev_err_probe() for the
 *         VERSION read error so %-EPROBE_DEFER is handled cleanly.
 */
static int max17048_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct max17048 *battery;
	struct power_supply_config psycfg = {};
	unsigned int version = 0;
	int ret;

	battery = devm_kzalloc(dev, sizeof(*battery), GFP_KERNEL);
	if (!battery)
		return -ENOMEM;

	battery->dev = dev;
	battery->regmap = devm_regmap_init_i2c(client, &max17048_regmap_cfg);
	if (IS_ERR(battery->regmap))
		return PTR_ERR(battery->regmap);

	ret = regmap_read(battery->regmap, MAX17048_VERSION_REG, &version);
	if (ret < 0)
		return dev_err_probe(dev, ret, "Failed to read version\n");

	max17048_log_diag(dev, battery->regmap, version);

	ret = device_property_read_u32(dev, "charge-full-design-microamp-hours",
				       &battery->design_charge_uah);
	if (ret == -EINVAL) {
		battery->design_charge_uah = MAX17048_DEFAULT_CHARGE_UAH;
	} else if (ret || battery->design_charge_uah == 0 ||
		   battery->design_charge_uah > INT_MAX) {
		dev_warn(dev, "Invalid charge design capacity, using default\n");
		battery->design_charge_uah = MAX17048_DEFAULT_CHARGE_UAH;
	}

	ret = device_property_read_u32(dev, "energy-full-design-microwatt-hours",
				       &battery->design_energy_uwh);
	if (ret == -EINVAL) {
		battery->design_energy_uwh = MAX17048_DEFAULT_ENERGY_UWH;
	} else if (ret || battery->design_energy_uwh == 0 ||
		   battery->design_energy_uwh > INT_MAX) {
		dev_warn(dev, "Invalid energy design capacity, using default\n");
		battery->design_energy_uwh = MAX17048_DEFAULT_ENERGY_UWH;
	}

	i2c_set_clientdata(client, battery);
	psycfg.drv_data = battery;
	psycfg.fwnode = dev_fwnode(dev);

	battery->battery = devm_power_supply_register(dev, &max17048_battery_desc,
						      &psycfg);
	if (IS_ERR(battery->battery))
		return PTR_ERR(battery->battery);

	/* Register cancel action after power_supply so LIFO teardown is safe. */
	battery->last_soc = -1;
	battery->last_status = -1;
	INIT_DEFERRABLE_WORK(&battery->poll_work, max17048_poll_fn);
	ret = devm_add_action_or_reset(dev, max17048_cancel_poll, battery);
	if (ret < 0)
		return ret;

	/* Seed poll baseline immediately to avoid a 45s post-probe blind spot. */
	queue_delayed_work(system_power_efficient_wq, &battery->poll_work, 0);

	return 0;
}

/**
 * max17048_suspend() - System suspend callback.
 * @dev: MAX17048 I2C device.
 *
 * Stops &max17048.poll_work and waits for it to finish before suspend.
 * Only used when %CONFIG_PM_SLEEP is enabled.
 *
 * Context: Process context during suspend; may sleep.
 * Return: Always %0.
 */
static int max17048_suspend(struct device *dev)
{
	struct max17048 *battery = dev_get_drvdata(dev);

	cancel_delayed_work_sync(&battery->poll_work);
	return 0;
}

/**
 * max17048_resume() - System resume callback.
 * @dev: MAX17048 I2C device.
 *
 * Schedules &max17048.poll_work again with delay %0 to update battery state
 * after resume. Only used when %CONFIG_PM_SLEEP is enabled.
 *
 * Context: Process context during resume.
 * Return: Always %0.
 */
static int max17048_resume(struct device *dev)
{
	struct max17048 *battery = dev_get_drvdata(dev);

	queue_delayed_work(system_power_efficient_wq, &battery->poll_work, 0);
	return 0;
}

static DEFINE_SIMPLE_DEV_PM_OPS(max17048_pm_ops, max17048_suspend,
				max17048_resume);

static const struct i2c_device_id max17048_i2c_ids[] = {
	{ "max17048" },
	{ }
};
MODULE_DEVICE_TABLE(i2c, max17048_i2c_ids);

static const struct of_device_id max17048_of_ids[] = {
	{ .compatible = "hackberrypi,max17048-battery" },
	{ }
};
MODULE_DEVICE_TABLE(of, max17048_of_ids);

static struct i2c_driver max17048_driver = {
	.driver = {
		.name = "max17048",
		.of_match_table = max17048_of_ids,
		.pm = pm_sleep_ptr(&max17048_pm_ops),
	},
	.probe = max17048_probe,
	.id_table = max17048_i2c_ids,
};
module_i2c_driver(max17048_driver);

MODULE_DESCRIPTION("MAX17048 fuel gauge driver for HackberryPi CM5");
MODULE_LICENSE("GPL");
