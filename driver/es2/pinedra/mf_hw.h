/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* The GPU in the FPGA. */
#ifndef MF_HW_H
#define MF_HW_H
#include <stdbool.h>
#include <stdint.h>
struct mf_hw;
struct mf_hw_info {
   uint8_t *mem;
   uint32_t base, size, level;
}; /* mem + a is what the GPU has at a, for a from base to base + size: the
      driver's memory. level: the core's, 3 or more has the dot product */
struct mf_hw *mf_hw_open(
   struct mf_hw_info *,
   const char **why); /* NULL: no such core, or another program has it */
void mf_hw_close(struct mf_hw *);
int mf_hw_osd(struct mf_hw *, int pulsed,
              uint64_t *w); /* the OSD's option word, or the word whose
                               bits flip as a line is chosen; 0: none */
int mf_hw_area(struct mf_hw *); /* the CRT visible area the core's OSD chose:
                                   percent, 0 for the whole screen */
void
mf_hw_part(struct mf_hw *, const uint32_t *words,
           unsigned n); /* without a fence: the rest of the frame follows */
uint32_t
mf_hw_submit(struct mf_hw *, const uint32_t *words,
             unsigned n); /* whole packets. Returns the number to wait for */
bool mf_hw_wait(struct mf_hw *,
                uint32_t number); /* false: the GPU does not answer */
bool mf_hw_done(struct mf_hw *, uint32_t number);
void mf_hw_vsync(struct mf_hw *,
                 unsigned n); /* waits until n refreshes of the screen began
                                 since the last call (at most 100 ms) */
void mf_hw_in_order(struct mf_hw *, bool on); /* the core's "in order" flag */
bool mf_hw_leave(struct mf_hw *, uint32_t base); /* waits while the screen the
                                                   vertical sync follows shows
                                                   the framebuffer at base (at
                                                   most 100 ms); true: it did */
int mf_hw_gone(void); /* 1 once the core is gone and the program was asked to
                         end */
void mf_hw_shown(struct mf_hw *h, unsigned width, unsigned height,
                 unsigned stride);     /* notes the size of the pictures for
                                          programs that read the screen */
void mf_hw_status(struct mf_hw *, uint32_t *frames,
                  uint32_t *cycles); /* frames finished since the core's start;
                                        cycles of the last one, at 100 MHz */
bool
mf_hw_overflow(struct mf_hw *); /* the bin heap was too small since the start */
struct pnd_dev *mf_hw_dev(struct mf_hw *); /* the device layer's (dev.h): the
                                              overlay reads the core with it */
#endif
