/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_SPRINTF_H
#define MOCK_LINUX_SPRINTF_H

#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>

static inline int scnprintf(char *buf, size_t size, const char *fmt, ...)
{
	va_list ap;
	int i;

	if (!size)
		return 0;
	va_start(ap, fmt);
	i = vsnprintf(buf, size, fmt, ap);
	va_end(ap);
	if (i < 0)
		return 0;
	return (size_t)i >= size ? (int)(size - 1) : i;
}

#endif
