/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_WORKQUEUE_H
#define MOCK_LINUX_WORKQUEUE_H

#include <stdbool.h>

struct workqueue_struct { int dummy; };
struct work_struct {
	void (*func)(struct work_struct *ws);
};
struct delayed_work {
	struct work_struct work;
	bool deferrable;
};

extern struct workqueue_struct *system_power_efficient_wq;

#define INIT_DEFERRABLE_WORK(dwork, fn) \
	do { \
		(dwork)->work.func = (fn); \
		(dwork)->deferrable = true; \
	} while (0)

bool queue_delayed_work(struct workqueue_struct *wq,
			struct delayed_work *dwork, unsigned long delay);
bool cancel_delayed_work_sync(struct delayed_work *dwork);

#endif
