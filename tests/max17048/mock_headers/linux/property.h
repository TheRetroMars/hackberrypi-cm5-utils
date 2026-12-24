/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_PROPERTY_H
#define MOCK_LINUX_PROPERTY_H

#include <linux/i2c.h>

int device_property_read_u32(const struct device *dev, const char *propname,
			     u32 *val);

#endif
