/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_ERR_H
#define MOCK_LINUX_ERR_H

#include <stdint.h>

#define IS_ERR(ptr) ((uintptr_t)(ptr) >= (uintptr_t)-4095)
#define PTR_ERR(ptr) ((long)(intptr_t)(ptr))
#define ERR_PTR(err) ((void *)(intptr_t)(err))

#endif
