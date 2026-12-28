/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* Textures, render targets and buffers: where texels lie (SPEC 5 and 7, P 8.2),
 * and the CPU's access to them. */
#include "mf_driver.h"
#include "mf_dxt.h"
#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif
#include <stdio.h>
#include "frontend/sw_winsys.h"
#include "util/format/u_format.h"
#include "util/format_srgb.h"
#include "util/u_inlines.h"
#include "util/u_memory.h"
#include "util/u_surface.h"
#include "util/u_transfer.h"
#include "pinedra_area.h"

bool
mf_gpu_format(enum pipe_format f, uint8_t *fmt, uint8_t *cpp)
{
   switch (f) {
   case PIPE_FORMAT_DXT1_RGB:
   case PIPE_FORMAT_DXT1_RGBA:
   case PIPE_FORMAT_DXT3_RGBA:
   case PIPE_FORMAT_DXT5_RGBA: /* kept decoded, as R8G8B8A8_UNORM */
   case PIPE_FORMAT_R8G8B8A8_UNORM:
   case PIPE_FORMAT_R8G8B8A8_SRGB:
   case PIPE_FORMAT_B8G8R8A8_UNORM:
   case PIPE_FORMAT_B8G8R8X8_UNORM:
   case PIPE_FORMAT_B8G8R8A8_SRGB:
   case PIPE_FORMAT_B8G8R8X8_SRGB:
      *fmt = FMT_8888;
      *cpp = 4;
      return true;
   case PIPE_FORMAT_B5G6R5_UNORM:
      *fmt = FMT_565;
      *cpp = 2;
      return true;
   case PIPE_FORMAT_A1B5G5R5_UNORM:
      *fmt = FMT_5551;
      *cpp = 2;
      return true;
   case PIPE_FORMAT_A4B4G4R4_UNORM:
      *fmt = FMT_4444;
      *cpp = 2;
      return true;
   case PIPE_FORMAT_L8_UNORM:
      *fmt = FMT_L8;
      *cpp = 1;
      return true;
   case PIPE_FORMAT_A8_UNORM:
      *fmt = FMT_A8;
      *cpp = 1;
      return true;
   case PIPE_FORMAT_L8A8_UNORM:
      *fmt = FMT_LA88;
      *cpp = 2;
      return true;
   default:
      return false;
   }
}

static size_t packed_at(const struct mf_resource *r, unsigned level,
                        unsigned layer, unsigned *stride);
static uint32_t
level_bytes(const struct mf_resource *r, unsigned l, bool rows,
            unsigned *stride)
{
   unsigned w = u_minify(r->base.width0, l), h = u_minify(r->base.height0, l),
            bw = r->cpp == 1   ? 8
                 : r->cpp == 2 ? 8
                               : 4,
            bh = r->cpp == 1 ? 8 : 4;
   if (rows) {
      *stride = MAX2(align(w, 16) * 4, r->pitch);
      return *stride * h;
   }
   *stride = DIV_ROUND_UP(w, bw) * 64;
   return *stride * DIV_ROUND_UP(h, bh); /* of a row of blocks */
}
uint32_t
mf_level(const struct mf_resource *r, unsigned level, unsigned layer,
         unsigned *stride)
{
   uint32_t a = r->addr, face = 0;
   unsigned s;
   if (layer) {
      for (unsigned l = 0; l <= r->base.last_level; l++)
         face += level_bytes(r, l, r->rows, &s);
      a += layer * face;
   }
   for (unsigned l = 0; l < level; l++)
      a += level_bytes(r, l, r->rows, &s);
   level_bytes(r, level, r->rows, stride);
   return a;
}

/* A 16-bit texture that is drawn to is kept in 32 bits: the GPU draws nothing
 * else. Rows of it, to and from the texture's own format: */
static void
wide(const struct mf_resource *r, uint8_t *a, uint8_t *q, int w, bool write)
{
   uint8_t t[MF_MAX_SIZE * 4];
   if (write) {
      util_format_read_4ub(r->base.format, t, 0, q, 0, 0, 0, w, 1);
      for (int x = 0; x < w; x++) {
         a[4 * x] = t[4 * x + 2];
         a[4 * x + 1] = t[4 * x + 1];
         a[4 * x + 2] = t[4 * x];
         a[4 * x + 3] = t[4 * x + 3];
      }
   } else {
      for (int x = 0; x < w; x++) {
         t[4 * x] = a[4 * x + 2];
         t[4 * x + 1] = a[4 * x + 1];
         t[4 * x + 2] = a[4 * x];
         t[4 * x + 3] = a[4 * x + 3];
      }
      util_format_write_4ub(r->base.format, t, 0, q, 0, 0, 0, w, 1);
   }
}

/* sRGB: the GPU cannot decode it. In blocks, for sampling, a texture holds the
   linear colours; in rows, to which the GPU draws, the bytes as GL has them.
   Dark tones lose steps: 8 bits are fewer there. Reading back gives a byte that
   decodes to the same value, and mostly the same byte */
static inline uint32_t
srgb(uint32_t c, bool decode)
{
   uint32_t o = c & 0xFF000000;
   for (int k = 0; k < 24; k += 8) {
      const uint8_t b = c >> k;
      o |= (uint32_t)(decode ? util_format_srgb_to_linear_8unorm(b)
                             : util_format_linear_to_srgb_8unorm(b))
           << k;
   }
   return o;
}

/* 4 x 4 pixels, rows at q, a block at a; swap: exchange red and blue. The GPU's
 * memory is not cached: whole blocks at once, since each read of it is a trip
 * to the DDR */
static inline void
block(uint8_t *restrict a, uint8_t *restrict q, unsigned pitch, bool write,
      bool swap)
{
#if defined(__ARM_NEON)
   const uint32x4_t ga = vdupq_n_u32(0xFF00FF00);
   uint32x4_t v[4];
   if (write)
      for (int k = 0; k < 4; k++)
         v[k] = vreinterpretq_u32_u8(vld1q_u8(q + k * pitch));
   else
      for (int k = 0; k < 4; k++)
         v[k] = vreinterpretq_u32_u8(vld1q_u8(a + k * 16));
   if (swap)
      for (int k = 0; k < 4; k++)
         v[k] = vbslq_u32(
            ga, v[k],
            vreinterpretq_u32_u16(vrev32q_u16(vreinterpretq_u16_u32(v[k]))));
   if (write)
      for (int k = 0; k < 4; k++)
         vst1q_u8(a + k * 16, vreinterpretq_u8_u32(v[k]));
   else
      for (int k = 0; k < 4; k++)
         vst1q_u8(q + k * pitch, vreinterpretq_u8_u32(v[k]));
#else
   for (int y = 0; y < 4; y++)
      for (int x = 0; x < 4; x++) {
         uint8_t *b = a + y * 16 + x * 4, *p = q + y * pitch + x * 4;
         uint32_t c;
         memcpy(&c, write ? p : b, 4);
         if (swap)
            c = (c & 0xFF00FF00) | (c >> 16 & 0xFF) | (c & 0xFF) << 16;
         memcpy(write ? b : p, &c, 4);
      }
#endif
}

/* a row of 32-bit colours with red and blue exchanged, to (write) or from the
 * GPU's memory at a: whole lines there, the exchange in cached memory */
static void
swapped(uint8_t *a, uint8_t *q, int w, bool write)
{
   uint32_t t[256];
   for (int x = 0; x < w; x += 256) {
      const int n = MIN2(w - x, 256);
      uint32_t *g = (uint32_t *)(a + 4 * x);
      uint8_t *p = q + 4 * x;
      if (write)
         memcpy(t, p, 4 * n);
      else
         memcpy(t, g, 4 * n);
      int k = 0;
#if defined(__ARM_NEON)
      for (; k + 4 <= n; k += 4) {
         const uint32x4_t v = vld1q_u32(t + k);
         vst1q_u32(t + k, vbslq_u32(vdupq_n_u32(0xFF00FF00), v,
                                    vreinterpretq_u32_u16(
                                       vrev32q_u16(vreinterpretq_u16_u32(v)))));
      }
#endif
      for (; k < n; k++)
         t[k] = (t[k] & 0xFF00FF00) | (t[k] >> 16 & 0xFF) | (t[k] & 0xFF) << 16;
      if (write)
         memcpy(g, t, 4 * n);
      else
         memcpy(p, t, 4 * n);
   }
}

/* a rectangle of one image between the GPU's memory and rows at p. The GPU's
 * memory holds 32-bit colours as BGRA in rows (as it draws them) and as RGBA in
 * blocks (as it samples them), whatever the format */
static void
copy(struct mf_screen *s, const struct mf_resource *r, unsigned level,
     unsigned layer, int x0, int y0, int w, int h, uint8_t *p, unsigned pitch,
     bool write)
{
   const bool coded = util_format_is_srgb(r->base.format);
   unsigned stride, cpp = r->cpp, bw = cpp == 4 ? 4 : 8, bh = cpp == 1 ? 8 : 4;
   uint8_t *base = s->mem + mf_level(r, level, layer, &stride);
   if (write) /* not by the GPU's frames: a clear map of it is wrong now */
      mf_cmap_forget(s, mf_frame_start(r, r->addr), r->bytes);
   if (write && mf_x8(r->base.format))
      for (int y = 0; y < h; y++)
         for (int x = 0; x < w; x++)
            p[(size_t)y * pitch + x * 4 + 3] = 255; /* see mf_x8() */
   const bool swap = (r->base.format == PIPE_FORMAT_R8G8B8A8_UNORM ||
                      r->base.format == PIPE_FORMAT_R8G8B8A8_SRGB ||
                      util_format_is_compressed(r->base.format)) == r->rows;
   if (!r->rows && cpp == 4 && !coded && !(x0 & 3) && !(y0 & 3) && w >= 4 &&
       h >= 4) {
      const int fw = w & ~3, fh = h & ~3;
      for (int y = 0; y < fh; y += 4)
         for (int x = 0; x < fw; x += 4)
            block(base + (y0 + y) / 4 * stride + (x0 + x) / 4 * 64,
                  p + (size_t)y * pitch + x * 4, pitch, write, swap);
      if (fw < w)
         copy(s, r, level, layer, x0 + fw, y0, w - fw, fh, p + fw * 4, pitch,
              write);
      if (fh < h)
         copy(s, r, level, layer, x0, y0 + fh, w, h - fh,
              p + (size_t)fh * pitch, pitch, write);
      return;
   }
   for (int y = 0; y < h; y++) {
      uint8_t *q = p + (size_t)y * pitch;
      unsigned v = y0 + y;
      if (r->rows) {
         uint8_t *a = base + v * stride + x0 * 4;
         if (cpp != 4) {
            wide(r, a, q, w, write);
            continue;
         }
         if (!swap) {
            if (write)
               memcpy(a, q, w * cpp);
            else
               memcpy(q, a, w * cpp);
            continue;
         }
         if (!coded) {
            swapped(a, q, w, write);
            continue;
         }
      }
      uint8_t *row =
         r->rows
            ? base + v * stride
            : base + v / bh * stride +
                 v % bh * bw * cpp; /* rows here: 32 bits that are swapped */
      for (int x = 0; x < w; x++, q += cpp) {
         unsigned u = x0 + x;
         uint8_t *a = r->rows ? row + u * 4 : row + u / bw * 64 + u % bw * cpp;
         if (cpp == 4) {
            uint32_t c;
            memcpy(&c, write ? q : a, 4);
            if (swap)
               c = (c & 0xFF00FF00) | (c >> 16 & 0xFF) | (c & 0xFF) << 16;
            if (coded)
               c = srgb(c, write);
            memcpy(write ? a : q, &c, 4);
         } else if (write)
            memcpy(a, q, cpp);
         else
            memcpy(q, a, cpp);
      }
   }
}

/* lost: of the images, counted through the levels of each layer, those whose
 * contents do not matter (a bit each) */
void
mf_layout(struct mf_context *c, struct mf_resource *r, bool rows,
          unsigned pitch, uint64_t lost)
{
   const unsigned n = r->base.array_size * (r->base.last_level + 1);
   uint8_t *t[6 * MF_LEVELS];
   uint32_t old = r->addr, was = r->bytes, size;
   const unsigned apart = r->pitch;
   if ((r->rows == rows && r->pitch == pitch) || r->cpp == 1 || r->frame_w)
      return; /* a window in a framebuffer keeps its place: mf_frame() */
   if (r->used == c->seq)
      mf_flush(c);
   mf_wait(c->screen, r->busy);
   for (int pass = 0; pass < 2; pass++) {
      for (unsigned k = 0; k < n; k++) {
         unsigned l = k % (r->base.last_level + 1),
                  w = u_minify(r->base.width0, l),
                  h = u_minify(r->base.height0, l);
         if (k < 64 && lost >> k & 1)
            continue;
         if (!pass)
            t[k] = MALLOC(w * h * r->cpp);
         copy(c->screen, r, l, k / (r->base.last_level + 1), 0, 0, w, h, t[k],
              w * r->cpp, pass);
         if (pass)
            FREE(t[k]);
      }
      if (pass)
         break;
      unsigned st;
      r->pitch = pitch;
      for (unsigned l = size = 0; l <= r->base.last_level; l++)
         size += level_bytes(r, l, rows, &st);
      if ((size *= r->base.array_size) > was ||
          r->cpp == 2) { /* 16 bits: twice the size, only while it is needed */
         uint32_t a = mf_alloc(c->screen, size);
         if (!a) {
            fprintf(stderr, "pinedra: out of memory\n");
            r->pitch = apart;
            for (unsigned k = 0; k < n; k++)
               if (k >= 64 || !(lost >> k & 1))
                  FREE(t[k]);
            return;
         }
         for (int k = 0; k < 2 && !r->dt; k++) { /* of the old size */
            mf_free(c->screen, r->other[k], was);
            r->other[k] = 0;
         }
         mf_free(c->screen, old, was);
         r->addr = a;
         r->bytes = size;
         memset(c->screen->mem + a, 0, size);
      }
      r->rows = rows;
   }
}

static void
drop(struct mf_screen *s, struct mf_store *m)
{
   if (!pipe_reference(&m->ref, NULL))
      return;
   if (m->spare) {
      simple_mtx_lock(&s->spare_lock);
      for (unsigned k = 0; k < ARRAY_SIZE(s->spares) && m; k++)
         if (!s->spares[k])
            s->spares[k] = m, m = NULL;
      simple_mtx_unlock(&s->spare_lock);
   }
   align_free(m);
}
static void *
take_spare(struct mf_screen *s)
{
   void *m = NULL;
   simple_mtx_lock(&s->spare_lock);
   for (unsigned k = 0; k < ARRAY_SIZE(s->spares) && !m; k++)
      if (s->spares[k])
         m = s->spares[k], s->spares[k] = NULL, s->spared++;
   simple_mtx_unlock(&s->spare_lock);
   return m;
}
void
mf_replace_storage(struct pipe_context *c, struct pipe_resource *to,
                   struct pipe_resource *from, unsigned rebinds, uint32_t mask,
                   uint32_t id) /* a buffer gets new memory while calls before
                                   this one still read the old */
{
   struct mf_resource *a = mf_resource(to), *b = mf_resource(from);
   struct mf_store *old = a->store;
   pipe_reference(NULL, &b->store->ref);
   a->store = b->store;
   a->data = b->data;
   drop(mf_screen(c->screen), old);
   util_idalloc_mt_free(&mf_screen(c->screen)->buffer_ids, id);
}
/* The screen's framebuffer for a window of w x h (fw, fh), as the OpenGL
   driver's area_layout() gives it (driver/src/gl_state.c), for the analog
   output, which spreads any framebuffer over the whole 4:3 screen:
   - A window of the CRT's visible area (PND_SAFE, else the core's OSD), 640 x
     480 or 320 x 240 reduced by it (the start script passes it): that size,
     the window unscaled in its middle, black around it.
   - A window wider than 4:3 (16:9: 640 x 360, 320 x 180), at most 640 wide: a
     4:3 framebuffer of its width, black above and below. PND_WIDE=0: none.
   - A window on end, at most 480 lines: a 4:3 framebuffer of its height, black
     at the sides. PND_PORTRAIT=0: none.
   HDMI's scaler keeps the shape too: it fits the framebuffer by its size. The
   window is drawn where it lies in the framebuffer (frame_off; rows the
   framebuffer's pitch apart, its left edge on 16 pixels, the GPU's 64 bytes),
   so the program's viewport, scissor and reads stay its own and nothing more
   is drawn; the borders are black once, when the memory is taken. The core
   shows the whole framebuffer: screen() in mf_screen.c.
   PND_240P=1: a framebuffer of 640 x 480 is shown as 640 x 240, every second
   line, which a 15 kHz CRT shows without interlace. Unlike the OpenGL driver
   the program's 480 lines are all drawn. Not done here: a 640 x 480 window
   drawn reduced into the area (the OpenGL driver's fallback). Returns whether
   the window is not the framebuffer as it is shown. */
static bool
mf_frame(const struct mf_screen *s, unsigned w, unsigned h, unsigned *fw,
         unsigned *fh)
{
   *fw = w, *fh = h;
   if (!s->hw)
      return false;
   bool area = false;
   for (unsigned k = 1; k <= 2 && pnd_area_on(s->area) && !area; k++)
      if (w == (unsigned)pnd_area_len(PND_AREA_W / k, s->area) &&
          h == (unsigned)pnd_area_len(PND_AREA_H / k, s->area))
         *fw = PND_AREA_W / k, *fh = PND_AREA_H / k, area = true;
   if (area)
      ;
   else if (s->wide && w * 3 > h * 4 && w <= PND_AREA_W)
      *fh = (w * 3 / 4 + 1) & ~1u;
   else if (s->portrait && h > w && h <= PND_AREA_H)
      *fw = (h * 4 / 3 + 1) & ~1u;
   return *fw != w || *fh != h ||
          (s->half && *fw == PND_AREA_W && *fh == PND_AREA_H);
}

static struct pipe_resource *
create_front(struct pipe_screen *ps, const struct pipe_resource *t,
             const void *front)
{
   struct mf_screen *s = mf_screen(ps);
   struct mf_resource *r = CALLOC_STRUCT(mf_resource);
   unsigned st;
   if (!r)
      return NULL;
   r->base = *t;
   pipe_reference_init(&r->base.reference, 1);
   r->base.screen = ps;
   threaded_resource_init(&r->base);
   if (t->target == PIPE_BUFFER) {
      const unsigned pages = DIV_ROUND_UP(t->width0, MF_PAGE);
      const size_t at = align64((uint64_t)t->width0 + 16 + 64, 4),
                   size = at + 4 * (size_t)pages;
      const bool any =
                    t->usage == PIPE_USAGE_STREAM || t->usage == PIPE_USAGE_STAGING,
                 spare = any && s->spare && t->width0 == MF_SPARE;
      uint8_t *m = spare ? take_spare(s) : NULL;
      if (!m)
         m = any ? align_malloc(size, 64) : align_calloc(size, 64);
      if (!m)
         goto bad;
      r->store = (struct mf_store *)m;
      memset(r->store, 0, sizeof *r->store);
      r->store->spare = spare;
      if (pages > 1) {
         r->store->pages = pages;
         r->store->page = memset(m + at, 0, 4 * (size_t)pages);
      }
      pipe_reference_init(&r->store->ref, 1);
      r->data = m + 64;
      r->store->gen = r->store->base =
         __atomic_add_fetch(&s->gens, 1, __ATOMIC_RELAXED);
      if (s->threaded)
         r->tc.buffer_id_unique = util_idalloc_mt_alloc(&s->buffer_ids);
      return &r->base;
   }
   if (!mf_gpu_format(t->format, &r->fmt, &r->cpp)) {
      r->cpp = 4;
      r->fmt = FMT_ROWS;
      r->rows = true;
   } /* depth and stencil */
   if (util_format_is_compressed(t->format) &&
       !(r->packed = CALLOC(packed_at(r, 0, 0, NULL), 1)))
      goto bad;
   if (t->bind &
       (PIPE_BIND_DISPLAY_TARGET | PIPE_BIND_SCANOUT | PIPE_BIND_SHARED)) {
      r->rows = true;
      r->dt = s->winsys->displaytarget_create(s->winsys, t->bind, t->format,
                                              t->width0, t->height0, 64, front,
                                              &r->dt_stride);
      if (!r->dt)
         goto bad;
      unsigned fw, fh;
      if (r->cpp == 4 && t->last_level == 0 && t->array_size == 1 &&
          mf_frame(s, t->width0, t->height0, &fw, &fh)) {
         r->frame_w = fw, r->frame_h = fh;
         r->pitch = align(fw, 16) * 4;
         r->frame_off = (fh - t->height0) / 2 * r->pitch +
                        ((fw - t->width0) / 2 & ~15u) * 4;
      }
   }
   for (int rows = 0; rows < (r->cpp == 4 ? 2 : 1); rows++) {
      uint64_t n = 0;
      for (unsigned l = 0; l <= t->last_level; l++)
         n += level_bytes(r, l, rows, &st);
      r->bytes = MAX2(r->bytes, n * t->array_size);
   }
   if (r->frame_w)
      r->bytes = r->frame_h * r->pitch;
   r->addr = mf_alloc(s, r->bytes);
   if (!r->addr)
      goto bad;
   memset(s->mem + r->addr, 0, r->bytes);
   r->addr += r->frame_off;
   return &r->base;
bad:
   fprintf(stderr, "pinedra: no memory for %s, %u x %u, %u levels, %u bytes\n",
           util_format_short_name(t->format), t->width0, t->height0,
           t->last_level + 1, r->bytes);
   if (r->dt)
      s->winsys->displaytarget_destroy(s->winsys, r->dt);
   FREE(r->packed);
   threaded_resource_deinit(&r->base);
   FREE(r);
   return NULL;
}
static struct pipe_resource *
create(struct pipe_screen *s, const struct pipe_resource *t)
{
   return create_front(s, t, NULL);
}
static bool
can_create(struct pipe_screen *s, const struct pipe_resource *t)
{
   struct mf_resource r = {.base = *t};
   uint64_t n = 0;
   unsigned st;
   if (!mf_gpu_format(t->format, &r.fmt, &r.cpp))
      r.cpp = 4;
   for (unsigned l = 0; l <= t->last_level; l++)
      n += level_bytes(&r, l, r.cpp == 4, &st);
   return n * t->array_size < mf_screen(s)->size / 2;
}
static void
destroy(struct pipe_screen *ps, struct pipe_resource *p)
{
   struct mf_screen *s = mf_screen(ps);
   struct mf_resource *r = mf_resource(p);
   if (r->dt)
      s->winsys->displaytarget_destroy(s->winsys, r->dt);
   if (r->store) {
      drop(s, r->store);
      if (r->tc.buffer_id_unique)
         util_idalloc_mt_free(&s->buffer_ids, r->tc.buffer_id_unique);
   } else
      mf_free(s, mf_frame_start(r, r->addr), r->bytes);
   threaded_resource_deinit(p);
   for (int k = 0; k < 2; k++)
      mf_free(s, mf_frame_start(r, r->other[k]), r->bytes);
   FREE(r->packed);
   FREE(r);
}
static struct pipe_resource *
from_handle(struct pipe_screen *s, const struct pipe_resource *t,
            struct winsys_handle *h, unsigned u)
{
   return NULL;
}
static bool
get_handle(struct pipe_screen *ps, struct pipe_context *c,
           struct pipe_resource *r, struct winsys_handle *h, unsigned u)
{
   struct mf_screen *s = mf_screen(ps);
   return mf_resource(r)->dt &&
          s->winsys->displaytarget_get_handle(s->winsys, mf_resource(r)->dt, h);
}
void
mf_init_screen_resources(struct pipe_screen *s)
{
   s->resource_create = create;
   s->resource_create_front = create_front;
   s->resource_destroy = destroy;
   s->resource_from_handle = from_handle;
   s->resource_get_handle = get_handle;
   s->can_create_resource = can_create;
}

/* ---- the CPU's access: always through a copy in rows ---- */
struct mf_transfer {
   union {
      struct pipe_transfer base;
      struct threaded_transfer tc;
   };
   uint8_t *copy;
};

/* S3TC: where an image's blocks lie in r->packed (levels in turn, each with all
 * its layers), and the bytes of a row of blocks; all images with NULL */
static size_t
packed_at(const struct mf_resource *r, unsigned level, unsigned layer,
          unsigned *stride)
{
   const enum pipe_format f = r->base.format;
   size_t at = 0;
   for (unsigned l = 0;; l++) {
      const unsigned st =
         util_format_get_stride(f, u_minify(r->base.width0, l));
      const size_t size =
         util_format_get_2d_size(f, st, u_minify(r->base.height0, l));
      if (l == level && stride) {
         *stride = st;
         return at + layer * size;
      }
      at += size * r->base.array_size;
      if (l == r->base.last_level && !stride)
         return at;
   }
}
/* a box of blocks between r->packed and q */
static void
packed_box(struct mf_resource *r, unsigned level, const struct pipe_box *b,
           uint8_t *q, unsigned stride, unsigned layer_stride, bool write)
{
   const enum pipe_format f = r->base.format;
   const unsigned bytes = util_format_get_stride(f, b->width),
                  rows = util_format_get_nblocksy(f, b->height),
                  x = util_format_get_stride(f, b->x),
                  y = b->y / util_format_get_blockheight(f);
   for (int z = 0; z < b->depth; z++) {
      unsigned st;
      uint8_t *a =
         r->packed + packed_at(r, level, b->z + z, &st) + (size_t)y * st + x;
      for (unsigned k = 0; k < rows; k++) {
         uint8_t *p = q + (size_t)z * layer_stride + (size_t)k * stride;
         if (write)
            memcpy(a + (size_t)k * st, p, bytes);
         else
            memcpy(p, a + (size_t)k * st, bytes);
      }
   }
}

static void *
map(struct pipe_context *pipe, struct pipe_resource *p, unsigned level,
    unsigned usage, const struct pipe_box *box, struct pipe_transfer **out)
{
   struct mf_context *c = mf_context(pipe);
   struct mf_resource *r = mf_resource(p);
   struct mf_transfer *t = CALLOC_STRUCT(mf_transfer);
   if (!t)
      return NULL;
   pipe_resource_reference(&t->base.resource, p);
   t->base.level = level;
   t->base.usage = usage;
   t->base.box = *box;
   *out = &t->base;
   if (r->data && usage & PIPE_MAP_WRITE) {
      struct mf_store *const m = r->store;
      const uint32_t gen =
         __atomic_add_fetch(&mf_screen(pipe->screen)->gens, 1, __ATOMIC_RELAXED);
      if (usage & PIPE_MAP_PERSISTENT)
         __atomic_store_n(&m->persistent, true, __ATOMIC_RELAXED);
      for (unsigned k = box->x / MF_PAGE;
           box->width && k < m->pages && k <= (box->x + box->width - 1u) / MF_PAGE; k++)
         __atomic_store_n(&m->page[k], gen, __ATOMIC_RELAXED);
      __atomic_store_n(&m->gen, gen, __ATOMIC_RELAXED);
   }
   if (r->data)
      return r->data + box->x; /* the draw module has read buffers by the end of
                                  each draw */
   if (c->open &&
       (usage & PIPE_MAP_WRITE ? r->used == c->seq : r->written == c->seq))
      mf_flush(c);
   if (usage & PIPE_MAP_READ ||
       !(usage & (PIPE_MAP_DISCARD_RANGE | PIPE_MAP_DISCARD_WHOLE_RESOURCE)))
      mf_wait(c->screen, r->drawn);
   const bool packed = util_format_is_compressed(
      p->format); /* S3TC: blocks, kept in r->packed and decoded in unmap() */
   t->base.stride = packed ? util_format_get_stride(p->format, box->width)
                           : box->width * r->cpp;
   t->base.layer_stride =
      packed ? util_format_get_2d_size(p->format, t->base.stride, box->height)
             : t->base.stride * box->height;
   const size_t n = (size_t)t->base.layer_stride * box->depth + 16;
   t->copy = MALLOC(n);
   if (!t->copy) {
      pipe_resource_reference(&t->base.resource, NULL);
      FREE(t);
      return NULL;
   }
   if (packed && r->packed)
      packed_box(r, level, box, t->copy, t->base.stride, t->base.layer_stride,
                 false);
   else if (!packed && (usage & PIPE_MAP_READ ||
                        !(usage & (PIPE_MAP_DISCARD_RANGE |
                                   PIPE_MAP_DISCARD_WHOLE_RESOURCE))))
      for (int z = 0; z < box->depth; z++)
         copy(c->screen, r, level, box->z + z, box->x, box->y, box->width,
              box->height, t->copy + z * t->base.layer_stride, t->base.stride,
              false);
   return t->copy;
}
/* Fills r->plain. The GPU's memory is slow to read, so the border of level 0
 * comes first: most textures end there */
void
mf_plain(struct mf_screen *s, struct mf_resource *r)
{
   struct mf_plain *p = &r->plain;
   const enum pipe_format f = r->base.format;
   p->asked = true;
   p->levels = p->comps = p->ones = 0;
   if (r->base.target != PIPE_TEXTURE_2D || util_format_is_compressed(f) ||
       r->written || r->drawn || r->dt || mf_is_depth(f) ||
       r->base.width0 > 512 || r->base.height0 > 512)
      return;
   uint8_t *raw = MALLOC(r->base.width0 * r->base.height0 * r->cpp),
           *a = MALLOC(r->base.width0 * r->base.height0 * 4);
   float box[4] = {1e9, 1e9, -1e9, -1e9};
   for (unsigned l = 0; raw && a && l <= r->base.last_level; l++) {
      const int w = u_minify(r->base.width0, l),
                h = u_minify(r->base.height0, l);
      unsigned same = l ? p->comps : 15;
      uint8_t first[4];
      if (!l) {
         copy(s, r, 0, 0, 0, 0, w, 1, raw, w * r->cpp, false);
         util_format_read_4ub(f, a, w * 4, raw, w * r->cpp, 0, 0, w, 1);
         memcpy(first, a, 4);
         for (int k = 0; k < 4; k++) {
            if (first[k] && first[k] != 255)
               same &= ~(1 << k);
            for (int x = 0; x < w; x++)
               if (a[4 * x + k] != first[k])
                  same &= ~(1 << k);
            if (first[k])
               p->ones |= 1 << k;
         }
         if (!same)
            break;
      }
      copy(s, r, l, 0, 0, 0, w, h, raw, w * r->cpp, false);
      util_format_read_4ub(f, a, w * 4, raw, w * r->cpp, 0, 0, w, h);
      unsigned edge = 0;
      int x0 = w, y0 = h, x1 = -1, y1 = -1;
#define DIFFERS(x, y, k)                                                       \
   (a[((y) * w + (x)) * 4 + (k)] != (p->ones >> (k) & 1 ? 255 : 0))
      for (int k = 0; k < 4; k++) {
         for (int x = 0; x < w; x++)
            edge |= (DIFFERS(x, 0, k) | DIFFERS(x, h - 1, k)) << k;
         for (int y = 0; y < h; y++)
            edge |= (DIFFERS(0, y, k) | DIFFERS(w - 1, y, k)) << k;
      }
      if (!l) {
         same &= ~edge;
         p->comps = same;
         if (!same)
            break;
      } else if (edge & same)
         break;
      for (int y = 0; y < h; y++)
         for (int x = 0; x < w; x++)
            for (int k = 0; k < 4; k++)
               if (same >> k & 1 && DIFFERS(x, y, k)) {
                  x0 = MIN2(x0, x);
                  x1 = MAX2(x1, x);
                  y0 = MIN2(y0, y);
                  y1 = MAX2(y1, y);
               }
#undef DIFFERS
      if (x1 >= 0) {
         box[0] = MIN2(box[0], (x0 - 1.f) / w);
         box[1] = MIN2(box[1], (y0 - 1.f) / h);
         box[2] = MAX2(box[2], (x1 + 2.f) / w);
         box[3] = MAX2(box[3], (y1 + 2.f) / h);
      } /* half a texel is the filter's, half for rounding */
      memcpy(p->box[l], box, sizeof box);
      p->levels = l + 1;
   }
   FREE(raw);
   FREE(a);
}

static void
unmap(struct pipe_context *pipe, struct pipe_transfer *p)
{
   struct mf_context *c = mf_context(pipe);
   struct mf_transfer *t = (struct mf_transfer *)p;
   struct mf_resource *r = mf_resource(p->resource);
   const struct pipe_box *b = &p->box;
   if (t->copy && p->usage & PIPE_MAP_WRITE) {
      if (c->open && r->used == c->seq)
         mf_flush(c);
      mf_wait(c->screen, r->busy);
      r->plain.asked = false;
      r->plain.levels = r->plain.draws = 0;
      const unsigned aw = align(b->width, 4), ah = align(b->height, 4);
      uint8_t *rgba = util_format_is_compressed(r->base.format)
                         ? MALLOC((size_t)aw * ah * 4)
                         : NULL; /* mf_dxt() writes whole blocks */
      for (int z = 0; z < b->depth; z++) {
         if (rgba)
            mf_dxt(r->base.format == PIPE_FORMAT_DXT1_RGB    ? 0
                   : r->base.format == PIPE_FORMAT_DXT1_RGBA ? 1
                   : r->base.format == PIPE_FORMAT_DXT3_RGBA ? 3
                                                             : 5,
                   rgba, aw * 4, t->copy + z * p->layer_stride, p->stride,
                   b->width, b->height);
         copy(c->screen, r, p->level, b->z + z, b->x, b->y, b->width, b->height,
              rgba ? rgba : t->copy + z * p->layer_stride,
              rgba ? aw * 4 : p->stride, true);
      }
      FREE(rgba);
      if (r->packed)
         packed_box(r, p->level, b, t->copy, p->stride, p->layer_stride, true);
   }
   FREE(t->copy);
   pipe_resource_reference(&p->resource, NULL);
   FREE(t);
}

/* 4 bytes a texel, each byte the rounded mean of 2 x 2 (the last row or column
 * taken twice where the size is odd) */
static void
halve(const uint8_t *a, int w, int h, uint8_t *o, int nw, int nh)
{
   for (int y = 0; y < nh; y++) {
      const uint8_t *r0 = a + (size_t)MIN2(2 * y, h - 1) * w * 4,
                    *r1 = a + (size_t)MIN2(2 * y + 1, h - 1) * w * 4;
      uint8_t *q = o + (size_t)y * nw * 4;
      int x = 0;
#if defined(__ARM_NEON)
      for (; x + 4 <= nw && 2 * x + 8 <= w; x += 4) {
         const uint32x4x2_t p = vld2q_u32((const uint32_t *)(r0 + 8 * x)),
                            r = vld2q_u32((const uint32_t *)(r1 + 8 * x));
         const uint8x16_t p0 = vreinterpretq_u8_u32(p.val[0]),
                          p1 = vreinterpretq_u8_u32(p.val[1]),
                          r0v = vreinterpretq_u8_u32(r.val[0]),
                          r1v = vreinterpretq_u8_u32(r.val[1]);
         const uint16x8_t lo = vaddq_u16(
                             vaddl_u8(vget_low_u8(p0), vget_low_u8(p1)),
                             vaddl_u8(vget_low_u8(r0v), vget_low_u8(r1v))),
                          hi = vaddq_u16(
                             vaddl_u8(vget_high_u8(p0), vget_high_u8(p1)),
                             vaddl_u8(vget_high_u8(r0v), vget_high_u8(r1v)));
         vst1q_u8(q + 4 * x,
                  vcombine_u8(vrshrn_n_u16(lo, 2), vrshrn_n_u16(hi, 2)));
      }
#endif
      for (; x < nw; x++) {
         const int x0 = MIN2(2 * x, w - 1) * 4, x1 = MIN2(2 * x + 1, w - 1) * 4;
         for (int k = 0; k < 4; k++)
            q[4 * x + k] =
               (r0[x0 + k] + r0[x1 + k] + r1[x0 + k] + r1[x1 + k] + 2) >> 2;
      }
   }
}

/* each level from the one before, averaging 2 x 2 texels */
static bool
mipmaps(struct pipe_context *pipe, struct pipe_resource *p, enum pipe_format f,
        unsigned base, unsigned last, unsigned first_layer, unsigned last_layer)
{
   struct mf_context *c = mf_context(pipe);
   struct mf_resource *r = mf_resource(p);
   uint8_t fmt, cpp;
   if (!mf_gpu_format(f, &fmt, &cpp) || util_format_is_compressed(f))
      return false;
   if (c->open && r->used == c->seq)
      mf_flush(c);
   mf_wait(c->screen, r->busy);
   r->plain.asked = false;
   r->plain.levels = r->plain.draws = 0;
   for (unsigned z = first_layer; z <= last_layer; z++) {
      int w = u_minify(p->width0, base), h = u_minify(p->height0, base);
      uint8_t *raw = MALLOC(w * h * 4), *a = MALLOC(w * h * 4);
      copy(c->screen, r, base, z, 0, 0, w, h, raw, w * cpp, false);
      if (r->rows && !base && last == p->last_level && p->array_size == 1 &&
          !util_format_is_srgb(p->format)) {
         mf_layout(c, r, false, 0, ~0ull);
         if (!r->rows)
            copy(c->screen, r, 0, 0, 0, 0, w, h, raw, w * cpp, true);
      } /* a render target that will now be read: to blocks at once */
      if (cpp == 4 &&
          util_format_is_rgba8_variant(util_format_description(f)) &&
          !util_format_is_srgb(f)) { /* bytes of four 8-bit channels: their
                                        order does not matter to a mean */
         for (unsigned l = base + 1; l <= last; l++) {
            int nw = u_minify(p->width0, l), nh = u_minify(p->height0, l);
            halve(raw, w, h, a, nw, nh);
            uint8_t *x = raw;
            raw = a;
            a = x;
            w = nw;
            h = nh;
            copy(c->screen, r, l, z, 0, 0, w, h, raw, w * cpp, true);
         }
         FREE(raw);
         FREE(a);
         continue;
      }
      util_format_read_4ub(f, a, w * 4, raw, w * cpp, 0, 0, w, h);
      for (unsigned l = base + 1; l <= last; l++) {
         int nw = u_minify(p->width0, l), nh = u_minify(p->height0, l);
         for (int y = 0; y < nh; y++)
            for (int x = 0; x < nw; x++)
               for (int k = 0; k < 4; k++) {
                  int x1 = MIN2(2 * x + 1, w - 1), y1 = MIN2(2 * y + 1, h - 1),
                      x0 = MIN2(2 * x, w - 1), y0 = MIN2(2 * y, h - 1);
                  raw[(y * nw + x) * 4 + k] =
                     (a[(y0 * w + x0) * 4 + k] + a[(y0 * w + x1) * 4 + k] +
                      a[(y1 * w + x0) * 4 + k] + a[(y1 * w + x1) * 4 + k] +
                      2) >>
                     2;
               }
         memcpy(a, raw, nw * nh * 4);
         w = nw;
         h = nh;
         util_format_write_4ub(f, a, w * 4, raw, w * cpp, 0, 0, w, h);
         copy(c->screen, r, l, z, 0, 0, w, h, raw, w * cpp, true);
      }
      FREE(raw);
      FREE(a);
   }
   return true;
}

static struct pipe_surface *
create_surface(struct pipe_context *pipe, struct pipe_resource *r,
               const struct pipe_surface *t)
{
   struct pipe_surface *s = CALLOC_STRUCT(pipe_surface);
   if (!s)
      return NULL;
   pipe_reference_init(&s->reference, 1);
   pipe_resource_reference(&s->texture, r);
   s->context = pipe;
   s->format = t->format;
   s->u = t->u;
   s->width = u_minify(r->width0, t->u.tex.level);
   s->height = u_minify(r->height0, t->u.tex.level);
   return s;
}
static void
surface_destroy(struct pipe_context *pipe, struct pipe_surface *s)
{
   pipe_resource_reference(&s->texture, NULL);
   FREE(s);
}
static void
clear_color(struct pipe_context *c, struct pipe_surface *s,
            const union pipe_color_union *v, unsigned x, unsigned y, unsigned w,
            unsigned h, bool cond)
{
   util_clear_render_target(c, s, v, x, y, w, h);
}
static void
clear_depth(struct pipe_context *c, struct pipe_surface *s, unsigned f,
            double d, unsigned st, unsigned x, unsigned y, unsigned w,
            unsigned h, bool cond)
{
   util_clear_depth_stencil(c, s, f, d, st, x, y, w, h);
}
static void
nothing(struct pipe_context *c, struct pipe_resource *r)
{
}

/* Consume client memory synchronously. Only handle formats whose native
 * units are exactly the tiled representation (apart from B/R exchange).
 * In particular, copy() writes alpha into its X8 input so it cannot be
 * given read-only client data for that format. */
static bool
mf_tile_format(enum pipe_format f)
{
   switch (f) {
   case PIPE_FORMAT_R8G8B8A8_UNORM:
   case PIPE_FORMAT_B8G8R8A8_UNORM:
   case PIPE_FORMAT_B5G6R5_UNORM:
   case PIPE_FORMAT_A1B5G5R5_UNORM:
   case PIPE_FORMAT_A4B4G4R4_UNORM:
   case PIPE_FORMAT_L8_UNORM:
   case PIPE_FORMAT_A8_UNORM:
   case PIPE_FORMAT_L8A8_UNORM:
      return true;
   default:
      return false;
   }
}

/* One tile is 64 bytes: eight 8-byte rows, or four 16-byte rows.
 * Both 16- and 32-bit formats can use the same 16-byte row kernel. */
static inline void
mf_tile_row(uint8_t *out, const uint8_t *src, unsigned stride,
            unsigned count, bool narrow, bool swap)
{
#if defined(__ARM_NEON)
   if (!swap) {
      for (; count >= 2; count -= 2) {
         if (count > 8)
            for (int k = 0; k < (narrow ? 8 : 4); k++)
               __builtin_prefetch(src + (size_t)k * stride +
                                  (narrow ? 64 : 128), 0, 1);
         uint8x16_t a[4], z[4];
         if (narrow) {
            for (int k = 0; k < 4; k++) {
               const uint8_t *q = src + (size_t)(k * 2) * stride;
               uint8x16_t r0 = vld1q_u8(q), r1 = vld1q_u8(q + stride);
               a[k] = vcombine_u8(vget_low_u8(r0), vget_low_u8(r1));
               z[k] = vcombine_u8(vget_high_u8(r0), vget_high_u8(r1));
            }
         } else {
            for (int k = 0; k < 4; k++) {
               const uint8_t *q = src + (size_t)k * stride;
               a[k] = vld1q_u8(q);
               z[k] = vld1q_u8(q + 16);
            }
         }
         for (int k = 0; k < 4; k++)
            vst1q_u8(out + k * 16, a[k]);
         for (int k = 0; k < 4; k++)
            vst1q_u8(out + 64 + k * 16, z[k]);
         out += 128;
         src += narrow ? 16 : 32;
      }
   }
#endif
   for (; count; count--) {
      if (narrow) {
         for (int k = 0; k < 8; k++)
            memcpy(out + k * 8, src + (size_t)k * stride, 8);
      } else {
         /* In the write direction block() only reads the rows. */
         block(out, (uint8_t *)src, stride, true, swap);
      }
      out += 64;
      src += narrow ? 8 : 16;
   }
}

static void
mf_tile_upload(struct pipe_context *pipe, struct pipe_resource *p,
               unsigned level, unsigned usage, const struct pipe_box *b,
               const void *data, unsigned stride, unsigned layer_stride)
{
   struct mf_context *c = mf_context(pipe);
   struct mf_resource *r = mf_resource(p);
   if (usage || p->target != PIPE_TEXTURE_2D || level > p->last_level ||
       r->rows || r->data || r->packed || p->nr_samples > 1 ||
       !mf_tile_format(p->format) || !data || b->z || b->depth != 1 ||
       b->x < 0 || b->y < 0 || b->width <= 0 || b->height <= 0 ||
       (unsigned)b->x + b->width > u_minify(p->width0, level) ||
       (unsigned)b->y + b->height > u_minify(p->height0, level) ||
       stride < (unsigned)b->width * r->cpp)
      goto fallback;

   /* As in discard map/unmap. A flush can change the layout. */
   if (c->open && r->used == c->seq)
      mf_flush(c);
   if (r->rows)
      goto fallback;
   mf_wait(c->screen, r->busy);
   r->plain.asked = false;
   r->plain.levels = r->plain.draws = 0;
   const int bw = r->cpp == 4 ? 4 : 8, bh = r->cpp == 1 ? 8 : 4;
   const int left = align(b->x, bw), right = (b->x + b->width) & -bw;
   const int top = align(b->y, bh), bottom = (b->y + b->height) & -bh;
   /* Existing copy() knows how to write fragments of tiles and never
    * changes the input of any whitelisted format. Keep the four strips
    * disjoint. Unaligned client rows are allowed. */
   uint8_t *q = (uint8_t *)data;
   if (right <= left || bottom <= top) {
      copy(c->screen, r, level, 0, b->x, b->y, b->width, b->height,
           q, stride, true);
      return;
   }
   unsigned row;
   uint8_t *base = c->screen->mem + mf_level(r, level, 0, &row);
   mf_cmap_forget(c->screen, mf_frame_start(r, r->addr), r->bytes);
   for (int y = top; y < bottom; y += bh) {
      const uint8_t *src = q + (size_t)(y - b->y) * stride +
                           (left - b->x) * r->cpp;
      mf_tile_row(base + (y / bh) * row + (left / bw) * 64, src, stride,
                  (right - left) / bw, bh == 8,
                  p->format == PIPE_FORMAT_B8G8R8A8_UNORM);
   }
   if (top > b->y)
      copy(c->screen, r, level, 0, b->x, b->y, b->width, top - b->y,
           q, stride, true);
   if (bottom < b->y + b->height)
      copy(c->screen, r, level, 0, b->x, bottom, b->width,
           b->y + b->height - bottom, q + (size_t)(bottom - b->y) * stride,
           stride, true);
   q += (size_t)(top - b->y) * stride;
   if (left > b->x)
      copy(c->screen, r, level, 0, b->x, top, left - b->x, bottom - top,
           q, stride, true);
   if (right < b->x + b->width)
      copy(c->screen, r, level, 0, right, top, b->x + b->width - right,
           bottom - top, q + (right - b->x) * r->cpp, stride, true);
   return;
fallback:
   u_default_texture_subdata(pipe, p, level, usage, b, data, stride,
                             layer_stride);
}

void
mf_init_context_resources(struct pipe_context *p)
{
   p->buffer_map = p->texture_map = map;
   p->buffer_unmap = p->texture_unmap = unmap;
   p->transfer_flush_region = u_default_transfer_flush_region;
   p->buffer_subdata = u_default_buffer_subdata;
   p->texture_subdata = u_default_texture_subdata;
   const char *tiles = getenv("PND_ES2_TILES");
   if (tiles && !strcmp(tiles, "1")) {
      p->texture_subdata = mf_tile_upload;
      fprintf(stderr, "Pinedra ES2 direct texture tiles enabled\n");
   }
   p->create_surface = create_surface;
   p->surface_destroy = surface_destroy;
   p->generate_mipmap = mipmaps;
   p->flush_resource = nothing;
   p->resource_copy_region = util_resource_copy_region;
   p->clear_texture = util_clear_texture;
   p->clear_render_target = clear_color;
   p->clear_depth_stencil = clear_depth;
}
