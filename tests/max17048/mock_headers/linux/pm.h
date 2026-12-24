/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_PM_H
#define MOCK_LINUX_PM_H

struct device;

struct dev_pm_ops {
	int (*suspend)(struct device *dev);
	int (*resume)(struct device *dev);
};

#ifndef MOCK_CONFIG_PM_SLEEP
#define MOCK_CONFIG_PM_SLEEP 1
#endif

#if MOCK_CONFIG_PM_SLEEP
#define DEFINE_SIMPLE_DEV_PM_OPS(name, suspend_fn, resume_fn) \
	const struct dev_pm_ops name = { \
		.suspend = (suspend_fn), \
		.resume = (resume_fn), \
	}
#define pm_sleep_ptr(_ptr) (_ptr)
#else
#define DEFINE_SIMPLE_DEV_PM_OPS(name, suspend_fn, resume_fn) \
	const struct dev_pm_ops name __attribute__((unused)) = { \
		.suspend = (suspend_fn), \
		.resume = (resume_fn), \
	}
#define pm_sleep_ptr(_ptr) (NULL)
#endif

#endif
