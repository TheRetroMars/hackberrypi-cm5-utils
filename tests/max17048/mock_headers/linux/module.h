/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_MODULE_H
#define MOCK_LINUX_MODULE_H

#define MODULE_DEVICE_TABLE(type, name)
#define module_i2c_driver(drv_sym) \
	static const void *const _mock_drv_##drv_sym __attribute__((unused)) = &(drv_sym)
#define MODULE_DESCRIPTION(desc)
#define MODULE_LICENSE(lic)

#endif
