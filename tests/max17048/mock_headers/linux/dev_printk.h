/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_DEV_PRINTK_H
#define MOCK_LINUX_DEV_PRINTK_H

struct device;

void mock_dev_warn_log(const char *fmt, ...);
void mock_dev_info_log(const char *fmt, ...);
int dev_err_probe(const struct device *dev, int err, const char *fmt, ...);

#define dev_warn(dev, fmt, ...) \
	do { (void)(dev); mock_dev_warn_log((fmt), ##__VA_ARGS__); } while (0)
#define dev_warn_ratelimited(dev, fmt, ...) \
	do { (void)(dev); mock_dev_warn_log((fmt), ##__VA_ARGS__); } while (0)
#define dev_info(dev, fmt, ...) \
	do { (void)(dev); mock_dev_info_log((fmt), ##__VA_ARGS__); } while (0)

#endif
