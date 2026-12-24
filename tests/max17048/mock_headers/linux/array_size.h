/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_ARRAY_SIZE_H
#define MOCK_LINUX_ARRAY_SIZE_H

#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))

#endif
