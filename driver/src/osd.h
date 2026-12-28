/* osd.h - a game's own lines in MiSTer's OSD (osd.c) */
#ifndef PND_OSD_H
#define PND_OSD_H

#include <stdint.h>

/* glue.c: the OSD's option word (WHICH 0: the control block's 0x2010) or the word of its pulsed lines
 * (1: 0x2018) as the core has it now, into *W; 0 without a core (no context yet, emulation) */
int pnd_osd_word(int which, uint64_t *w);

/* the two calls (osd.c says what they give; sdk/include/pinedra.h has them for games). The ES2 core's driver
 * is built with osd.c too: its pnd_osd_word and its names for the calls are in driver/es2/pinedra/mf_screen.c */
int pnd_gl_osd_value(const char *name);
int pnd_gl_osd_pressed(const char *name);

#endif
