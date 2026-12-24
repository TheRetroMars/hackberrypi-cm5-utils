/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef MOCK_LINUX_MINMAX_H
#define MOCK_LINUX_MINMAX_H

#define min(x, y) ({ \
	__typeof__(x) _min_x = (x); \
	__typeof__(y) _min_y = (y); \
	(void)(&_min_x == &_min_y); \
	_min_x < _min_y ? _min_x : _min_y; \
})

#endif
