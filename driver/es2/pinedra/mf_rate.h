/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* The screen's rate: PND_HZ, PND_VRR and the TV's game mode (mf_rate.c) */
#ifndef MF_RATE_H
#define MF_RATE_H
#include "dev.h"
int mf_rate_hz(void);           /* PND_HZ's frames a second, 0 without it */
void mf_rate_open(pnd_dev *);   /* with the core's session */
void mf_rate_tick(void);        /* after each picture shown */
void mf_rate_close(void);       /* before the session ends */
#endif
