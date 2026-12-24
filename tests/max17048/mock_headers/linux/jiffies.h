/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_JIFFIES_H
#define MOCK_LINUX_JIFFIES_H

static inline unsigned long msecs_to_jiffies(const unsigned int m)
{
	return (unsigned long)m;
}

#endif
