/* refresh.h - when the screen refreshes and what became of each frame (refresh.c) */
#ifndef PND_REFRESH_H
#define PND_REFRESH_H

#include <stdint.h>

#include "dev.h"

/* one frame's times (sdk/include/pinedra.h has the same for games) */
typedef struct {
    uint32_t frame;
    uint64_t swap_ns, done_ns, shown_ns, shown_refresh;
} pnd_gl_frame_times;

int pnd_gl_refresh_info(uint64_t *last_ns, uint32_t *period_ns, uint64_t *count);
int pnd_gl_frame_info(uint32_t frame, pnd_gl_frame_times *out);
int pnd_gl_wait_before_refresh(uint32_t usec);

/* the context's start and end (glue.c); the end joins the thread, before the device is closed */
void refresh_open(pnd_dev *d);
void refresh_close(void);
/* the program's swap called (its thread); the same swap's frame handed to the core, which draws it into the
 * framebuffer at BASE and writes FENCE when it is finished (the driver's thread, in the same order) */
void refresh_swap_called(void);
void refresh_frame_sent(uint32_t base, uint32_t fence);
/* 1 while the program places its frames with pnd_gl_wait_before_refresh (its last call half a second ago at most).
 * Frames shown in order (dev_in_order) then only cost it a refresh: one finished while the one before still waits is
 * shown a refresh later, and with a frame at every refresh that one stays ahead for good */
int refresh_paced(void);

/* set by glue.c: the screen waits for the frames (PND_VRR), so no refresh can be told in advance; and by
 * splash.c, in the driver's thread: the frames sent are the start animation's, not the program's */
extern _Atomic int refresh_varies, refresh_not_ours;

#endif
