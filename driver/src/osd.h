/* osd.h - a game's own lines in MiSTer's OSD (osd.c) */
#ifndef PND_OSD_H
#define PND_OSD_H

#include <stdint.h>

/* glue.c: the OSD's option word (WHICH 0: the control block's 0x2010) or the word of its pulsed lines
 * (1: 0x2018) as the core has it now, into *W; 0 without a core (no context yet, emulation) */
int pnd_osd_word(int which, uint64_t *w);

#endif
