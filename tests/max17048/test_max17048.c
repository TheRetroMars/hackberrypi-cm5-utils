/* SPDX-License-Identifier: GPL-2.0-only */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../../src/max17048/hackberrypi-max17048.c"

#define MOCK_MAX_ALLOCS 16
#define MOCK_MAX_ACTIONS 8
#define MOCK_LOG_BUF_SIZE 512

#define EXPECT_TRUE(cond) do { \
	if (!(cond)) { \
		fprintf(stderr, "FAIL %s:%d: expected true: %s\n", \
			__FILE__, __LINE__, #cond); \
		return 1; \
	} \
} while (0)

#define EXPECT_EQ_INT(expected, actual) do { \
	long long _exp = (long long)(expected); \
	long long _act = (long long)(actual); \
	if (_exp != _act) { \
		fprintf(stderr, "FAIL %s:%d: expected %lld, got %lld (%s)\n", \
			__FILE__, __LINE__, _exp, _act, #actual); \
		return 1; \
	} \
} while (0)

#define EXPECT_STR_EQ(expected, actual) do { \
	if ((actual) == NULL || strcmp((expected), (actual)) != 0) { \
		fprintf(stderr, "FAIL %s:%d: expected \"%s\", got \"%s\"\n", \
			__FILE__, __LINE__, (expected), \
			(actual) ? (actual) : "(null)"); \
		return 1; \
	} \
} while (0)

#define EXPECT_STR_CONTAINS(haystack, needle) do { \
	if (strstr((haystack), (needle)) == NULL) { \
		fprintf(stderr, "FAIL %s:%d: expected \"%s\" to contain \"%s\"\n", \
			__FILE__, __LINE__, (haystack), (needle)); \
		return 1; \
	} \
} while (0)

#define EXPECT_STR_NOT_CONTAINS(haystack, needle) do { \
	if (strstr((haystack), (needle)) != NULL) { \
		fprintf(stderr, "FAIL %s:%d: expected \"%s\" not to contain \"%s\"\n", \
			__FILE__, __LINE__, (haystack), (needle)); \
		return 1; \
	} \
} while (0)

static struct workqueue_struct g_mock_wq;
struct workqueue_struct *system_power_efficient_wq = &g_mock_wq;

static struct {
	int kzalloc_fail;
	void *allocs[MOCK_MAX_ALLOCS];
	int alloc_count;
	int regmap_err;
	int has_regmap_cfg;
	struct regmap_config last_regmap_cfg;
	int psy_reg_err;
	int has_psy_desc;
	struct power_supply_desc last_psy_desc;
	int reg_err[0x20];
	u32 reg_val[0x20];
	int reg_reads[0x20];
	int invalid_reg_read;
	int seq_soc_idx;
	int seq_soc_len;
	u32 seq_soc[4];
	int use_seq_soc;
	const struct device *expected_dev;
	int has_charge_prop;
	int charge_prop_err;
	u32 charge_prop;
	int has_energy_prop;
	int energy_prop_err;
	u32 energy_prop;
	int unknown_prop_calls;
	int wrong_dev_calls;
	int seq_counter;
	int psy_reg_seq;
	int reg_calls;
	int add_action_err;
	int add_action_calls;
	int add_action_seq;
	void (*actions[MOCK_MAX_ACTIONS])(void *);
	void *action_data[MOCK_MAX_ACTIONS];
	int action_count;
	int queue_calls;
	int queue_seq;
	struct workqueue_struct *last_wq;
	struct delayed_work *last_dwork;
	unsigned long last_delay;
	int cancel_calls;
	struct delayed_work *last_cancel_dwork;
	int changed_calls;
	struct power_supply *last_changed_psy;
	int warn_count;
	char warn_buf[MOCK_LOG_BUF_SIZE];
	int info_count;
	char info_buf[MOCK_LOG_BUF_SIZE];
	int err_probe_count;
	int err_probe_last_err;
	char err_probe_buf[MOCK_LOG_BUF_SIZE];
	struct power_supply_config last_cfg;
	struct power_supply psy;
	struct regmap map;
} g_mock;

static void free_mock_allocs(void)
{
	int i;

	for (i = 0; i < g_mock.alloc_count; i++) {
		free(g_mock.allocs[i]);
		g_mock.allocs[i] = NULL;
	}
	g_mock.alloc_count = 0;
}

static void reset_mock(const struct device *dev)
{
	free_mock_allocs();
	memset(&g_mock, 0, sizeof(g_mock));
	g_mock.expected_dev = dev;
}

static void append_log(char *buf, size_t buf_size, const char *fmt, va_list ap)
{
	size_t len = strlen(buf);

	if (len + 1 >= buf_size)
		return;
	vsnprintf(buf + len, buf_size - len, fmt, ap);
}

void mock_dev_warn_log(const char *fmt, ...)
{
	va_list ap;

	g_mock.warn_count++;
	va_start(ap, fmt);
	append_log(g_mock.warn_buf, sizeof(g_mock.warn_buf), fmt, ap);
	va_end(ap);
}

void mock_dev_info_log(const char *fmt, ...)
{
	va_list ap;

	g_mock.info_count++;
	va_start(ap, fmt);
	append_log(g_mock.info_buf, sizeof(g_mock.info_buf), fmt, ap);
	va_end(ap);
}

int dev_err_probe(const struct device *dev, int err, const char *fmt, ...)
{
	va_list ap;

	(void)dev;
	g_mock.err_probe_count++;
	g_mock.err_probe_last_err = err;
	va_start(ap, fmt);
	append_log(g_mock.err_probe_buf, sizeof(g_mock.err_probe_buf), fmt, ap);
	va_end(ap);
	return err;
}

void *mock_devm_kzalloc(struct device *dev, size_t size, int flags)
{
	void *ptr;

	(void)dev;
	(void)flags;
	if (g_mock.kzalloc_fail)
		return NULL;
	if (g_mock.alloc_count >= MOCK_MAX_ALLOCS) {
		fprintf(stderr, "mock_devm_kzalloc: allocation table full\n");
		return NULL;
	}
	ptr = calloc(1, size);
	if (ptr)
		g_mock.allocs[g_mock.alloc_count++] = ptr;
	return ptr;
}

int mock_devm_add_action_or_reset(struct device *dev, void (*action)(void *),
				  void *data)
{
	(void)dev;
	g_mock.add_action_calls++;
	g_mock.add_action_seq = ++g_mock.seq_counter;
	if (g_mock.add_action_err) {
		action(data);
		return g_mock.add_action_err;
	}
	if (g_mock.action_count < MOCK_MAX_ACTIONS) {
		g_mock.actions[g_mock.action_count] = action;
		g_mock.action_data[g_mock.action_count] = data;
		g_mock.action_count++;
	}
	return 0;
}

bool queue_delayed_work(struct workqueue_struct *wq,
			struct delayed_work *dwork, unsigned long delay)
{
	g_mock.queue_calls++;
	g_mock.queue_seq = ++g_mock.seq_counter;
	g_mock.last_wq = wq;
	g_mock.last_dwork = dwork;
	g_mock.last_delay = delay;
	return true;
}

bool cancel_delayed_work_sync(struct delayed_work *dwork)
{
	g_mock.cancel_calls++;
	g_mock.last_cancel_dwork = dwork;
	return true;
}

void power_supply_changed(struct power_supply *psy)
{
	g_mock.changed_calls++;
	g_mock.last_changed_psy = psy;
}

struct regmap *devm_regmap_init_i2c(struct i2c_client *i2c,
				    const struct regmap_config *cfg)
{
	(void)i2c;
	g_mock.has_regmap_cfg = 1;
	g_mock.last_regmap_cfg = *cfg;
	if (g_mock.regmap_err)
		return ERR_PTR(g_mock.regmap_err);
	return &g_mock.map;
}

int regmap_read(struct regmap *map, unsigned int reg, unsigned int *val)
{
	(void)map;
	if (!g_mock.has_regmap_cfg ||
	    reg > g_mock.last_regmap_cfg.max_register ||
	    !g_mock.last_regmap_cfg.readable_reg ||
	    !g_mock.last_regmap_cfg.readable_reg(NULL, reg)) {
		g_mock.invalid_reg_read++;
		return -EIO;
	}
	g_mock.reg_reads[reg]++;
	if (g_mock.reg_err[reg])
		return g_mock.reg_err[reg];
	if (reg == MAX17048_SOC_REG && g_mock.use_seq_soc) {
		if (g_mock.seq_soc_idx >= g_mock.seq_soc_len) {
			fprintf(stderr, "mock regmap_read: seq_soc exhausted\n");
			return -ERANGE;
		}
		*val = g_mock.seq_soc[g_mock.seq_soc_idx++];
		return 0;
	}
	*val = g_mock.reg_val[reg];
	return 0;
}

int device_property_read_u32(const struct device *dev, const char *propname,
			     u32 *val)
{
	if (g_mock.expected_dev && dev != g_mock.expected_dev)
		g_mock.wrong_dev_calls++;
	if (strcmp(propname, "charge-full-design-microamp-hours") == 0) {
		if (g_mock.charge_prop_err)
			return g_mock.charge_prop_err;
		if (!g_mock.has_charge_prop)
			return -EINVAL;
		*val = g_mock.charge_prop;
		return 0;
	}
	if (strcmp(propname, "energy-full-design-microwatt-hours") == 0) {
		if (g_mock.energy_prop_err)
			return g_mock.energy_prop_err;
		if (!g_mock.has_energy_prop)
			return -EINVAL;
		*val = g_mock.energy_prop;
		return 0;
	}
	g_mock.unknown_prop_calls++;
	return -EINVAL;
}

struct power_supply *devm_power_supply_register(
	struct device *parent, const struct power_supply_desc *desc,
	const struct power_supply_config *cfg)
{
	(void)parent;
	g_mock.reg_calls++;
	g_mock.psy_reg_seq = ++g_mock.seq_counter;
	g_mock.has_psy_desc = 1;
	g_mock.last_psy_desc = *desc;
	g_mock.last_cfg = *cfg;
	if (g_mock.psy_reg_err)
		return ERR_PTR(g_mock.psy_reg_err);
	g_mock.psy.drv_data = cfg->drv_data;
	return &g_mock.psy;
}

static int check_regmap_and_psy_contract(void)
{
	static const unsigned int allowed[] = {
		0x02, 0x04, 0x06, 0x08, 0x0A, 0x16, 0x18, 0x1A,
	};
	static const unsigned int forbidden[] = {
		0x00, 0x01, 0x03, 0x05, 0x07, 0x09, 0x0C, 0x14,
		0x17, 0x19, 0x1C, 0x3E, 0x3F, 0x40, 0x7F, 0xFE,
	};
	static const enum power_supply_property expected_props[] = {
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
	size_t i;

	EXPECT_EQ_INT(1, g_mock.has_regmap_cfg);
	EXPECT_EQ_INT(8, g_mock.last_regmap_cfg.reg_bits);
	EXPECT_EQ_INT(2, g_mock.last_regmap_cfg.reg_stride);
	EXPECT_EQ_INT(16, g_mock.last_regmap_cfg.val_bits);
	EXPECT_EQ_INT(REGMAP_ENDIAN_BIG,
		      g_mock.last_regmap_cfg.val_format_endian);
	EXPECT_EQ_INT(0x1A, g_mock.last_regmap_cfg.max_register);
	EXPECT_EQ_INT(REGCACHE_NONE, g_mock.last_regmap_cfg.cache_type);
	EXPECT_TRUE(g_mock.last_regmap_cfg.readable_reg != NULL);
	EXPECT_TRUE(g_mock.last_regmap_cfg.writeable_reg != NULL);

	for (i = 0; i < ARRAY_SIZE(allowed); i++) {
		EXPECT_TRUE(g_mock.last_regmap_cfg.readable_reg(NULL,
								allowed[i]));
		EXPECT_TRUE(!g_mock.last_regmap_cfg.writeable_reg(NULL,
								  allowed[i]));
	}
	for (i = 0; i < ARRAY_SIZE(forbidden); i++) {
		EXPECT_TRUE(!g_mock.last_regmap_cfg.readable_reg(NULL,
								 forbidden[i]));
		EXPECT_TRUE(!g_mock.last_regmap_cfg.writeable_reg(NULL,
								  forbidden[i]));
	}

	EXPECT_EQ_INT(1, g_mock.has_psy_desc);
	EXPECT_STR_EQ("battery", g_mock.last_psy_desc.name);
	EXPECT_EQ_INT(POWER_SUPPLY_TYPE_BATTERY, g_mock.last_psy_desc.type);
	EXPECT_TRUE(g_mock.last_psy_desc.get_property == max17048_get_property);
	EXPECT_TRUE(g_mock.last_psy_desc.external_power_changed ==
		    power_supply_changed);
	EXPECT_EQ_INT(ARRAY_SIZE(expected_props),
		      g_mock.last_psy_desc.num_properties);
	for (i = 0; i < ARRAY_SIZE(expected_props); i++) {
		EXPECT_EQ_INT(expected_props[i],
			      g_mock.last_psy_desc.properties[i]);
	}
	EXPECT_EQ_INT(1, g_mock.alloc_count);
	EXPECT_TRUE(power_supply_get_drvdata(&g_mock.psy) == g_mock.allocs[0]);
	EXPECT_TRUE(max17048_driver.id_table != NULL);
	EXPECT_STR_EQ("max17048", max17048_driver.id_table[0].name);
	EXPECT_EQ_INT(0, g_mock.invalid_reg_read);
	EXPECT_EQ_INT(0, g_mock.unknown_prop_calls);
	EXPECT_EQ_INT(0, g_mock.wrong_dev_calls);
	return 0;
}

static int run_case(const char *name)
{
	struct i2c_adapter adap = {0};
	struct i2c_client client = {.adapter = &adap};
	union power_supply_propval val;
	int ret;

	reset_mock(&client.dev);

	if (strcmp(name, "probe_kzalloc_fail") == 0) {
		g_mock.kzalloc_fail = 1;
		EXPECT_EQ_INT(-ENOMEM, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.reg_calls);
		EXPECT_EQ_INT(0, g_mock.add_action_calls);
		EXPECT_EQ_INT(0, g_mock.queue_calls);
		return 0;
	}
	if (strcmp(name, "probe_no_i2c_func") == 0) {
		g_mock.regmap_err = -ENOTSUPP;
		EXPECT_EQ_INT(-ENOTSUPP, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.reg_calls);
		return 0;
	}
	if (strcmp(name, "probe_regmap_fail") == 0) {
		g_mock.regmap_err = -ENOMEM;
		EXPECT_EQ_INT(-ENOMEM, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.reg_calls);
		return 0;
	}
	if (strcmp(name, "probe_version_read_fail") == 0) {
		g_mock.reg_err[MAX17048_VERSION_REG] = -EIO;
		EXPECT_EQ_INT(-EIO, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.reg_calls);
		EXPECT_EQ_INT(1, g_mock.err_probe_count);
		EXPECT_EQ_INT(-EIO, g_mock.err_probe_last_err);
		return 0;
	}
	if (strcmp(name, "probe_no_defer") == 0) {
		g_mock.reg_err[MAX17048_VERSION_REG] = -EPROBE_DEFER;
		ret = max17048_probe(&client);
		EXPECT_EQ_INT(-EPROBE_DEFER, ret);
		EXPECT_EQ_INT(0, g_mock.reg_calls);
		EXPECT_EQ_INT(1, g_mock.err_probe_count);
		EXPECT_EQ_INT(-EPROBE_DEFER, g_mock.err_probe_last_err);
		return 0;
	}
	if (strcmp(name, "probe_register_fail") == 0) {
		static const int errs[] = { -EINVAL, -ENOMEM, -EEXIST };
		size_t i;

		for (i = 0; i < ARRAY_SIZE(errs); i++) {
			reset_mock(&client.dev);
			g_mock.psy_reg_err = errs[i];
			EXPECT_EQ_INT(errs[i], max17048_probe(&client));
			EXPECT_EQ_INT(0, g_mock.add_action_calls);
			EXPECT_EQ_INT(0, g_mock.queue_calls);
		}
		return 0;
	}
	if (strcmp(name, "probe_add_action_fail") == 0) {
		g_mock.add_action_err = -ENOMEM;
		EXPECT_EQ_INT(-ENOMEM, max17048_probe(&client));
		EXPECT_EQ_INT(1, g_mock.reg_calls);
		EXPECT_EQ_INT(1, g_mock.cancel_calls);
		EXPECT_EQ_INT(0, g_mock.queue_calls);
		return 0;
	}
	if (strcmp(name, "probe_contract") == 0) {
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(1, g_mock.reg_reads[MAX17048_VERSION_REG]);
		EXPECT_EQ_INT(1, g_mock.reg_reads[MAX17048_VRESET_ID_REG]);
		EXPECT_EQ_INT(1, g_mock.reg_reads[MAX17048_MODE_REG]);
		EXPECT_EQ_INT(1, g_mock.reg_reads[MAX17048_HIBRT_REG]);
		EXPECT_EQ_INT(1, g_mock.reg_reads[MAX17048_STATUS_REG]);
		EXPECT_TRUE(g_mock.psy_reg_seq < g_mock.add_action_seq);
		EXPECT_TRUE(g_mock.add_action_seq < g_mock.queue_seq);
		EXPECT_TRUE(g_mock.last_wq == system_power_efficient_wq);
		EXPECT_TRUE(g_mock.last_dwork != NULL &&
			    g_mock.last_dwork->deferrable);
		EXPECT_EQ_INT(0, g_mock.last_delay);
		return check_regmap_and_psy_contract();
	}
	if (strcmp(name, "probe_diag_log") == 0) {
		g_mock.reg_val[MAX17048_VERSION_REG] = 0x0012;
		g_mock.reg_val[MAX17048_VRESET_ID_REG] = 0x960C;
		g_mock.reg_val[MAX17048_MODE_REG] = 0x1000;
		g_mock.reg_val[MAX17048_HIBRT_REG] = 0x8030;
		g_mock.reg_val[MAX17048_STATUS_REG] = 0x01FF;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.warn_count);
		EXPECT_EQ_INT(1, g_mock.info_count);
		EXPECT_STR_CONTAINS(g_mock.info_buf, "ver 0x0012");
		EXPECT_STR_CONTAINS(g_mock.info_buf, "vreset 3000 mV");
		EXPECT_STR_CONTAINS(g_mock.info_buf, "id 0x0c");
		EXPECT_STR_CONTAINS(g_mock.info_buf, "hib=1");
		EXPECT_STR_CONTAINS(g_mock.info_buf, "hibrt 0x8030");
		EXPECT_STR_CONTAINS(g_mock.info_buf, "RI=1");
		EXPECT_STR_NOT_CONTAINS(g_mock.info_buf, "VR=1");

		reset_mock(&client.dev);
		g_mock.reg_val[MAX17048_VERSION_REG] = 0x0012;
		g_mock.reg_val[MAX17048_VRESET_ID_REG] = 0x7E0C;
		g_mock.reg_val[MAX17048_MODE_REG] = 0x0000;
		g_mock.reg_val[MAX17048_HIBRT_REG] = 0x0000;
		g_mock.reg_val[MAX17048_STATUS_REG] = 0x0800;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.warn_count);
		EXPECT_STR_CONTAINS(g_mock.info_buf, "vreset 2520 mV");
		EXPECT_STR_CONTAINS(g_mock.info_buf, "hib=0");
		EXPECT_STR_CONTAINS(g_mock.info_buf, "hibrt 0x0000");
		EXPECT_STR_CONTAINS(g_mock.info_buf, "VR=1");
		EXPECT_STR_NOT_CONTAINS(g_mock.info_buf, "RI=1");

		reset_mock(&client.dev);
		g_mock.reg_val[MAX17048_VERSION_REG] = 0x0012;
		g_mock.reg_err[MAX17048_VRESET_ID_REG] = -EIO;
		g_mock.reg_val[MAX17048_STATUS_REG] = 0x0100;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(1, g_mock.warn_count);
		EXPECT_EQ_INT(1, g_mock.info_count);
		EXPECT_STR_CONTAINS(g_mock.info_buf, "RI=1");

		reset_mock(&client.dev);
		g_mock.reg_val[MAX17048_VERSION_REG] = 0x0012;
		g_mock.reg_err[MAX17048_MODE_REG] = -EIO;
		g_mock.reg_val[MAX17048_HIBRT_REG] = 0x8030;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(1, g_mock.warn_count);
		EXPECT_EQ_INT(1, g_mock.info_count);
		EXPECT_STR_CONTAINS(g_mock.info_buf, "hibrt 0x8030");
		EXPECT_STR_NOT_CONTAINS(g_mock.info_buf, "hib=");

		reset_mock(&client.dev);
		g_mock.reg_val[MAX17048_VERSION_REG] = 0x0012;
		g_mock.reg_val[MAX17048_MODE_REG] = 0x1000;
		g_mock.reg_err[MAX17048_HIBRT_REG] = -EIO;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(1, g_mock.warn_count);
		EXPECT_EQ_INT(1, g_mock.info_count);
		EXPECT_STR_CONTAINS(g_mock.info_buf, "hib=1");
		EXPECT_STR_NOT_CONTAINS(g_mock.info_buf, "hibrt ");

		reset_mock(&client.dev);
		g_mock.reg_val[MAX17048_VERSION_REG] = 0x0012;
		g_mock.reg_val[MAX17048_VRESET_ID_REG] = 0x960C;
		g_mock.reg_err[MAX17048_STATUS_REG] = -EIO;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(1, g_mock.warn_count);
		EXPECT_EQ_INT(1, g_mock.info_count);
		EXPECT_STR_CONTAINS(g_mock.info_buf, "vreset 3000 mV");

		reset_mock(&client.dev);
		g_mock.reg_val[MAX17048_VERSION_REG] = 0x0012;
		g_mock.reg_err[MAX17048_VRESET_ID_REG] = -EIO;
		g_mock.reg_err[MAX17048_MODE_REG] = -EIO;
		g_mock.reg_err[MAX17048_HIBRT_REG] = -EIO;
		g_mock.reg_err[MAX17048_STATUS_REG] = -EIO;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(4, g_mock.warn_count);
		EXPECT_EQ_INT(1, g_mock.info_count);
		EXPECT_STR_CONTAINS(g_mock.info_buf, "ver 0x0012");
		return 0;
	}
	if (strcmp(name, "probe_dt_defaults") == 0) {
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.warn_count);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN, &val));
		EXPECT_EQ_INT(5000000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN, &val));
		EXPECT_EQ_INT(18500000, val.intval);
		return 0;
	}
	if (strcmp(name, "probe_dt_custom") == 0) {
		g_mock.has_charge_prop = 1;
		g_mock.charge_prop = 4000000;
		g_mock.has_energy_prop = 1;
		g_mock.energy_prop = 14800000;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.warn_count);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_FULL, &val));
		EXPECT_EQ_INT(4000000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN, &val));
		EXPECT_EQ_INT(4000000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_FULL, &val));
		EXPECT_EQ_INT(14800000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN, &val));
		EXPECT_EQ_INT(14800000, val.intval);
		return 0;
	}
	if (strcmp(name, "probe_dt_zero_fallback") == 0) {
		g_mock.has_charge_prop = 1;
		g_mock.charge_prop = 0;
		g_mock.has_energy_prop = 1;
		g_mock.energy_prop = 0;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(2, g_mock.warn_count);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN, &val));
		EXPECT_EQ_INT(5000000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN, &val));
		EXPECT_EQ_INT(18500000, val.intval);
		return 0;
	}
	if (strcmp(name, "probe_dt_overflow_fallback") == 0) {
		g_mock.has_charge_prop = 1;
		g_mock.charge_prop = (u32)INT_MAX + 1U;
		g_mock.has_energy_prop = 1;
		g_mock.energy_prop = (u32)INT_MAX + 1U;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(2, g_mock.warn_count);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN, &val));
		EXPECT_EQ_INT(5000000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN, &val));
		EXPECT_EQ_INT(18500000, val.intval);
		return 0;
	}
	if (strcmp(name, "probe_dt_limits") == 0) {
		g_mock.has_charge_prop = 1;
		g_mock.charge_prop = INT_MAX;
		g_mock.has_energy_prop = 1;
		g_mock.energy_prop = INT_MAX;
		g_mock.reg_val[MAX17048_SOC_REG] = 0x6400;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.warn_count);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_NOW, &val));
		EXPECT_EQ_INT(INT_MAX, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_NOW, &val));
		EXPECT_EQ_INT(INT_MAX, val.intval);

		reset_mock(&client.dev);
		g_mock.has_charge_prop = 1;
		g_mock.charge_prop = UINT_MAX;
		g_mock.has_energy_prop = 1;
		g_mock.energy_prop = UINT_MAX;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(2, g_mock.warn_count);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN, &val));
		EXPECT_EQ_INT(5000000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN, &val));
		EXPECT_EQ_INT(18500000, val.intval);

		reset_mock(&client.dev);
		g_mock.charge_prop_err = -EIO;
		g_mock.has_energy_prop = 1;
		g_mock.energy_prop = 14800000;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(1, g_mock.warn_count);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN, &val));
		EXPECT_EQ_INT(5000000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_FULL_DESIGN, &val));
		EXPECT_EQ_INT(14800000, val.intval);
		return 0;
	}
	if (strcmp(name, "static_and_energy_props") == 0) {
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_PRESENT, &val));
		EXPECT_EQ_INT(1, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ONLINE, &val));
		EXPECT_EQ_INT(1, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_TECHNOLOGY, &val));
		EXPECT_EQ_INT(POWER_SUPPLY_TECHNOLOGY_LIPO, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_VOLTAGE_MIN_DESIGN, &val));
		EXPECT_EQ_INT(2750000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_VOLTAGE_MAX_DESIGN, &val));
		EXPECT_EQ_INT(4200000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_MODEL_NAME, &val));
		EXPECT_STR_EQ("MAX17048", val.strval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_MANUFACTURER, &val));
		EXPECT_STR_EQ("Maxim Integrated", val.strval);
		g_mock.reg_val[MAX17048_SOC_REG] = 0x3200;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_NOW, &val));
		EXPECT_EQ_INT(9250000, val.intval);
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_FULL, &val));
		EXPECT_EQ_INT(18500000, val.intval);
		g_mock.reg_val[MAX17048_SOC_REG] = 0x00FF;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_NOW, &val));
		EXPECT_EQ_INT(0, val.intval);
		g_mock.reg_err[MAX17048_SOC_REG] = -EIO;
		EXPECT_EQ_INT(-EIO, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_ENERGY_NOW, &val));
		return 0;
	}
	if (strcmp(name, "capacity_level_matrix") == 0) {
		static const int socs[] = {
			0, 5, 6, 15, 16, 50, 94, 95, 98, 99, 100
		};
		static const int expected[] = {
			POWER_SUPPLY_CAPACITY_LEVEL_CRITICAL,
			POWER_SUPPLY_CAPACITY_LEVEL_CRITICAL,
			POWER_SUPPLY_CAPACITY_LEVEL_LOW,
			POWER_SUPPLY_CAPACITY_LEVEL_LOW,
			POWER_SUPPLY_CAPACITY_LEVEL_NORMAL,
			POWER_SUPPLY_CAPACITY_LEVEL_NORMAL,
			POWER_SUPPLY_CAPACITY_LEVEL_NORMAL,
			POWER_SUPPLY_CAPACITY_LEVEL_NORMAL,
			POWER_SUPPLY_CAPACITY_LEVEL_NORMAL,
			POWER_SUPPLY_CAPACITY_LEVEL_FULL,
			POWER_SUPPLY_CAPACITY_LEVEL_FULL,
		};
		size_t i;

		EXPECT_EQ_INT(0, max17048_probe(&client));
		for (i = 0; i < ARRAY_SIZE(socs); i++) {
			g_mock.reg_reads[MAX17048_SOC_REG] = 0;
			g_mock.reg_reads[MAX17048_CRATE_REG] = 0;
			g_mock.reg_val[MAX17048_SOC_REG] = (u32)socs[i] << 8;
			EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
				POWER_SUPPLY_PROP_CAPACITY_LEVEL, &val));
			EXPECT_EQ_INT(expected[i], val.intval);
			EXPECT_EQ_INT(1, g_mock.reg_reads[MAX17048_SOC_REG]);
			EXPECT_EQ_INT(0, g_mock.reg_reads[MAX17048_CRATE_REG]);
		}
		g_mock.reg_err[MAX17048_SOC_REG] = -EREMOTEIO;
		EXPECT_EQ_INT(-EREMOTEIO, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CAPACITY_LEVEL, &val));
		return 0;
	}
	if (strcmp(name, "vcell_conversion_and_edges") == 0) {
		EXPECT_EQ_INT(0, max17048_probe(&client));
		g_mock.reg_val[MAX17048_VCELL_REG] = 0x0000;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_VOLTAGE_NOW, &val));
		EXPECT_EQ_INT(0, val.intval);
		g_mock.reg_val[MAX17048_VCELL_REG] = 1;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_VOLTAGE_NOW, &val));
		EXPECT_EQ_INT(78, val.intval);
		g_mock.reg_val[MAX17048_VCELL_REG] = 8;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_VOLTAGE_NOW, &val));
		EXPECT_EQ_INT(625, val.intval);
		g_mock.reg_val[MAX17048_VCELL_REG] = 0xD230;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_VOLTAGE_NOW, &val));
		EXPECT_EQ_INT(4203750, val.intval);
		g_mock.reg_val[MAX17048_VCELL_REG] = 0xFFFF;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_VOLTAGE_NOW, &val));
		EXPECT_EQ_INT(5119921, val.intval);
		g_mock.reg_val[MAX17048_VCELL_REG] = 0x10000;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_VOLTAGE_NOW, &val));
		EXPECT_EQ_INT(0, val.intval);
		g_mock.reg_err[MAX17048_VCELL_REG] = -EIO;
		EXPECT_EQ_INT(-EIO, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_VOLTAGE_NOW, &val));
		return 0;
	}
	if (strcmp(name, "soc_and_charge_edges") == 0) {
		EXPECT_EQ_INT(0, max17048_probe(&client));
		g_mock.reg_val[MAX17048_SOC_REG] = 0x5EFF;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CAPACITY, &val));
		EXPECT_EQ_INT(94, val.intval);
		g_mock.reg_val[MAX17048_SOC_REG] = 0x65C6;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CAPACITY, &val));
		EXPECT_EQ_INT(100, val.intval);
		g_mock.reg_val[MAX17048_SOC_REG] = 0x10000;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CAPACITY, &val));
		EXPECT_EQ_INT(0, val.intval);
		g_mock.reg_val[MAX17048_SOC_REG] = 0x3200;
		EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_NOW, &val));
		EXPECT_EQ_INT(2500000, val.intval);
		g_mock.reg_err[MAX17048_SOC_REG] = -EREMOTEIO;
		EXPECT_EQ_INT(-EREMOTEIO, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CAPACITY, &val));
		EXPECT_EQ_INT(-EREMOTEIO, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_CHARGE_NOW, &val));
		return 0;
	}
	if (strcmp(name, "status_matrix_and_errors") == 0) {
		static const s16 crates[] = { -5, -4, 0, 4, 5 };
		static const int socs[] = { 0, 94, 95, 100 };
		size_t i;
		size_t j;

		EXPECT_EQ_INT(0, max17048_probe(&client));
		for (i = 0; i < ARRAY_SIZE(crates); i++) {
			for (j = 0; j < ARRAY_SIZE(socs); j++) {
				int exp;

				g_mock.reg_val[MAX17048_CRATE_REG] = (u16)crates[i];
				g_mock.reg_val[MAX17048_SOC_REG] = (u32)socs[j] << 8;
				if (crates[i] > 4)
					exp = POWER_SUPPLY_STATUS_CHARGING;
				else if (crates[i] < -4)
					exp = POWER_SUPPLY_STATUS_DISCHARGING;
				else if (socs[j] >= 95)
					exp = POWER_SUPPLY_STATUS_FULL;
				else
					exp = POWER_SUPPLY_STATUS_NOT_CHARGING;
				EXPECT_EQ_INT(0, max17048_get_property(&g_mock.psy,
					POWER_SUPPLY_PROP_STATUS, &val));
				EXPECT_EQ_INT(exp, val.intval);
			}
		}
		g_mock.reg_err[MAX17048_CRATE_REG] = -EIO;
		EXPECT_EQ_INT(-EIO, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_STATUS, &val));
		g_mock.reg_err[MAX17048_CRATE_REG] = 0;
		g_mock.reg_val[MAX17048_CRATE_REG] = 0;
		g_mock.reg_err[MAX17048_SOC_REG] = -EIO;
		EXPECT_EQ_INT(-EIO, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_STATUS, &val));
		return 0;
	}
	if (strcmp(name, "poll_work_lifecycle") == 0) {
		g_mock.reg_val[MAX17048_SOC_REG] = 0x5000;
		g_mock.reg_val[MAX17048_CRATE_REG] = 0;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_EQ_INT(0, g_mock.last_delay);

		/* First poll sets sentinel baseline without uevent. */
		g_mock.reg_reads[MAX17048_SOC_REG] = 0;
		g_mock.reg_reads[MAX17048_CRATE_REG] = 0;
		g_mock.last_dwork->work.func(&g_mock.last_dwork->work);
		EXPECT_EQ_INT(1, g_mock.reg_reads[MAX17048_SOC_REG]);
		EXPECT_EQ_INT(1, g_mock.reg_reads[MAX17048_CRATE_REG]);
		EXPECT_EQ_INT(0, g_mock.changed_calls);
		EXPECT_EQ_INT(2, g_mock.queue_calls);
		EXPECT_EQ_INT(MAX17048_POLL_INTERVAL_MS, g_mock.last_delay);

		/* Unchanged values emit no uevent. */
		g_mock.last_dwork->work.func(&g_mock.last_dwork->work);
		EXPECT_EQ_INT(0, g_mock.changed_calls);

		/* SOC-only change emits uevent. */
		g_mock.reg_val[MAX17048_SOC_REG] = 0x4F00;
		g_mock.last_dwork->work.func(&g_mock.last_dwork->work);
		EXPECT_EQ_INT(1, g_mock.changed_calls);
		EXPECT_TRUE(g_mock.last_changed_psy == &g_mock.psy);

		/* Status-only change emits uevent. */
		g_mock.reg_val[MAX17048_CRATE_REG] = 10;
		g_mock.last_dwork->work.func(&g_mock.last_dwork->work);
		EXPECT_EQ_INT(2, g_mock.changed_calls);

		/* SOC read failure is all-or-nothing and still requeues. */
		g_mock.reg_err[MAX17048_SOC_REG] = -EIO;
		g_mock.queue_calls = 0;
		g_mock.last_dwork->work.func(&g_mock.last_dwork->work);
		EXPECT_EQ_INT(2, g_mock.changed_calls);
		EXPECT_EQ_INT(1, g_mock.warn_count);
		EXPECT_EQ_INT(1, g_mock.queue_calls);
		g_mock.reg_err[MAX17048_SOC_REG] = 0;

		/* CRATE read failure is all-or-nothing and still requeues. */
		g_mock.reg_val[MAX17048_SOC_REG] = 0x4E00;
		g_mock.reg_err[MAX17048_CRATE_REG] = -EIO;
		g_mock.queue_calls = 0;
		g_mock.last_dwork->work.func(&g_mock.last_dwork->work);
		EXPECT_EQ_INT(2, g_mock.changed_calls);
		EXPECT_EQ_INT(2, g_mock.warn_count);
		EXPECT_EQ_INT(1, g_mock.queue_calls);
		g_mock.reg_err[MAX17048_CRATE_REG] = 0;

		/* Follow-up success proves last_soc was not updated on error. */
		g_mock.last_dwork->work.func(&g_mock.last_dwork->work);
		EXPECT_EQ_INT(3, g_mock.changed_calls);
		EXPECT_EQ_INT(2, g_mock.queue_calls);

		/* Teardown action cancels delayed_work. */
		EXPECT_EQ_INT(1, g_mock.action_count);
		g_mock.actions[0](g_mock.action_data[0]);
		EXPECT_EQ_INT(1, g_mock.cancel_calls);
		return 0;
	}
	if (strcmp(name, "pm_suspend_resume") == 0) {
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_TRUE(i2c_get_clientdata(&client) == g_mock.allocs[0]);
#if MOCK_CONFIG_PM_SLEEP
		EXPECT_TRUE(max17048_driver.driver.pm != NULL);
		EXPECT_EQ_INT(0, max17048_driver.driver.pm->suspend(&client.dev));
		EXPECT_EQ_INT(1, g_mock.cancel_calls);
		g_mock.queue_calls = 0;
		EXPECT_EQ_INT(0, max17048_driver.driver.pm->resume(&client.dev));
		EXPECT_EQ_INT(1, g_mock.queue_calls);
		EXPECT_EQ_INT(0, g_mock.last_delay);
#else
		EXPECT_TRUE(max17048_driver.driver.pm == NULL);
#endif
		return 0;
	}
	if (strcmp(name, "unknown_prop_and_fwnode") == 0) {
		struct device_node dn = {0};

		client.dev.of_node = &dn;
		EXPECT_EQ_INT(0, max17048_probe(&client));
		EXPECT_TRUE(g_mock.last_cfg.fwnode == &client.dev.fwnode);
		EXPECT_EQ_INT(-EINVAL, max17048_get_property(&g_mock.psy,
			POWER_SUPPLY_PROP_TEMP, &val));
		return 0;
	}

	fprintf(stderr, "unknown test case: %s\n", name);
	return 2;
}

static int run_all(void)
{
	static const char *const cases[] = {
		"probe_kzalloc_fail",
		"probe_no_i2c_func",
		"probe_regmap_fail",
		"probe_version_read_fail",
		"probe_no_defer",
		"probe_register_fail",
		"probe_add_action_fail",
		"probe_contract",
		"probe_diag_log",
		"probe_dt_defaults",
		"probe_dt_custom",
		"probe_dt_zero_fallback",
		"probe_dt_overflow_fallback",
		"probe_dt_limits",
		"static_and_energy_props",
		"capacity_level_matrix",
		"vcell_conversion_and_edges",
		"soc_and_charge_edges",
		"status_matrix_and_errors",
		"poll_work_lifecycle",
		"pm_suspend_resume",
		"unknown_prop_and_fwnode",
	};
	size_t i;

	for (i = 0; i < ARRAY_SIZE(cases); i++) {
		if (run_case(cases[i]) != 0) {
			fprintf(stderr, "FAILED case: %s\n", cases[i]);
			return 1;
		}
		printf("ok - %s\n", cases[i]);
	}
	return 0;
}

int main(int argc, char **argv)
{
	int rc;

	if (argc == 1 || (argc == 2 && strcmp(argv[1], "all") == 0))
		rc = run_all();
	else if (argc == 2)
		rc = run_case(argv[1]);
	else
		rc = 2;

	free_mock_allocs();
	return rc;
}
