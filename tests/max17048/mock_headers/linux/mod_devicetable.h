/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_MOD_DEVICETABLE_H
#define MOCK_LINUX_MOD_DEVICETABLE_H

struct i2c_device_id { const char name[20]; };
struct of_device_id { const char *compatible; };

#endif
