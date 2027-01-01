/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* The GPU in the FPGA, through Pinedra's device layer (dev.c, dev_open_es2):
   the session and its claim, the ring, the fences, the screen's refreshes, and
   what happens when the core goes away or another program opens it, all as for
   the GL core's driver. The driver's own memory is the window after the ring,
   write-combined (dev_window_wc). */
#include "mf_hw.h"
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "cpu.h"
#include "dev.h"
#include "mf_rate.h"
#include "refresh.h"

enum {
   HEAP = PND_RING + 4 * PND_RING_WORDS,
   HEAP_END = PND_WINDOW + PND_WINDOW_SIZE,
   P_FENCE = 5
};
/* Where the picture on the screen lies is in the core's word 0x200C, but its
   size only in the descriptor of the last frame (0x180), and that is mostly a
   frame that is not shown. So it is noted in the driver's page, after the GL
   driver's words (fence, claim, reads' fence): "SHOW", width and height, bytes
   a row, pictures so far. The tag is 0 while the size changes and before the
   first picture. While the count stays the same, the picture on the screen is
   not drawn over. */
enum { SHOWN = PND_FENCE + 0x20, SHOW = 0x574F4853 };

struct mf_hw {
   pnd_dev *d;
   uint32_t seq;
   uint16_t blank;
   int in_order; /* dev_in_order as last set: 0 not yet, 1 off, 2 on */
};

static uint64_t
now(void)
{
   struct timespec t;
   clock_gettime(CLOCK_MONOTONIC, &t);
   return t.tv_sec * 1000000000ull + t.tv_nsec;
}
static volatile uint32_t *
word(struct mf_hw *h, uint32_t at)
{
   return dev_ptr(h->d, at);
}

void
mf_hw_part(struct mf_hw *h, const uint32_t *w, unsigned n)
{
   dev_direct_done(h->d);
   dev_submit(h->d, w, n);
}
uint32_t
mf_hw_submit(struct mf_hw *h, const uint32_t *w, unsigned n)
{
   const uint32_t f[3] = {P_FENCE << 24, PND_FENCE, ++h->seq};
   mf_hw_part(h, w, n);
   dev_submit(h->d, f, 3);
   return h->seq;
}
bool
mf_hw_done(struct mf_hw *h, uint32_t k)
{
   return (int32_t)(dev_fence_read(h->d) - k) >= 0;
}
bool
mf_hw_wait(struct mf_hw *h, uint32_t k)
{
   dev_fence_wait(h->d, k);
   return !dev_core_gone();
}
void
mf_hw_vsync(struct mf_hw *h, unsigned n)
{
   uint32_t r = 0;
   const uint64_t t = now();
   if (!dev_display(h->d, &r))
      return;
   while ((uint16_t)(r - h->blank) < n && now() - t < 100000000 &&
          dev_display(h->d, &r))
      nanosleep(&(struct timespec){0, 100000},
                NULL); /* no screen, no refreshes */
   h->blank = r;
}
/* The core holds a frame whose framebuffer is still on a screen (doc/CORE.md
   section 5, fb_hold in core_top.sv) by the frame's base, the one it draws at.
   A window in a framebuffer of its own (mf_frame() in mf_resource.c) is drawn
   at its place in the framebuffer, and the screen takes the framebuffer's
   start: the two never match, and nothing holds the frame. The driver then
   waits itself, before the frames of a picture go to the framebuffer that the
   screen the vertical sync follows may still show */
bool
mf_hw_leave(struct mf_hw *h, uint32_t base)
{
   const uint64_t t = now();
   bool waited = false;
   while (dev_display_base(h->d) == base && now() - t < 100000000 &&
          !dev_core_gone()) {
      nanosleep(&(struct timespec){0, 100000}, NULL);
      waited = true;
   }
   return waited;
}
/* frames with the vertical sync each shown, in order (doc/CORE.md section 5):
   a picture finished before the screen took the one before waits instead of
   replacing it. As the GL core's driver sets it (gl_draw.c) */
void
mf_hw_in_order(struct mf_hw *h, bool on)
{
   if (h->in_order == 1 + on)
      return;
   h->in_order = 1 + on;
   dev_in_order(h->d, on);
}
int
mf_hw_gone(void)
{
   return dev_core_gone();
}
void
mf_hw_shown(struct mf_hw *h, unsigned width, unsigned height, unsigned stride)
{
   volatile uint32_t *s = word(h, SHOWN);
   const uint32_t size = width | height << 16;
   s[3]++;
   if (s[0] == SHOW && s[1] == size && s[2] == stride)
      return;
   s[0] = 0;
   s[1] = size;
   s[2] = stride;
   __sync_synchronize();
   s[0] = SHOW;
}
void
mf_hw_status(struct mf_hw *h, uint32_t *frames, uint32_t *cycles)
{
   dev_status(h->d, frames, cycles);
}
bool
mf_hw_overflow(struct mf_hw *h)
{
   return dev_bin_overflow(h->d);
}
struct pnd_dev *
mf_hw_dev(struct mf_hw *h)
{
   return h->d;
}

struct mf_hw *
mf_hw_open(struct mf_hw_info *i, const char **why)
{
   struct mf_hw *h = calloc(1, sizeof *h);
   if (!h)
      return NULL;
   *why = "no core of the OpenGL ES 2.0 profile, or no session with it (the "
          "reason is above)";
   if (!(h->d = dev_open_es2(0)))
      goto bad;
   *why = "the core is too old: it has no derivatives (level 2)";
   if (dev_es2_level(h->d) < 2)
      goto bad;
   *why = "no write-combined mapping of the core's memory (/dev/fb0)";
   uint8_t *w = dev_window_wc(h->d);
   if (!w)
      goto bad;
   *(volatile uint32_t *)dev_ptr(h->d, SHOWN) = 0;
   i->mem = w - PND_WINDOW;
   i->base = HEAP;
   i->size = HEAP_END - HEAP;
   i->level = dev_es2_level(h->d);
   /* The ARM's clock while the program runs, as the GL core's driver sets it
      (cpu.c: Pinedra Collection's Processor clock for its games, PND_CPU_FORCE,
      PND_CPU_MHZ); back at the program's end, and when the core is lost, where
      no exit handler may run */
   cpu_clock_start();
   dev_on_leave = cpu_clock_end;
   mf_rate_open(h->d); /* PND_HZ, PND_VRR, the TV's game mode */
   refresh_open(h->d);
   return h;
bad:
   mf_hw_close(h);
   return NULL;
}
int
mf_hw_area(struct mf_hw *h)
{
   return dev_osd_area(h->d);
}
int
mf_hw_osd(struct mf_hw *h, int pulsed, uint64_t *w)
{
   return dev_osd_word(h->d, pulsed, w);
}
void
mf_hw_close(struct mf_hw *h)
{
   if (!h)
      return;
   refresh_close(); /* its thread reads the device */
   if (h->d && !dev_core_gone())
      mf_rate_close();
   if (h->d && h->in_order == 2 && !dev_core_gone())
      dev_in_order(h->d, false); /* the next program starts without it */
   if (h->d)
      dev_close(h->d);
   free(h);
}
