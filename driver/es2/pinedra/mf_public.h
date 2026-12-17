/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
#ifndef MF_PUBLIC_H
#define MF_PUBLIC_H
struct sw_winsys;
struct pipe_screen;
struct pipe_screen *mf_create_screen(struct sw_winsys *);
#endif
