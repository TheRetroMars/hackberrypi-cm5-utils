/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_MATH64_H
#define MOCK_LINUX_MATH64_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static inline uint64_t div_u64(uint64_t dividend, uint32_t divisor)
{
	if (divisor == 0) {
		fprintf(stderr, "mock div_u64: division by zero\n");
		abort();
	}
	return dividend / divisor;
}

#endif
