/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_I2C_H
#define MOCK_LINUX_I2C_H

#include <linux/array_size.h>
#include <linux/err.h>
#include <linux/errno.h>
#include <linux/minmax.h>
#include <linux/mod_devicetable.h>
#include <linux/types.h>
#include <limits.h>
#include <stdlib.h>

#define GFP_KERNEL 0
#define I2C_FUNC_I2C 0x00000001U
#define I2C_FUNC_SMBUS_READ_BYTE 0x00020000U
#define I2C_FUNC_SMBUS_WRITE_BYTE 0x00040000U
#define I2C_FUNC_SMBUS_BYTE (I2C_FUNC_SMBUS_READ_BYTE | I2C_FUNC_SMBUS_WRITE_BYTE)
#define I2C_FUNC_SMBUS_READ_WORD_DATA 0x00200000U
#define I2C_FUNC_SMBUS_WRITE_WORD_DATA 0x00400000U
#define I2C_FUNC_SMBUS_WORD_DATA \
	(I2C_FUNC_SMBUS_READ_WORD_DATA | I2C_FUNC_SMBUS_WRITE_WORD_DATA)

struct fwnode_handle { int dummy; };
struct device_node { int dummy; };
struct dev_pm_ops;
struct device {
	struct device_node *of_node;
	struct fwnode_handle fwnode;
	void *driver_data;
};
struct i2c_adapter { int dummy; };
struct i2c_client { struct device dev; struct i2c_adapter *adapter; };
struct device_driver {
	const char *name;
	const struct of_device_id *of_match_table;
	const struct dev_pm_ops *pm;
};
struct i2c_driver {
	struct device_driver driver;
	int (*probe)(struct i2c_client *);
	const struct i2c_device_id *id_table;
};

static inline struct fwnode_handle *dev_fwnode(struct device *dev)
{
	return &dev->fwnode;
}

static inline void *dev_get_drvdata(const struct device *dev)
{
	return dev->driver_data;
}

static inline void dev_set_drvdata(struct device *dev, void *data)
{
	dev->driver_data = data;
}

static inline void *i2c_get_clientdata(const struct i2c_client *client)
{
	return dev_get_drvdata(&client->dev);
}

static inline void i2c_set_clientdata(struct i2c_client *client, void *data)
{
	dev_set_drvdata(&client->dev, data);
}

void *mock_devm_kzalloc(struct device *dev, size_t size, int flags);
#define devm_kzalloc mock_devm_kzalloc

int mock_devm_add_action_or_reset(struct device *dev, void (*action)(void *),
				  void *data);
#define devm_add_action_or_reset mock_devm_add_action_or_reset

#endif
