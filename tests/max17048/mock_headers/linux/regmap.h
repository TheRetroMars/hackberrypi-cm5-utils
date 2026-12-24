/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_REGMAP_H
#define MOCK_LINUX_REGMAP_H

#include <linux/i2c.h>

enum regmap_endian { REGMAP_ENDIAN_BIG = 1 };
enum regcache_type { REGCACHE_NONE = 0 };
struct regmap { int dummy; };

struct regmap_config {
	int reg_bits;
	int reg_stride;
	int val_bits;
	enum regmap_endian val_format_endian;
	unsigned int max_register;
	bool (*writeable_reg)(struct device *dev, unsigned int reg);
	bool (*readable_reg)(struct device *dev, unsigned int reg);
	enum regcache_type cache_type;
};

struct regmap *devm_regmap_init_i2c(struct i2c_client *i2c,
				    const struct regmap_config *config);
int regmap_read(struct regmap *map, unsigned int reg, unsigned int *val);

#endif
