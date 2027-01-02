/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* State, and frames: what is drawn to one target is collected as packets and
 * run at the end (SPEC 7, P 7). */
#include <math.h>
#include <stdio.h>
#ifdef __ARM_NEON
#include <arm_neon.h>
#endif
#include "draw/draw_vs.h"
#include "nir/nir_to_tgsi.h"
#include "tgsi/tgsi_dump.h"
#include "tgsi/tgsi_parse.h"
#include "tgsi/tgsi_scan.h"
#include "util/format/u_format.h"
#include "util/os_time.h"
#include "util/u_blitter.h"
#include "util/u_draw.h"
#include "util/u_framebuffer.h"
#include "util/u_helpers.h"
#include "util/u_inlines.h"
#include "util/u_memory.h"
#include "util/u_prim.h"
#include "util/u_surface.h"
#include "util/u_upload_mgr.h"
#include "mf_driver.h"
#if defined(__ARM_NEON) && defined(__arm__)
#include "mf_math.h"
#else
static inline int32_t
mf_round(float x)
{
   return lrintf(x);
}
static inline int32_t
mf_roundd(double x)
{
   return lrint(x);
}
#endif

enum {
   SCISSOR_MIN,
   SCISSOR_MAX,
   CULL,
   DEPTH,
   OFFSET_FACTOR,
   OFFSET_UNITS,
   STENCIL_FUNC,
   STENCIL_OP,
   BLEND = 9,
   BLEND_COLOR,
   COLOR_MASK = 12,
   CLEAR_COLOR = 0x18,
   CLEAR_DEPTH,
   CLEAR_STENCIL,
   SHADER_PROG = 0x40,
   SHADER_SIZE,
   SHADER_UNI,
   VARYING_SIZE,
   WINDOW,
   STENCIL_FUNC_BACK,
   STENCIL_OP_BACK,
   BLEND_ALPHA
};
enum {
   P_SET_REG = 1,
   P_DRAW,
   P_CLEAR,
   P_FRAME_END,
   P_FENCE,
   P_BIND_TEXTURE,
   P_SET_FB,
   P_SET_DEPTH,
   P_SET_CLEAR_MAP,
   P_VERTS
};
enum {
   VARYINGS = 0x10
}; /* DRAW's vertex format: this plus the number of varyings */
enum {
   DISCARD = MF_DISCARD,
   OFFSCREEN = MF_OFFSCREEN,
   KEEP_DEPTH = MF_KEEP_DEPTH,
   LOAD_DEPTH = MF_LOAD_DEPTH
};
enum { ARENA = 8 << 20 };

static void
word(struct mf_context *c, uint32_t w)
{
   if (c->ncmd == c->cmd_room) {
      c->cmd_room = c->cmd_room ? 2 * c->cmd_room : 4096;
      c->cmd = realloc(c->cmd, 4 * c->cmd_room);
   }
   c->cmd[c->ncmd++] = w;
}
static unsigned
slot(unsigned r)
{
   return r & 0x40 ? r - 0x20 : r;
} /* registers 0x00 to 0x1F and 0x40 to 0x47, without the gap */
static void
reg(struct mf_context *c, unsigned r, uint32_t v)
{
   const unsigned k = slot(r);
   if (c->known >> k & 1 && c->regs[k] == v)
      return;
   c->known |= 1ull << k;
   c->regs[k] = v;
   c->changed = true;
   word(c, P_SET_REG << 24 | r);
   word(c, v);
}
static bool
fits(const struct mf_context *c) /* the target, in the GPU's list of tiles */
{
   return c->fb.width <= MF_MAX_SIDE && c->fb.height <= MF_MAX_SIDE &&
          DIV_ROUND_UP(c->fb.width, 32) * DIV_ROUND_UP(c->fb.height, 32) <=
             MF_MAX_TILES;
}
static uint32_t
arena(struct mf_context *c, unsigned n)
{
   uint32_t a = c->arena + c->arena_used;
   c->arena_used += align(n, 64);
   return a;
}
static uint32_t
f2u(float f)
{
   uint32_t u;
   memcpy(&u, &f, 4);
   return u;
}

static void
use(struct mf_context *c,
    struct mf_resource *r) /* memory must stay until the GPU has read it */
{
   if (r->used == c->seq)
      return;
   r->used = c->seq;
   if (c->nrefs == c->refs_room) {
      c->refs_room = c->refs_room ? 2 * c->refs_room : 64;
      c->refs = realloc(c->refs, c->refs_room * sizeof *c->refs);
   }
   c->refs[c->nrefs] = NULL;
   pipe_resource_reference(&c->refs[c->nrefs++], &r->base);
}

/* A target with more tiles than the GPU's list holds: the same packets once for
 * each piece, with vertices, scissor and addresses moved */
static uint32_t
pieces(struct mf_context *c, unsigned pw, unsigned ph)
{
   static const uint8_t len[11] = {1, 2, 4, 1, 1, 3, 9, 4, 2, 3, 7};
   uint8_t *mem = c->screen->mem;
   uint32_t *w = malloc(4 * (c->ncmd + 2));
   int lx = 0, ly = 0;
   uint32_t st = 0;
   if (!w)
      return c->screen->last;
   for (unsigned oy = 0; oy < c->fb.height; oy += ph)
      for (unsigned ox = 0; ox < c->fb.width; ox += pw) {
         for (unsigned r = 0; r < c->nruns; r++)
            for (unsigned v = 0; v < c->runs[r].n; v++) {
               int32_t *p =
                  (int32_t *)(mem + c->runs[r].addr + v * c->runs[r].bytes);
               p[0] -= ((int)ox - lx) * 256;
               p[1] -= ((int)oy - ly) * 256;
            }
         lx = ox;
         ly = oy;
         w[0] = P_SET_REG << 24 | WINDOW;
         w[1] = ox | oy << 16;
         memcpy(w + 2, c->cmd, 4 * c->ncmd);
         for (unsigned i = 2; i < c->ncmd + 2; i += len[w[i] >> 24]) {
            uint32_t *p = w + i;
            const unsigned op = p[0] >> 24, r = p[0] & 0xFFFF;
            if (op == P_SET_FB) {
               st = p[3];
               p[1] += oy * st + ox * 4;
               p[2] = MIN2(pw, c->fb.width - ox) | MIN2(ph, c->fb.height - oy)
                                                      << 16;
            } else if (op == P_SET_DEPTH)
               p[1] += oy * st + ox * 4;
            else if (op == P_SET_REG &&
                     (r == SCISSOR_MIN || r == SCISSOR_MAX)) {
               const unsigned x = p[1] & 0xFFFF, y = p[1] >> 16;
               p[1] = (x > ox ? x - ox : 0) | (y > oy ? y - oy : 0) << 16;
            }
         }
         mf_wait(c->screen,
                 mf_run(c->screen, w,
                        c->ncmd + 2)); /* the next piece changes the vertices */
      }
   w[0] = P_SET_REG << 24 | WINDOW;
   w[1] = 0;
   const uint32_t k = mf_run(c->screen, w, 2);
   free(w);
   return k;
}

/* PND_ES2_TRACE=1: a line for each frame the GPU draws, timed alone, with its
 * draws: instructions of the shader, pixels and groups of 2 x 2 that the
 * triangles cover (before the depth test), triangles, blending, texture. 2:
 * each draw in a frame of its own */
static void
note(struct mf_context *c, const uint8_t *v, unsigned bytes, const uint16_t *i,
     unsigned n)
{
   double px = 0;
   const struct pipe_resource *t =
      c->fs->samplers & 1 && c->view[0] ? c->view[0]->texture : NULL;
   float x1 = c->fb.width, y1 = c->fb.height, x0 = 0, y0 = 0;
   if (c->rast->gl.scissor) {
      x0 = c->scissor.minx;
      y0 = c->scissor.miny;
      x1 = c->scissor.maxx;
      y1 = c->scissor.maxy;
   }
   const bool cb = c->rast->gl.cull_face & PIPE_FACE_BACK,
              cf = c->rast->gl.cull_face & PIPE_FACE_FRONT;
   double quads = 0;
   for (unsigned k = 0; k + 2 < n;
        k += 3) { /* the pixels whose centres are inside, and the groups of 2 x
                     2 with one of them: the shader runs for whole groups */
      const int32_t *p[3];
      for (int j = 0; j < 3; j++)
         p[j] = (const int32_t *)(v + i[k + j] * bytes);
      int64_t area = (int64_t)(p[1][0] - p[0][0]) * (p[2][1] - p[0][1]) -
                     (int64_t)(p[2][0] - p[0][0]) * (p[1][1] - p[0][1]);
      const bool front = (area < 0) == !!c->rast->gl.front_ccw;
      if (!area || (cb && !front) || (cf && front))
         continue;
      if (area < 0) {
         const int32_t *t = p[1];
         p[1] = p[2];
         p[2] = t;
      }
      const int ly =
                   MAX2((MIN3(p[0][1], p[1][1], p[2][1]) + 127) >> 8, (int)y0),
                hy = MIN2((MAX3(p[0][1], p[1][1], p[2][1]) - 128) >> 8,
                          (int)y1 - 1);
      int pl = 1, ph = 0;
      for (int y = ly; y <= hy; y++) {
         double lo = x0, hi = x1 - 1;
         const double cy = y * 256 + 128;
         for (int e = 0; e < 3; e++) {
            const int32_t *a = p[e], *b = p[(e + 1) % 3];
            const double dy = b[1] - a[1], dx = b[0] - a[0];
            if (!dy)
               continue;
            const double x = (a[0] + dx * (cy - a[1]) / dy - 128) / 256;
            if (dy > 0)
               hi = MIN2(hi, ceil(x) - 1);
            else
               lo = MAX2(lo, ceil(x));
         }
         const int l = lo, h = hi;
         if (h >= l)
            px += h - l + 1;
         const bool second = y & 1 && y > ly;
         int ql = h >= l ? l >> 1 : 1, qh = h >= l ? h >> 1 : 0;
         if (second && ph >= pl) {
            if (qh < ql) {
               ql = pl;
               qh = ph;
            } else {
               ql = MIN2(ql, pl);
               qh = MAX2(qh, ph);
            }
            quads -= ph - pl + 1;
         }
         if (qh >= ql)
            quads += qh - ql + 1;
         pl = ql;
         ph = qh;
      }
   }
   if (c->noted < sizeof c->note - 80)
      c->noted +=
         snprintf(c->note + c->noted, sizeof c->note - c->noted,
                  " | %ui %.0fpx %.0fq %ut%s %ux%u", c->var->p.n, px, quads,
                  n / 3, c->blend->rt[0].blend_enable ? " blend" : "",
                  t ? t->width0 : 0, t ? t->height0 : 0);
}
static uint32_t
traced(struct mf_context *c)
{
   mf_wait(c->screen, c->screen->last);
   const uint64_t t = os_time_get_nano();
   const uint32_t k = mf_run(c->screen, c->cmd, c->ncmd);
   mf_wait(c->screen, k);
   const uint32_t a = c->ending[5] >> 16;
   fprintf(stderr, "pinedra pass %ux%u%s%s%s: %.2f ms%.*s\n", c->fb.width,
           c->fb.height, c->full_color ? "" : " loaded",
           a & LOAD_DEPTH ? ", depth loaded" : "",
           a & KEEP_DEPTH ? ", depth kept" : "", (os_time_get_nano() - t) / 1e6,
           (int)c->noted, c->note);
   c->noted = 0;
   return k;
}

/* PND_ES2_DUMP=n: the commands of the first frame with at least ten draws
   (PND_ES2_DUMP_DRAWS) after picture n, and all memory they read, to /tmp/pinedra.dump
   (PND_ES2_DUMP_FILE: /tmp is memory on a MiSTer, and a frame may read 50 MB) for sim/es2_top/frame.py,
   the core's simulation. Words: "MFG2", the number of command words, they;
   then address, bytes, data, as often as needed; the target comes first */
static void
part(struct mf_context *c, FILE *f, uint32_t a, uint32_t n)
{
   const uint32_t h[2] = {a, n};
   fwrite(h, 4, 2, f);
   fwrite(c->screen->mem + a, 1, n, f);
}
static void
dump(struct mf_context *c)
{
   static const uint8_t len[11] = {1, 2, 4, 1, 1, 3, 9, 4, 2, 3, 7};
   unsigned draws = 0;
   uint32_t prog = 0;
   for (unsigned i = 0; i < c->ncmd; i += len[c->cmd[i] >> 24])
      draws += c->cmd[i] >> 24 == P_DRAW;
   FILE *f;
   if (draws < debug_get_num_option("PND_ES2_DUMP_DRAWS", 10) ||
       !(f = fopen(debug_get_option("PND_ES2_DUMP_FILE", "/tmp/pinedra.dump"), "wb")))
      return;
   const uint32_t h[2] = {0x3247464D, c->ncmd};
   c->screen->dump = -1;
   mf_wait(c->screen, c->screen->last);
   fwrite(h, 4, 2, f);
   fwrite(c->cmd, 4, c->ncmd, f);
   for (unsigned i = 0; i < c->nrefs; i++) {
      const struct mf_resource *r = mf_resource(c->refs[i]);
      part(c, f, r->addr, r->bytes);
   }
   part(c, f, c->arena, c->arena_used);
   for (unsigned i = 0; i < c->ncmd; i += len[c->cmd[i] >> 24])
      if (c->cmd[i] >> 24 == P_SET_REG) {
         if ((c->cmd[i] & 0xFFFF) == SHADER_PROG)
            prog = c->cmd[i + 1];
         if ((c->cmd[i] & 0xFFFF) == SHADER_SIZE ||
             (c->cmd[i] & 0xFFFF) == SHADER_PROG)
            part(c, f, prog, 4096);
      } else if (c->cmd[i] >> 24 == P_VERTS) {
         const uint32_t *w = c->cmd + i;
         unsigned n = 0;
         for (unsigned k = 0; k <= (w[0] >> 4 & 7); k++)
            n += align((w[0] >> (8 + 2 * k) & 3) + 1, 2);
         part(c, f, w[1], ((w[2] & 1023) + 1) * 16);
         part(c, f, w[4], w[6] * n * 4);
      } else if (c->cmd[i] >> 24 == P_DRAW &&
                 c->cmd[i + 3] - c->arena >= c->arena_used)
         part(c, f, c->cmd[i + 3], align(c->cmd[i + 2] * 2, 4));
   fclose(f);
   fprintf(stderr, "pinedra: dumped a frame of %u draws\n", draws);
}

/* PND_ES2_LESS: leaves work out, for measuring what a frame's time goes to. The
 * pictures are wrong. Bits: */
enum {
   LESS_TEXELS = 1,
   LESS_SHADER = 2,
   LESS_PIXELS = 4,
   LESS_SETUP = 8,
   LESS_DEPTH = 16
}; /* textures of one texel; only the last instruction; no pixel passes the
      depth test; a scissor of one pixel; depth not stored */
/* the colour has no alpha: X8, or RGB565 kept as 32 bits while drawn to. Its
   alpha stays 255 in the GPU's memory, which samplers read: mf_alpha_255() */
static bool
opaque_target(const struct mf_context *c)
{
   const struct pipe_surface *s = c->fb.nr_cbufs ? c->fb.cbufs[0] : NULL;
   return s && (mf_no_alpha(s->format) || mf_no_alpha(s->texture->format));
}
/* A clear waits for the next draw, to go behind that draw's registers: where
   they suit it, both have one state. With two the core reads each of them again
   in every tile. drawing: the registers are the draw's and have to stay */
static void
put_clear(struct mf_context *c, bool drawing)
{
   const unsigned m = c->held.mask;
   if (!m)
      return;
   c->held.mask = 0;
   const struct {
      unsigned r;
      uint32_t mask, want;
      bool on;
   } need[5] = {{SCISSOR_MIN, ~0u, c->held.min, true},
                {SCISSOR_MAX, ~0u, c->held.max, true},
                {COLOR_MASK, 15, 15, m & 1},
                {DEPTH, 0x10, 0x10, m & 2},
                {STENCIL_FUNC, 0xFF000000, 0xFFFF0000, m & 4}};
   const uint64_t known = c->known;
   uint32_t was[5];
   for (unsigned i = 0; i < 5; i++) {
      const unsigned k = slot(need[i].r);
      was[i] = c->regs[k];
      if (need[i].on && !(c->known >> k & 1 &&
                          (was[i] & need[i].mask) == (need[i].want & need[i].mask)))
         reg(c, need[i].r, need[i].want);
   }
   if (c->changed) {
      c->states++;
      c->changed = false;
   }
   word(c, P_CLEAR << 24 | m << 16);
   for (unsigned i = 0; drawing && i < 5; i++)
      if (known >> slot(need[i].r) & 1)
         reg(c, need[i].r, was[i]);
}
static void
hold(struct mf_context *c, unsigned m, uint32_t min, uint32_t max)
{
   c->held.mask |= m;
   c->held.min = min;
   c->held.max = max;
}
/* a CLEAR_COLOR as the GPU stores it: 0xAARRGGBB (tile_renderer.sv, resolve) */
static uint32_t
stored(uint32_t v)
{
   return (v & 0xFF00FF00) | (v & 0xFF) << 16 | (v >> 16 & 0xFF);
}
/* The colour's old contents do not matter: its tiles start with colour 0, or
 * without alpha, which must stay 255, with a clear to (0, 0, 0, 1) */
static void
fresh_color(struct mf_context *c)
{
   if (!opaque_target(c) || c->states + 2 > MF_MAX_STATES) {
      c->full_color = !opaque_target(c); /* else loaded */
      return;
   }
   c->full_color = c->cmap_full = true;
   c->cmap_color = 0xFF000000;
   reg(c, CLEAR_COLOR, 0xFF000000);
   hold(c, 1, 0, c->fb.width | c->fb.height << 16);
}
static void
ending(struct mf_context *c)
{
   put_clear(c, false);
   const bool deep = c->fb.zsbuf && c->deep;
   if (deep)
      mf_resource(c->fb.zsbuf->texture)->lost = c->depth_dead;
   const struct mf_cmap *e = c->cmap ? &c->screen->cmap[c->cmap - 1] : NULL;
   if (e && e->fb == c->cmap_fb) { /* the bits are wrong, or of another colour:
                                      the GPU forgets them */
      const uint32_t color = c->cmap_full ? c->cmap_color : e->color;
      c->cmap_gen = e->gen;
      c->cmap_sent_color = color;
      c->ending[0] = P_SET_CLEAR_MAP << 24;
      c->ending[1] = e->map | (e->gen != e->sent || color != e->color) |
                     (c->screen->sigs ? 2 : 0); /* FORGET, SIGS */
      c->ending[2] = color;
   } else
      c->ending[0] = c->ending[1] = c->ending[2] = 0;
   c->ending[3] = deep ? P_SET_DEPTH << 24 : 0;
   c->ending[4] =
      deep
         ? c->depth_at
         : 0; /* nothing looked at depth or stencil: neither loaded nor stored */
   c->ending[5] = P_FRAME_END << 24 |
                  ((c->show ? 0 : OFFSCREEN) |
                   (c->full_color || !c->fb.cbufs[0] ? DISCARD : 0) |
                   (deep ? (c->screen->less & LESS_DEPTH || c->depth_dead
                               ? 0
                               : KEEP_DEPTH) |
                              (c->full_depth ? 0 : LOAD_DEPTH)
                         : 0))
                     << 16;
}
/* Triangles are set up as they come, so the GPU gets them before the frame is
 * complete: it is busy with the frame before only with its pixels */
static void
early(struct mf_context *c, unsigned tris)
{
   c->fresh += tris;
   if (!c->parts || (int)c->fresh < c->screen->parts)
      return;
   ending(c);
   mf_give(c, false);
}
static void
whole(struct mf_context *c)
{
   for (int i = 0; i < 6; i++)
      word(c, c->ending[i]);
   mtx_lock(&c->screen->lock);
   mf_cmap_sent(c);
   mtx_unlock(&c->screen->lock);
} /* the end among the commands */
void
mf_flush(struct mf_context *c)
{
   if (!c->open)
      return;
   ending(c);
   c->open = false;
   const unsigned pw = MIN2(c->fb.width, MF_MAX_SIDE),
                  ph = MIN2(MF_MAX_TILES / DIV_ROUND_UP(pw, 32) * 32,
                            MF_MAX_SIDE);
   uint32_t k;
   if (c->screen->dump >= 0 && c->screen->shown >= (unsigned)c->screen->dump) {
      whole(c);
      dump(c);
   }
   if (pw < c->fb.width || ph < c->fb.height) {
      whole(c);
      k = pieces(c, pw, ph);
   } else if (c->screen->trace) {
      whole(c);
      k = traced(c);
   } else
      k = mf_give(c, true);
   c->arena_busy[c->turn] = k;
   for (unsigned i = 0; i < c->nrefs; i++) {
      struct mf_resource *r = mf_resource(c->refs[i]);
      r->busy = k;
      if (r->written == c->seq)
         r->drawn = k;
      pipe_resource_reference(&c->refs[i], NULL);
   }
   c->nrefs = c->nruns = 0;
   c->vaddr = 0;
}

void
mf_forget(struct mf_context *c)
{
   c->open = false;
   for (unsigned i = 0; i < c->nrefs; i++)
      pipe_resource_reference(&c->refs[i], NULL);
   c->nrefs = c->nruns = c->noted = 0;
   c->vaddr = 0;
}
void
mf_turn(struct mf_resource *r)
{
   const uint32_t a = r->addr;
   r->addr = r->other[0];
   r->other[0] = r->other[1];
   r->other[1] = a;
}

static struct mf_resource *
picture(struct mf_context *c, unsigned w, unsigned h, uint32_t v)
{
   struct pipe_resource t = {.target = PIPE_TEXTURE_2D,
                             .format = PIPE_FORMAT_B8G8R8A8_UNORM,
                             .width0 = w,
                             .height0 = h,
                             .depth0 = 1,
                             .array_size = 1,
                             .bind = PIPE_BIND_SAMPLER_VIEW};
   struct mf_resource *r =
      mf_resource(c->base.screen->resource_create(c->base.screen, &t));
   if (r)
      memcpy(c->screen->mem + r->addr, &v, 4);
   return r;
}

static bool
begin(struct mf_context *c)
{
   if (c->open)
      return true;
   struct pipe_surface *cs = c->fb.nr_cbufs ? c->fb.cbufs[0] : NULL,
                       *zs = c->fb.zsbuf;
   unsigned level = 0, layer = 0, st, zst = 0;
   uint32_t zaddr = 0;
   if (!cs && !zs)
      return false;
   struct mf_resource *r = cs ? mf_resource(cs->texture) : c->no_color,
                      *z = zs ? mf_resource(zs->texture) : NULL;
   if (cs) {
      level = cs->u.tex.level;
      layer = cs->u.tex.first_layer;
   } else if (!r || r->base.width0 != c->fb.width ||
              r->base.height0 !=
                 c->fb.height) { /* depth alone: the colour goes nowhere */
      pipe_resource_reference((struct pipe_resource **)&c->no_color, NULL);
      r = c->no_color = picture(c, c->fb.width, c->fb.height, 0);
      if (!r)
         return false;
   }
   const unsigned image = layer * (r->base.last_level + 1) + level;
   if (cs && r->shown) {
      r->shown = false;
      if (c->wipe && r->other[0] && r->other[1])
         mf_turn(r);
   }
   mf_layout(c, r, true, z ? r->pitch : 0,
             c->wipe && cs && image < 64 ? 1ull << image : 0);
   if (z && !r->dt &&
       !z->dt) { /* the GPU has one pitch for both. In desktop OpenGL they may
                    differ in size: then both get the larger pitch, until the
                    texture is sampled */
      mf_level(r, level, layer, &st);
      mf_level(z, zs->u.tex.level, zs->u.tex.first_layer, &zst);
      if (st != zst)
         mf_layout(c, st < zst ? r : z, true, MAX2(st, zst), 0);
   } else if (z && r->frame_w && !z->dt) { /* depth at a window's pitch in
                                              its framebuffer */
      mf_level(z, zs->u.tex.level, zs->u.tex.first_layer, &zst);
      if (zst != r->pitch)
         mf_layout(c, z, true, r->pitch, 0);
   }
   c->open = true;
   if (c->arena_next || c->arena_used > c->arena_size / 4) {
      c->turn = (c->turn + 1) % MF_ARENAS;
      mf_wait(c->screen, c->arena_busy[c->turn]);
      c->arena = c->arenas[c->turn];
      c->arena_used = 0;
      c->arena_next = false;
   } /* small frames share one */
   c->seq = p_atomic_inc_return(&c->screen->seq);
   c->ncmd = c->known = c->given = c->fresh = 0;
   c->cut = c->again = false;
   c->parts_ok = fits(c); /* else drawn in pieces */
   c->parts = c->screen->parts && !c->screen->trace && c->screen->dump < 0 &&
              c->parts_ok; /* those need all commands at once */
   c->uni_ok = c->full_color = c->full_depth = c->drawn = false;
   c->changed = true;
   c->states = c->draws = c->held.mask = 0;
   c->whole = NULL;
   c->black = c->far = false;
   memset(c->tex_known, 0, sizeof c->tex_known);
   use(c, r);
   r->written = c->seq;
   const bool blank = cs && r->blank;
   if (blank)
      r->blank = false;
   uint32_t a = mf_level(r, level, layer, &st);
   if (z) {
      use(c, z);
      z->written = c->seq;
      zaddr = mf_level(z, zs->u.tex.level, zs->u.tex.first_layer, &zst);
      c->full_depth = z->lost; /* nothing worth loading */
      if (zst != st)
         fprintf(stderr, "pinedra: depth and colour differ in size\n");
   }
   word(c, P_SET_FB << 24);
   word(c, a);
   word(c, c->fb.width | c->fb.height << 16);
   word(c, st);
   /* a target drawn in pieces has none: the GPU knows the target of a piece */
   c->cmap_full = false;
   c->cmap_fb = a;
   c->cmap = cs && c->parts_ok
                ? mf_cmap_take(c->screen, a, c->fb.width, c->fb.height, st)
                : 0;
   if (!c->cmap)
      mf_cmap_forget(c->screen, a, st * c->fb.height);
   c->deep = c->depth_dead = false;
   if (zaddr)
      c->depth_at = zaddr;
   if (blank)
      fresh_color(c);
   return true;
}

/* ---- programs ---- */
/* Does nothing use the alpha that the program gives? */
static bool
no_alpha(const struct mf_context *c)
{
   const struct pipe_rt_blend_state *t = c->blend ? &c->blend->rt[0] : NULL;
   if (!t || (t->colormask & 8 && !opaque_target(c)) ||
       c->blend->alpha_to_coverage || c->blend->alpha_to_one)
      return false;
   if (!t->blend_enable)
      return true;
   for (int k = 0; k < 2; k++)
      switch (k ? t->rgb_dst_factor : t->rgb_src_factor) {
      case PIPE_BLENDFACTOR_ZERO:
      case PIPE_BLENDFACTOR_ONE:
      case PIPE_BLENDFACTOR_SRC_COLOR:
      case PIPE_BLENDFACTOR_INV_SRC_COLOR:
      case PIPE_BLENDFACTOR_DST_COLOR:
      case PIPE_BLENDFACTOR_INV_DST_COLOR:
      case PIPE_BLENDFACTOR_DST_ALPHA:
      case PIPE_BLENDFACTOR_INV_DST_ALPHA:
      case PIPE_BLENDFACTOR_CONST_COLOR:
      case PIPE_BLENDFACTOR_INV_CONST_COLOR:
      case PIPE_BLENDFACTOR_CONST_ALPHA:
      case PIPE_BLENDFACTOR_INV_CONST_ALPHA:
         break;
      default:
         return false;
      }
   return true;
}
static struct mf_variant *keyed(struct mf_context *c, const struct mf_key *key);
static struct mf_variant *
variant(struct mf_context *c)
{
   struct mf_key key;
   memset(&key, 0, sizeof key);
   key.dot = c->screen->dot;
   key.narrow = c->screen->narrow;
   key.grey = c->screen->grey;
   key.early = c->screen->early;
   key.pack = c->screen->pack;
   key.no_alpha = no_alpha(c);
   /* triangles that one side of is culled are all of the other; points and
      lines are always front */
   if (c->fs->face && u_reduced_prim(c->mode) == PIPE_PRIM_TRIANGLES &&
       c->rast->gl.fill_front == PIPE_POLYGON_MODE_FILL &&
       c->rast->gl.fill_back == PIPE_POLYGON_MODE_FILL)
      key.face = c->rast->gl.cull_face == PIPE_FACE_BACK    ? 1
                 : c->rast->gl.cull_face == PIPE_FACE_FRONT ? -1
                                                            : 0;
   for (unsigned i = 0; i < MF_UNITS; i++) {
      const struct pipe_sampler_view *v =
         c->fs->samplers >> i & 1 ? c->view[i] : NULL;
      const struct pipe_sampler_state *s = c->samp[i];
      for (int k = 0; k < 4; k++)
         key.swz[i][k] = k;
      if (!v)
         continue;
      const uint8_t z[4] = {v->swizzle_r, v->swizzle_g, v->swizzle_b,
                            v->swizzle_a};
      /* a 1 is the texel's alpha where the GPU reads 255 there, which the
         instruction gives at no cost; else a 1 is an instruction of its own */
      const bool ones = mf_alpha_255(mf_resource(v->texture));
      for (int k = 0; k < 4; k++)
         key.swz[i][k] =
            z[k] == 5 && ones ? 3
            : z[k] == 3 && mf_x8(v->format) && !ones ? 5
                                                      : MIN2(z[k], 5);
      key.depth[i] = mf_is_depth(v->texture->format);
      key.full |= (ones && !key.depth[i]) << i;
      if (!s || v->texture->target == PIPE_TEXTURE_CUBE ||
          (util_is_power_of_two_nonzero(v->texture->width0) &&
           util_is_power_of_two_nonzero(v->texture->height0)))
         continue;
      key.wrap[i] = (s->wrap_s == PIPE_TEX_WRAP_REPEAT) |
                    (s->wrap_t == PIPE_TEX_WRAP_REPEAT) << 1 |
                    (s->wrap_s == PIPE_TEX_WRAP_MIRROR_REPEAT) << 2 |
                    (s->wrap_t == PIPE_TEX_WRAP_MIRROR_REPEAT) << 3;
   }
   /* points get coordinates in a varying's place, lines go through line() */
   if (c->screen->link && u_reduced_prim(c->mode) != PIPE_PRIM_POINTS)
      for (unsigned i = 0; i < c->fs->nin; i++)
         for (unsigned k = 0; k < c->vs->links; k++)
            if (c->fs->in[i].name == TGSI_SEMANTIC_GENERIC &&
                c->vs->link[k].name == TGSI_SEMANTIC_GENERIC &&
                c->vs->link[k].index == c->fs->in[i].index)
               key.link[i] = c->vs->link[k].link;
   for (unsigned i = 0; i < c->fs->flags; i++) {
      const unsigned at = c->fs->flag[i] - 1;
      const float f = at < c->cb[1].size / 4 ? c->cb[1].data[at] : 0;
      const bool limit = c->fs->limits >> i & 1;
      if (f == 0 || (f == 1 && !(c->fs->factors >> i & 1)) ||
          (limit && f > 0 && f <= 32 && f == (int)f)) {
         key.flag[i].at = at + 1;
         key.flag[i].one = f;
      }
   }
   /* at most MF_VERSIONS programs made for numbers of rounds, then at most as
      many for the other values, then one for any */
   for (unsigned way = 0; way < 2; way++) {
      const unsigned of = way ? 0xFF : c->fs->limits;
      unsigned n = 0;
      bool have = false, flagged = false;
      for (unsigned i = 0; i < MF_FLAGS; i++)
         flagged |= of >> i & 1 && key.flag[i].at;
      if (!flagged)
         continue;
      for (struct mf_variant *v = c->fs->variants; v && !have; v = v->next) {
         bool f = false, l = false;
         have = !memcmp(&v->key, &key, sizeof key);
         for (unsigned i = 0; i < MF_FLAGS; i++) {
            f |= v->key.flag[i].at != 0;
            l |= c->fs->limits >> i & 1 && v->key.flag[i].at;
         }
         n += way ? f && !l : l;
      }
      if (have || n < MF_VERSIONS)
         break;
      for (unsigned i = 0; i < MF_FLAGS; i++)
         if (of >> i & 1)
            memset(&key.flag[i], 0, sizeof key.flag[i]);
   }
   return keyed(c, &key);
}
static struct mf_variant *
keyed(struct mf_context *c, const struct mf_key *key)
{
   for (struct mf_variant *v = c->fs->variants; v; v = v->next)
      if (!memcmp(&v->key, key, sizeof *key))
         return v;
   struct mf_variant *v = CALLOC_STRUCT(mf_variant);
   v->key = *key;
   v->next = c->fs->variants;
   c->fs->variants = v;
   const uint64_t t = os_time_get_nano();
   v->ok = mf_compile(c->fs->tokens, key, &v->p);
   /* a component that is always 0 or 1 can cost the program more than the
      varying: the cheaper of both ways */
   struct mf_key sent = *key;
   for (unsigned i = 0; i < 8; i++)
      for (unsigned x = 0, zero = 0, one = 0; x < 4; x++) {
         const unsigned l = key->link[i] >> 3 * x & 7;
         unsigned *const first = l == 4 ? &zero : &one;
         if (l < 4)
            continue;
         sent.link[i] ^= (l ^ *first) << 3 * x;
         if (!*first)
            *first = x + 1;
      }
   /* and varyings that share registers can need too many of them */
   for (int way = 1; way < 4; way++) {
      struct mf_key other = way & 1 ? sent : *key;
      struct mf_prog q;
      if (way >= 2) {
         if (!key->pack || (v->ok && v->p.regs <= 8))
            break;
         other.pack = false;
      }
      if (way & 1 && !memcmp(&sent, key, sizeof sent))
         continue;
      const bool ok = mf_compile(c->fs->tokens, &other, &q);
      if (ok && (!v->ok || q.cost < v->p.cost)) {
         if (v->ok)
            mf_prog_free(&v->p);
         v->p = q;
         v->ok = true;
      } else if (ok)
         mf_prog_free(&q);
   }
   if (c->screen->stats)
      fprintf(stderr,
              "pinedra shader: %.1f ms, %u instructions, after picture %llu\n",
              (os_time_get_nano() - t) / 1e6, v->p.n,
              (unsigned long long)c->screen->shown);
   if (v->ok) {
      v->addr = mf_alloc(c->screen, v->p.n * 16);
      v->ok = v->addr != 0;
      if (v->ok)
         memcpy(c->screen->mem + v->addr, v->p.code, v->p.n * 16);
   }
   if (!v->ok || c->screen->debug) {
      fprintf(stderr,
              "pinedra: shader %s%s: %u instructions, %u slots, %u registers, "
              "%u varyings\n",
              v->ok ? "compiled" : "cannot run, it draws nothing: ", v->p.error,
              v->p.n, v->p.slots, v->p.regs, v->p.varyings);
      if (c->screen->debug)
         tgsi_dump(c->fs->tokens, 0);
   }
   return v;
}

/* ---- textures ---- */
static bool
is_target(struct mf_context *c, struct mf_resource *r)
{
   return (c->fb.nr_cbufs && c->fb.cbufs[0] &&
           c->fb.cbufs[0]->texture == &r->base) ||
          (c->fb.zsbuf && c->fb.zsbuf->texture == &r->base);
}

static void
descriptor(struct mf_context *c, unsigned i, uint32_t d[8])
{
   const struct pipe_sampler_view *v =
      c->screen->less & LESS_TEXELS ? NULL : c->view[i];
   const struct pipe_sampler_state *s = c->samp[i];
   struct mf_resource *r = v ? mf_resource(v->texture) : c->no_tex;
   unsigned st;
   static const struct pipe_sampler_state plain = {
      .wrap_s = PIPE_TEX_WRAP_CLAMP_TO_EDGE,
      .wrap_t = PIPE_TEX_WRAP_CLAMP_TO_EDGE,
      .min_mip_filter = PIPE_TEX_MIPFILTER_NONE};
   if (!s || !v)
      s = &plain;
   const bool cube = r->base.target == PIPE_TEXTURE_CUBE;
   unsigned first = v && !cube ? v->u.tex.first_level : 0,
            levels = cube ? r->base.last_level + 1
                     : v  ? v->u.tex.last_level - first + 1
                          : 1;
   unsigned w = u_minify(r->base.width0, first),
            h = u_minify(r->base.height0, first), mip = s->min_mip_filter,
            lin = s->min_img_filter == PIPE_TEX_FILTER_LINEAR,
            mag = s->mag_img_filter == PIPE_TEX_FILTER_LINEAR;
   const bool npot = (w & (w - 1)) || (h & (h - 1));
   if (npot)
      levels = 1;
   if (mf_is_depth(r->base.format)) {
      levels = 1;
      lin = mag = 0;
   } /* bytes of a number cannot be averaged */
   if (levels == 1)
      mip = PIPE_TEX_MIPFILTER_NONE;
#define WRAP(x)                                                                \
   ((x) == PIPE_TEX_WRAP_REPEAT && !npot          ? 0                          \
    : (x) == PIPE_TEX_WRAP_MIRROR_REPEAT && !npot ? 2                          \
                                                  : 1)
   memset(d, 0, 32);
   d[0] = mf_level(r, first, 0, &st);
   d[3] = (uint32_t)lrintf(CLAMP(s->lod_bias, -16.f, 16.f) * 256) & 0xFFFF;
   d[4] =
      (uint32_t)cube << 30 | (npot ? 1u << 31 | (w - 1) | (h - 1) << 16 : 0);
   d[1] = (npot ? 0 : util_logbase2(w) | util_logbase2(h) << 4) |
          (levels - 1) << 8 | (r->rows ? FMT_ROWS : r->fmt) << 12 |
          WRAP(s->wrap_s) << 16 | WRAP(s->wrap_t) << 18 |
          (mip == PIPE_TEX_MIPFILTER_NONE
              ? lin
              : (mip == PIPE_TEX_MIPFILTER_LINEAR ? 4 : 2) + lin)
             << 20 |
          mag << 23;
}

/* ---- registers ---- */
static unsigned
factor(unsigned f, bool no_alpha,
       bool alpha) /* no_alpha: the target's alpha counts as 1 */
{
   switch (f) {
   case PIPE_BLENDFACTOR_ONE:
      return 1;
   case PIPE_BLENDFACTOR_SRC_COLOR:
      return 2;
   case PIPE_BLENDFACTOR_INV_SRC_COLOR:
      return 3;
   case PIPE_BLENDFACTOR_DST_COLOR:
      return 4;
   case PIPE_BLENDFACTOR_INV_DST_COLOR:
      return 5;
   case PIPE_BLENDFACTOR_SRC_ALPHA:
      return 6;
   case PIPE_BLENDFACTOR_INV_SRC_ALPHA:
      return 7;
   case PIPE_BLENDFACTOR_DST_ALPHA:
      return no_alpha ? 1 : 8;
   case PIPE_BLENDFACTOR_INV_DST_ALPHA:
      return no_alpha ? 0 : 9;
   case PIPE_BLENDFACTOR_SRC_ALPHA_SATURATE:
      return no_alpha && !alpha ? 0 : 10;
   case PIPE_BLENDFACTOR_CONST_COLOR:
      return 11;
   case PIPE_BLENDFACTOR_INV_CONST_COLOR:
      return 12;
   case PIPE_BLENDFACTOR_CONST_ALPHA:
      return 13;
   case PIPE_BLENDFACTOR_INV_CONST_ALPHA:
      return 14;
   default:
      return 0;
   }
}
static uint32_t
blend(const struct pipe_blend_state *b, bool no_alpha, bool alpha, bool minmax)
{
   const struct pipe_rt_blend_state *t = &b->rt[0];
   static bool told;
   if (!t->blend_enable)
      return alpha ? 0 : 0x22;
   if ((t->rgb_func > 2 || t->alpha_func > 2) && !minmax && !told) {
      told = true;
      fprintf(stderr, "pinedra: GL_MIN_EXT and GL_MAX_EXT blending needs a core "
                      "of level 4, adding instead\n");
   }
   const unsigned src = alpha ? t->alpha_src_factor : t->rgb_src_factor,
                  dst = alpha ? t->alpha_dst_factor : t->rgb_dst_factor,
                  func = alpha ? t->alpha_func : t->rgb_func;
   if (func > 2 && minmax)
      return 1 | (func == PIPE_BLEND_MAX) << 1 |
             3 << 9; /* equation 3, the source factor's bit chooses: 0 MIN, 1
                        MAX */
   return 1 | factor(src, no_alpha, alpha) << 1 |
          factor(dst, no_alpha, alpha) << 5 | (func > 2 ? 0 : func) << 9;
}
static uint32_t
rgba(const float *f)
{
   uint32_t v = 0;
   for (int k = 0; k < 4; k++)
      v |= (uint32_t)lrintf(CLAMP(f[k], 0.f, 1.f) * 255) << 8 * k;
   return v;
}
static void
stencil(struct mf_context *c, const struct pipe_stencil_state *s, unsigned ref,
        unsigned func_reg, unsigned op_reg)
{
   static const uint8_t
      swap[8] = {0, 4, 2, 6, 1, 5, 3, 7},
      op[8] = {0, 1, 2, 3,
               4, 6, 7, 5}; /* the GPU compares stored with reference */
   if (!s->enabled || !c->fb.zsbuf) {
      reg(c, func_reg, 0xFFFF0000);
      reg(c, op_reg, 0);
      return;
   }
   reg(c, func_reg,
       1 | swap[s->func] << 1 | ref << 8 | s->valuemask << 16 |
          (uint32_t)s->writemask << 24);
   reg(c, op_reg, op[s->fail_op] | op[s->zfail_op] << 3 | op[s->zpass_op] << 6);
}

/* Everything a draw needs, with `bytes` of room left in the arena. False: draw
 * nothing */
static bool
state(struct mf_context *c, unsigned bytes)
{
   struct mf_variant *v = c->var;
   const struct pipe_rasterizer_state *r = &c->rast->gl;
   uint32_t d[8];
   if (!v || !v->ok || !c->blend || !c->zsa || bytes + 2048 > c->arena_size)
      return false;
   unsigned x0 = 0, y0 = 0, x1 = c->fb.width, y1 = c->fb.height;
   if (r->scissor) {
      x0 = MAX2(x0, c->scissor.minx);
      y0 = MAX2(y0, c->scissor.miny);
      x1 = MIN2(x1, c->scissor.maxx);
      y1 = MIN2(y1, c->scissor.maxy);
   }
   if (c->guard) { /* triangles may reach beyond the viewport */
      const float *s = c->viewport.scale, *t = c->viewport.translate;
      x0 = MAX2((int)x0, (int)(t[0] - fabsf(s[0])));
      y0 = MAX2((int)y0, (int)(t[1] - fabsf(s[1])));
      x1 = MIN2((int)x1, MAX2((int)(t[0] + fabsf(s[0])), 0));
      y1 = MIN2((int)y1, MAX2((int)(t[1] + fabsf(s[1])), 0));
   }
   if (x0 >= x1 || y0 >= y1)
      return false;
   for (unsigned i = 0; i < MF_UNITS; i++)
      if (c->fs->samplers >> i & 1 && c->view[i]) {
         struct mf_resource *t = mf_resource(c->view[i]->texture);
         if (is_target(c, t)) {
            if (c->open && c->drawn)
               mf_flush(c);
         } else if (util_format_is_srgb(t->base.format))
            mf_layout(c, t, !util_format_is_srgb(c->view[i]->format), 0,
                      0); /* linear colours in blocks, the bytes in rows */
         else if (t->rows && (t->pitch || t->base.last_level))
            mf_layout(c, t, !t->base.last_level, 0, 0);
      }
   if (c->arena_used + bytes + 2048 + 256 > c->arena_size) {
      mf_flush(c);
      c->arena_next = true;
   } else if (c->states + 2 > MF_MAX_STATES)
      mf_flush(c);
   if (!begin(c))
      return false;
   for (unsigned i = 0; i < MF_UNITS; i++)
      if (c->fs->samplers >> i & 1) {
         descriptor(c, i, d);
         use(c, c->view[i] ? mf_resource(c->view[i]->texture) : c->no_tex);
         if (c->tex_known[i] && !memcmp(d, c->tex[i], 32))
            continue;
         c->tex_known[i] = c->changed = true;
         memcpy(c->tex[i], d, 32);
         word(c, P_BIND_TEXTURE << 24 | i << 16);
         for (int k = 0; k < 8; k++)
            word(c, d[k]);
      }
   if (!c->uni_ok ||
       c->regs[slot(SHADER_PROG)] !=
          v->addr + (c->screen->less & LESS_SHADER ? 16 * (v->p.n - 1) : 0)) {
      uint32_t u[128 * 4]; /* mf_compile() refuses more slots */
      const float *f = c->cb[1].data;
      const unsigned n = c->cb[1].size / 4, bytes = v->p.slots * 16;
      for (unsigned s = 0; s < v->p.slots; s++)
         for (int k = 0; k < 4; k++) {
            const struct mf_scalar *x = &v->p.slot[s][k];
            unsigned at = x->index * 4 + x->comp;
            u[s * 4 + k] = mf_f24(x->imm ? x->value : at < n ? f[at] * x->value : 0);
         }
      if (!v->uni && bytes)
         v->uni = MALLOC(bytes);
      if (v->uni_seq != c->seq || !v->uni_addr ||
          (bytes && (!v->uni || memcmp(v->uni, u, bytes)))) {
         v->uni_addr = arena(c, MAX2(bytes, 16));
         v->uni_seq = c->seq;
         memcpy(c->screen->mem + v->uni_addr, u, bytes);
         if (v->uni)
            memcpy(v->uni, u, bytes);
      }
      c->uni_addr = v->uni_addr;
      c->uni_ok = true;
   }
   uint32_t vs = 0;
   for (unsigned k = 0; k < v->p.varyings; k++)
      vs |= (v->p.var[k].comps - 1) << 2 * k;
   const unsigned skip = c->screen->less & LESS_SHADER ? v->p.n - 1 : 0;
   if (c->screen->less & LESS_SETUP) {
      x1 = x0 + 1;
      y1 = y0 + 1;
   }
   reg(c, SHADER_PROG, v->addr + 16 * skip);
   reg(c, SHADER_SIZE,
       (v->p.n - 1 - skip) | v->p.slots << 10 | v->p.kill << 21 |
          v->p.coord << 22 | v->p.face << 23 |
          (MAX2(v->p.regs, v->p.varyings + v->p.coord + v->p.face) <= 8) << 24 |
          (!skip && v->p.narrow) << 25);
   reg(c, SHADER_UNI, c->uni_addr);
   reg(c, VARYING_SIZE, vs | (skip ? 0 : v->p.early) << 16);
   reg(c, SCISSOR_MIN, x0 | y0 << 16);
   reg(c, SCISSOR_MAX, x1 | y1 << 16);
   if (c->lines)
      reg(c, CULL, 4);
   else
      reg(c, CULL,
          (r->cull_face & PIPE_FACE_BACK ? 1 : 0) |
             (r->cull_face & PIPE_FACE_FRONT ? 2 : 0) | !r->front_ccw << 2);
   /* a test that always passes and writes nothing is none: depth need not be
      loaded or stored for it */
   const bool ztest =
      c->zsa->depth_enabled && c->fb.zsbuf &&
      !(c->zsa->depth_func == PIPE_FUNC_ALWAYS && !c->zsa->depth_writemask);
   reg(c, DEPTH,
       ztest ? 1 | c->zsa->depth_func << 1 | c->zsa->depth_writemask << 4 : 0);
   if (c->screen->less & LESS_PIXELS)
      reg(c, DEPTH, 1 | 1 << 1); /* LESS, and the buffer is cleared to 0 */
   reg(c, OFFSET_FACTOR, r->offset_tri && !c->lines ? f2u(r->offset_scale) : 0);
   /* z_near: placed(), which takes no draw with an offset other than 0 and 0 */
   reg(c, OFFSET_UNITS,
       r->offset_tri && !c->lines && (r->offset_scale || r->offset_units)
          ? f2u(r->offset_units)
          : f2u((float)c->z_near));
   const bool two = c->zsa->stencil[1].enabled;
   stencil(c, &c->zsa->stencil[0], c->ref.ref_value[0], STENCIL_FUNC,
           STENCIL_OP);
   stencil(c, &c->zsa->stencil[two], c->ref.ref_value[two], STENCIL_FUNC_BACK,
           STENCIL_OP_BACK);
   const bool na = c->fb.cbufs[0] && mf_no_alpha(c->fb.cbufs[0]->format);
   reg(c, BLEND, blend(c->blend, na, false, c->screen->minmax));
   reg(c, BLEND_ALPHA, blend(c->blend, na, true, c->screen->minmax));
   reg(c, BLEND_COLOR, rgba(c->blend_color.color));
   reg(c, COLOR_MASK, c->blend->rt[0].colormask & (opaque_target(c) ? 7 : 15));
   put_clear(c, true);
   if (c->changed) {
      c->states++;
      c->changed = false;
   }
   if (c->fb.zsbuf && (ztest || c->zsa->stencil[0].enabled)) {
      c->deep = true;
      c->depth_dead = false;
   }
   if (c->fb.zsbuf && (c->zsa->stencil[0].enabled || two))
      mf_resource(c->fb.zsbuf->texture)->stencil = true;
   c->drawn = true;
   c->draws++;
   return true;
}

static void
clear(struct pipe_context *p, unsigned buffers,
      const struct pipe_scissor_state *s, const union pipe_color_union *color,
      double depth, unsigned st)
{
   struct mf_context *c = mf_context(p);
   unsigned x0 = 0, y0 = 0, x1 = c->fb.width, y1 = c->fb.height, m = 0;
   if (s) {
      x0 = s->minx;
      y0 = s->miny;
      x1 = MIN2(x1, s->maxx);
      y1 = MIN2(y1, s->maxy);
   }
   if (c->open && c->states + 2 > MF_MAX_STATES)
      mf_flush(c);
   if (x0 >= x1 || y0 >= y1)
      return;
   c->wipe = buffers & PIPE_CLEAR_COLOR0 && !x0 && !y0 && x1 == c->fb.width &&
             y1 == c->fb.height;
   const bool begun = begin(c);
   c->wipe = false;
   if (!begun)
      return; /* wipe: what the colour was does not matter */
   const bool full =
      !x0 && !y0 && x1 == c->fb.width && y1 == c->fb.height && !c->drawn;
   const uint32_t min = x0 | y0 << 16, max = x1 | y1 << 16;
   if (c->held.min != min || c->held.max != max)
      put_clear(c, false); /* else both are one */
   if (buffers & PIPE_CLEAR_COLOR0 && c->fb.cbufs[0]) {
      m |= 1;
      float f[4] = {color->f[0], color->f[1], color->f[2],
                    opaque_target(c) ? 1 : color->f[3]};
      reg(c, CLEAR_COLOR, rgba(f));
      if (full) {
         c->full_color = c->cmap_full = true;
         c->cmap_color = stored(rgba(f));
      }
      c->black = full && !(rgba(color->f) & 0xFFFFFF);
   }
   if (c->drawn)
      c->draws = ~0u >> 1; /* not a single draw any more */
   if (c->fb.zsbuf) {
      if (buffers & PIPE_CLEAR_DEPTHSTENCIL) {
         c->deep = true;
         c->depth_dead = false;
      }
      if (buffers & PIPE_CLEAR_STENCIL)
         mf_resource(c->fb.zsbuf->texture)->stencil = true;
      if (buffers & PIPE_CLEAR_DEPTH) {
         m |= 2;
         reg(c, CLEAR_DEPTH,
             c->screen->less & LESS_PIXELS
                ? 0
                : (uint32_t)lrint(CLAMP(depth, 0., 1.) * 16777215));
         c->far = full && depth >= 1;
      }
      if (buffers & PIPE_CLEAR_STENCIL) {
         m |= 4;
         reg(c, CLEAR_STENCIL, st & 255);
      }
      if (full && m & 2 &&
          (m & 4 || !util_format_has_stencil(
                       util_format_description(c->fb.zsbuf->format)) ||
           !mf_resource(c->fb.zsbuf->texture)->stencil))
         c->full_depth = true; /* a stencil never used need not be kept */
   }
   hold(c, m, min, max);
}

/* ---- what the draw module calls with finished vertices ---- */
static struct mf_context *
ctx(struct vbuf_render *r)
{
   return container_of(r, struct mf_context, render);
}
static const struct vertex_info *
vertex_info(struct vbuf_render *r)
{
   struct mf_context *c = ctx(r);
   memset(&c->vinfo, 0, sizeof c->vinfo);
   draw_emit_vertex_attr(
      &c->vinfo, EMIT_4F,
      draw_find_shader_output(c->draw, TGSI_SEMANTIC_POSITION, 0));
   if (c->var && c->var->ok)
      for (unsigned k = 0; k < c->var->p.inputs; k++)
         draw_emit_vertex_attr(
            &c->vinfo, EMIT_4F,
            draw_find_shader_output(c->draw, c->var->p.all[k].name,
                                    c->var->p.all[k].index));
   draw_compute_vertex_size(&c->vinfo);
   return &c->vinfo;
}
static boolean
allocate(struct vbuf_render *r, ushort size, ushort n)
{
   struct mf_context *c = ctx(r);
   if (c->verts_room < (unsigned)size * n) {
      align_free(c->verts);
      c->verts_room = size * n;
      c->verts = align_malloc(c->verts_room, 16);
   }
   c->vsize = size;
   c->nverts = n;
   c->vaddr = 0;
   return c->verts != NULL;
}
static void *
map(struct vbuf_render *r)
{
   return ctx(r)->verts;
}
static void
unmap(struct vbuf_render *r, ushort lo, ushort hi)
{
   ctx(r)->nverts = hi + 1;
   ctx(r)->vaddr = 0;
}
static void
primitive(struct vbuf_render *r, enum pipe_prim_type p)
{
   ctx(r)->prim = p;
}
static void
release(struct vbuf_render *r)
{
}
static void
view_index(struct vbuf_render *r, unsigned i)
{
}
static void
render_destroy(struct vbuf_render *r)
{
}

static int32_t
fix(float x)
{
   return x > -32768 && x < 32768 ? mf_round(x * 256)
          : x > 0                 ? 8191 << 8
                                  : -(8191 << 8);
}

static uint32_t
vertices(struct mf_context *c, unsigned n,
         unsigned bytes) /* room in the arena, noted for pieces() */
{
   uint32_t a = arena(c, n * bytes + 16);
   if (c->nruns == c->runs_room) {
      c->runs_room = c->runs_room ? 2 * c->runs_room : 64;
      c->runs = realloc(c->runs, c->runs_room * sizeof *c->runs);
   }
   c->runs[c->nruns++] = (struct mf_verts){a, n, bytes};
   return a;
}

/* put together beside the memory, which takes whole bursts best; may write up
 * to 12 bytes past the last varying, see vertices() */
static void
vertex(uint8_t *o, const float *f, const struct mf_prog *p)
{
   union {
      int32_t i[4];
      float f[4 + 4 * 8 + 4];
   } t;
   float *q = t.f + 4;
   t.i[0] = fix(f[0]);
   t.i[1] = fix(f[1]);
   t.i[2] = mf_depth24(f[2]);
   t.f[3] = f[3];
   for (unsigned k = 0; k < p->varyings; k++) {
      const unsigned n = p->var[k].comps;
      const struct mf_varying *const v = &p->var[k];
      for (unsigned x = 0; x < n; x++)
         q[x] = f[4 + 4 * v->from[x] + v->sel[x]];
      q += n;
   }
#if defined(__ARM_NEON) && defined(__arm__)
   for (const float *s = t.f; s < q; s += 4, o += 16)
      vst1q_f32((float *)o, vld1q_f32(s));
#else
   memcpy(o, t.f, (q - t.f) * 4);
#endif
}

/* A line covers, in each column (or row, if it is steep), the pixels whose
   centres lie within half the width of it. By the diamond-exit rule it starts
   and ends half a pixel early. So both ends move back by half a pixel along the
   line, with everything they carry, and a parallelogram is drawn. Mesa's draw
   module has a simpler version that is up to a pixel off. */
static void
line(uint8_t *o, unsigned bytes, const float *a, const float *b,
     const struct mf_prog *p, float width)
{
   float v[2][4 + 4 * 8], dx = b[0] - a[0], dy = b[1] - a[1];
   const bool steep = fabsf(dy) >= fabsf(dx);
   const float len = MAX2(fabsf(dx), fabsf(dy)), s = len > 0 ? .5f / len : 0;
   const unsigned n = 4 + 4 * p->inputs;
   for (int e = 0; e < 2; e++) {
      const float *f = e ? b : a, w = f[3] - s * (b[3] - a[3]);
      const bool far = w > 0 && a[3] > 0 && b[3] > 0;
      v[e][0] = f[0] - s * dx;
      v[e][1] = f[1] - s * dy;
      v[e][2] = f[2] - s * (b[2] - a[2]);
      v[e][3] = far ? w : f[3];
      for (unsigned k = 4; k < n; k++)
         v[e][k] = far ? (f[k] * f[3] - s * (b[k] * b[3] - a[k] * a[3])) / w
                       : f[k]; /* linear after division by w */
   }
   const float h =
      width / 2 *
      ((steep ? dy > 0 : dx < 0) ? 1 : -1); /* always the same way round */
   for (int k = 0; k < 4; k++) {
      float t[4 + 4 * 8];
      memcpy(t, v[k >> 1], n * 4);
      t[!steep] += k & 1 ? h : -h;
      vertex(o + k * bytes, t, p);
   }
}

static void
emit(struct mf_context *c, const ushort *idx, unsigned start, unsigned n)
{
   const enum pipe_prim_type m = c->prim;
   const bool lines = m == PIPE_PRIM_LINES || m == PIPE_PRIM_LINE_STRIP ||
                      m == PIPE_PRIM_LINE_LOOP;
   unsigned bytes = 16;
   const unsigned count = m == PIPE_PRIM_LINES        ? n / 2
                          : m == PIPE_PRIM_LINE_STRIP ? MAX2(n, 1) - 1
                          : m == PIPE_PRIM_LINE_LOOP && n > 1
                             ? n
                             : mf_triangles(m, n);
   if (!count || !c->var || !c->var->ok)
      return;
   const struct mf_prog *p = &c->var->p;
   for (unsigned k = 0; k < p->varyings; k++)
      bytes += 4 * p->var[k].comps;
   bytes = align(bytes, 8);
#define AT(k) (idx ? idx[k] : start + (k))
   if (lines) {
      const float width = MAX2(roundf(c->rast->gl.line_width), 1);
      for (unsigned at = 0; at < count; at += 4096) {
         const unsigned k = MIN2(count - at, 4096);
         c->lines = true;
         const bool go = state(c, k * (4 * bytes + 12) + 160);
         c->lines = false;
         if (!go)
            return;
         const uint32_t va = vertices(c, 4 * k, bytes), ia = arena(c, k * 12);
         uint16_t *i = (uint16_t *)(c->screen->mem + ia);
         for (unsigned l = 0; l < k; l++) {
            const unsigned e = at + l, q = m == PIPE_PRIM_LINES ? 2 * e : e,
                           r = q + 1 == n ? 0 : q + 1;
            static const uint8_t o[6] = {0, 1, 2, 2, 1, 3};
            line(c->screen->mem + va + 4 * l * bytes, bytes,
                 (const float *)(c->verts + AT(q) * c->vsize),
                 (const float *)(c->verts + AT(r) * c->vsize), p, width);
            for (int x = 0; x < 6; x++)
               *i++ = 4 * l + o[x];
         }
         word(c, P_DRAW << 24 | (VARYINGS + p->varyings) << 16);
         word(c, va);
         word(c, k * 6);
         word(c, ia);
      }
      return;
   }
   if (!state(c, c->nverts * bytes + count * 6 + 160))
      return;
   if (!c->vaddr || c->vaddr_of != c->var) {
      c->vaddr_of = c->var;
      c->vaddr = vertices(c, c->nverts, bytes);
      for (unsigned v = 0; v < c->nverts; v++)
         vertex(c->screen->mem + c->vaddr + v * bytes,
                (const float *)(c->verts + v * c->vsize), p);
   }
   uint32_t ia = arena(c, count * 6);
   uint16_t *i = (uint16_t *)(c->screen->mem + ia);
   MF_TRIANGLES(i, m, count, AT)
   word(c, P_DRAW << 24 | (VARYINGS + p->varyings) << 16);
   word(c, c->vaddr);
   word(c, count * 3);
   word(c, ia);
   if (c->screen->trace)
      note(c, c->screen->mem + c->vaddr, bytes,
           (const uint16_t *)(c->screen->mem + ia), count * 3);
}
/* What a draw's vertices make unnecessary. Repeating a texture that is not a
   power of two costs instructions at every pixel: GL repeats by default, and
   most programs never leave the texture. Coordinates are divided by q in all of
   GLES 1's shaders, and it is nearly always 1. */
static bool
within(struct mf_context *c, const int *src, unsigned k, unsigned comp,
       float lo, float hi) /* src: a direct draw's outputs; else the vertices
                              are the draw module's, or the GPU's: reach */
{
   if (c->reach)
      return c->reach->lo[k][comp] >= lo && c->reach->hi[k][comp] <= hi;
   if (src)
      return mf_direct_within(&c->batch, src[k], comp, lo, hi);
   for (unsigned n = 0; n < c->nverts; n++) {
      const float f =
         ((const float *)(c->verts + n * c->vsize))[4 + 4 * k + comp];
      if (!(f >= lo && f <= hi))
         return false;
   }
   return true;
}
static struct mf_variant *
inside(struct mf_context *c, const int *src)
{
   struct mf_variant *v = c->var;
   if (!v || !v->ok)
      return v;
   struct mf_key key = v->key;
   bool less = false;
   for (unsigned u = 0; u < MF_UNITS; u++) {
      const struct mf_coord *q = &c->fs->coord[u];
      unsigned k = 0;
      if (!q->ok || !(key.wrap[u] || q->proj))
         continue;
      while (k < v->p.inputs &&
             (v->p.all[k].name != q->name || v->p.all[k].index != q->index))
         k++;
      if (k == v->p.inputs)
         continue;
      if (q->proj) {
         if (!within(c, src, k, q->q, 1, 1))
            continue;
         key.q1 |= 1 << u;
         less = true;
         if (!key.wrap[u])
            continue;
      }
      if (within(c, src, k, q->s, 0, 1) && within(c, src, k, q->t, 0, 1)) {
         key.wrap[u] = 0;
         less = true;
      }
   }
   /* most sprites are drawn in plain white: a colour neither to interpolate nor
    * to multiply by */
   for (unsigned k = 0; k < v->p.inputs; k++) {
      bool one = true;
#if defined(__ARM_NEON)
      if (src && c->screen->sprites && !c->batch.late && v->p.all[k].comps == 4)
         one = mf_direct_ones(&c->batch, src[k]);
      else
#endif
         for (unsigned x = 0; x < v->p.all[k].comps && one; x++)
            one = within(c, src, k, x, 1, 1);
      if (one) {
         key.ones |= 1 << k;
         less = true;
      }
   }
   if (!less)
      return v;
   struct mf_variant *w = keyed(c, &key);
   return w->ok ? w : v;
}
/* A texture that is one colour where a triangle reads it need not be read: the
   shadow under a ball, stretched over a whole floor. The shader gets a variant
   with that colour in its place. This goes by triangles, and only where the
   level of detail, as far as it can be bounded from the corners, keeps to the
   levels that have the colour there. */
struct bare {
   struct mf_variant *v;
   unsigned n;
   struct {
      unsigned k, s, t, q, levels;
      bool proj;
      const struct mf_plain *p;
      float w, h;
   } u[MF_UNITS];
};
static bool
bare(struct mf_context *c, const struct mf_variant *v, struct bare *b)
{
   b->n = 0;
   if (!c->screen->plain || !v || !v->ok || util_bitcount(c->fs->samplers) < 2)
      return false;
   struct mf_key key = v->key;
   for (unsigned u = 0; u < MF_UNITS; u++) {
      const struct pipe_sampler_view *w =
         c->fs->samplers >> u & 1 ? c->view[u] : NULL;
      const struct pipe_sampler_state *s = c->samp[u];
      const struct mf_coord *q = &c->fs->coord[u];
      unsigned k = 0;
      bool less = false;
      if (!w || !s || !q->ok || q->bias ||
          w->texture->target != PIPE_TEXTURE_2D ||
          w->format != w->texture->format || w->u.tex.first_level ||
          s->wrap_s != PIPE_TEX_WRAP_CLAMP_TO_EDGE ||
          s->wrap_t != PIPE_TEX_WRAP_CLAMP_TO_EDGE || s->lod_bias != 0)
         continue;
      struct mf_resource *r = mf_resource(w->texture);
      if (!r->plain.asked && ++r->plain.draws >= 8)
         mf_plain(c->screen, r); /* not for one that changes all the time */
      if (!r->plain.asked || !r->plain.levels || r->written)
         continue;
      while (k < v->p.inputs &&
             (v->p.all[k].name != q->name || v->p.all[k].index != q->index))
         k++;
      if (k == v->p.inputs)
         continue;
      for (int x = 0; x < 4; x++) {
         uint8_t *z = &key.swz[u][x];
         if (*z < 4 && r->plain.comps >> *z & 1) {
            *z = r->plain.ones >> *z & 1 ? 5 : 4;
            less = true;
         }
      }
      if (!less)
         continue;
      b->u[b->n].k = k;
      b->u[b->n].s = q->s;
      b->u[b->n].t = q->t;
      b->u[b->n].q = q->q;
      b->u[b->n].proj = q->proj;
      b->u[b->n].p = &r->plain;
      b->u[b->n].w = w->texture->width0;
      b->u[b->n].h = w->texture->height0;
      b->u[b->n++].levels = s->min_mip_filter == PIPE_TEX_MIPFILTER_NONE
                               ? 1
                               : w->texture->last_level + 1;
   }
   if (!b->n)
      return false;
   b->v = keyed(c, &key);
   return b->v->ok && b->v->p.n < v->p.n;
}
static bool
beyond(const float *b, const float s[3], const float t[3])
{
   return (s[0] < b[0] && s[1] < b[0] && s[2] < b[0]) ||
          (s[0] > b[2] && s[1] > b[2] && s[2] > b[2]) ||
          (t[0] < b[1] && t[1] < b[1] && t[2] < b[1]) ||
          (t[0] > b[3] && t[1] > b[3] && t[2] > b[3]);
}
static bool
bares(struct mf_context *c, const struct bare *b, const int *src,
      const unsigned i[3]) /* src as for within() */
{
   for (unsigned u = 0; u < b->n; u++) {
      float o[3][8], s[3], t[3];
      const struct mf_plain *p = b->u[u].p;
      for (int j = 0; j < 3; j++) {
         if (src) {
            if (src[b->u[u].k] < 0)
               return false;
            mf_direct_corner(&c->batch, i[j], src[b->u[u].k], o[j]);
         } else {
            const float *f = (const float *)(c->verts + i[j] * c->vsize);
            memcpy(o[j], f, 16);
            memcpy(o[j] + 4, f + 4 + 4 * b->u[u].k, 16);
         }
         if (b->u[u].proj && !(fabsf(o[j][4 + b->u[u].q] - 1) < 1e-4f))
            return false;
         s[j] = o[j][4 + b->u[u].s];
         t[j] = o[j][4 + b->u[u].t];
      }
      if (!beyond(p->box[0], s, t))
         return false;
      if (b->u[u].levels == 1)
         continue;
      /* s * 1/w and 1/w are linear on the screen. The slope of s is N / W^2, N
       * linear too, so no more than the corners' greatest N / W by the least W,
       * here that of the pixels around */
      const float x1 = o[1][0] - o[0][0], y1 = o[1][1] - o[0][1],
                  x2 = o[2][0] - o[0][0], y2 = o[2][1] - o[0][1],
                  d = 1 / (x1 * y2 - x2 * y1), *const z[2] = {s, t};
      float rho = 0, g[2][2], W[3] = {o[0][3], o[1][3], o[2][3]};
      const float wx = ((W[1] - W[0]) * y2 - (W[2] - W[0]) * y1) * d,
                  wy = ((W[2] - W[0]) * x1 - (W[1] - W[0]) * x2) * d,
                  least = MIN3(W[0], W[1], W[2]),
                  low = least - fabsf(wx) - fabsf(wy);
      if (!(low > least * .7f))
         return false;
      for (int k = 0; k < 2; k++) {
         const float a0 = z[k][0] * W[0], a1 = z[k][1] * W[1] - a0,
                     a2 = z[k][2] * W[2] - a0, ax = (a1 * y2 - a2 * y1) * d,
                     ay = (a2 * x1 - a1 * x2) * d,
                     size = k ? b->u[u].h : b->u[u].w;
         g[k][0] = g[k][1] = 0;
         for (int j = 0; j < 3; j++) {
            g[k][0] = MAX2(g[k][0], fabsf(ax - z[k][j] * wx) * size / low);
            g[k][1] = MAX2(g[k][1], fabsf(ay - z[k][j] * wy) * size / low);
         }
      }
      for (int e = 0; e < 2; e++)
         rho = MAX2(rho, MAX2(g[0][e], g[1][e]) + MIN2(g[0][e], g[1][e]) / 2);
      unsigned l = 1;
      for (float f = 1.5f * rho; l < b->u[u].levels && !(f < 2); l++)
         f /= 2; /* 1.5: N too is a little greater beside the triangle */
      l = MIN2(l, b->u[u].levels - 1);
      if (l >= p->levels || !beyond(p->box[l], s, t))
         return false;
   }
   return true;
}
static void
emits(struct mf_context *c, const ushort *idx, unsigned start, unsigned n)
{
   struct mf_variant *v = c->var;
   struct bare z;
   c->var = inside(c, NULL);
   if (c->prim == PIPE_PRIM_TRIANGLES && bare(c, c->var, &z)) {
      unsigned k = 0;
      for (; k + 2 < n; k += 3) {
         const unsigned i[3] = {idx ? idx[k] : start + k,
                                idx ? idx[k + 1] : start + k + 1,
                                idx ? idx[k + 2] : start + k + 2};
         if (!bares(c, &z, NULL, i))
            break;
      }
      if (k + 2 >= n)
         c->var = z.v;
   }
   emit(c, idx, start, n);
   c->var = v;
}
static void
elements(struct vbuf_render *r, const ushort *i, uint n)
{
   emits(ctx(r), i, 0, n);
}
static void
arrays(struct vbuf_render *r, unsigned start, uint n)
{
   emits(ctx(r), NULL, start, n);
}

/* PND_ES2_SCALER=1: a window's picture that is nothing but a texture, enlarged by
   a whole number to the window's size, need not be drawn. The core takes a size
   with every picture, and its scaler shows the texture at the same place. Games
   with small pixels end most frames like that. This gives the texture, if the
   triangles just drawn (two, i their corners) are such a picture. They have to
   be the first in the frame; finish_picture() sees to it that they are the last. */
static struct mf_resource *
refuse(struct mf_context *c, const char *why)
{
   static const char *told[12];
   for (unsigned i = 0; c->screen->scaler > 1 && i < 12 && told[i] != why; i++)
      if (!told[i]) {
         told[i] = why;
         fprintf(stderr, "pinedra scaler: not a picture, %s (%u instructions)\n",
                 why, c->var->p.n);
         break;
      }
   return NULL;
}
static struct mf_resource *
scaled(struct mf_context *c, const uint16_t *i, unsigned tris, const int *src)
{
   const struct mf_batch *b = &c->batch;
   const struct mf_variant *v = c->var;
   const struct pipe_sampler_view *w = c->view[0];
   const struct pipe_sampler_state *s = c->samp[0];
   const struct pipe_rt_blend_state *t = &c->blend->rt[0];
   const struct mf_coord *q = &c->fs->coord[0];
   const struct pipe_surface *to = c->fb.nr_cbufs ? c->fb.cbufs[0] : NULL;
   if (tris != 2 || !to || !mf_resource(to->texture)->dt || !v->p.copies ||
       v->p.kill || !w || !s || !q->ok || q->bias ||
       (q->proj && !(v->key.q1 & 1)) || v->key.wrap[0])
      return refuse(c, "it is not two triangles of a plain copy");
   struct mf_resource *r = mf_resource(w->texture);
   const unsigned W = c->fb.width, H = c->fb.height, x = r->base.width0,
                  y = r->base.height0;
   if (w->texture->target != PIPE_TEXTURE_2D || r->base.last_level ||
       r->base.array_size != 1 || !r->rows || !r->written || r->dt ||
       r->cpp != 4 || mf_is_depth(r->base.format) ||
       util_format_is_srgb(w->format) || util_format_is_srgb(r->base.format) ||
       v->key.swz[0][0] != 0 || v->key.swz[0][1] != 1 || v->key.swz[0][2] != 2 ||
       W % x || H % y || W / x != H / y)
      return refuse(c, "the texture is none that was drawn");
   if (s->min_img_filter != PIPE_TEX_FILTER_NEAREST ||
       s->mag_img_filter != PIPE_TEX_FILTER_NEAREST)
      return refuse(c, "its filter is not the nearest pixel");
   if ((t->colormask & 7) != 7 ||
       (t->blend_enable &&
        !(c->black && t->rgb_func == PIPE_BLEND_ADD &&
          t->rgb_src_factor == PIPE_BLENDFACTOR_ONE))) /* what is added to it is
                                                          black */
      return refuse(c, "it is blended or masked");
   if (c->fb.zsbuf &&
       (c->zsa->stencil[0].enabled ||
        (c->zsa->depth_enabled &&
         !(c->zsa->depth_func == PIPE_FUNC_ALWAYS ||
           (c->zsa->depth_func == PIPE_FUNC_LEQUAL && c->far)))))
      return refuse(c, "of the depth test");
   if (c->rast->gl.scissor &&
       (c->scissor.minx || c->scissor.miny || c->scissor.maxx < W ||
        c->scissor.maxy < H))
      return refuse(c, "of the scissor");
   for (int k = 0; k < 2; k++) {
      const float a = fabsf(c->viewport.scale[k]), m = c->viewport.translate[k];
      if (m - a > 0 || m + a < (k ? H : W))
         return refuse(c, "of the viewport");
   }
   unsigned in = 0, sum[2] = {0}, seen[2] = {0};
   while (in < v->p.inputs &&
          (v->p.all[in].name != q->name || v->p.all[in].index != q->index))
      in++;
   if (in == v->p.inputs || src[in] < 0)
      return refuse(c, "its coordinates are not found");
   float one = 0;
   for (unsigned k = 0; k < 6; k++) {
      const int32_t *p = b->xy[i[k]];
      const bool right = p[0] != 0, low = p[1] != 0;
      float o[8];
      if ((right && p[0] != (int)W * 256) || (low && p[1] != (int)H * 256))
         return refuse(c, "it is not the whole texture on the whole window");
      mf_direct_corner(b, i[k], src[in], o);
      if (!k)
         one = o[3];
      if (o[3] != one || !(fabsf(o[4 + q->s] - right) * W < 1 / 64.f) ||
          !(fabsf(o[4 + q->t] - low) * H < 1 / 64.f))
         return refuse(c, "it is not the whole texture on the whole window");
      sum[k / 3] += right + 2 * low;
      seen[k / 3] |= 1 << (right + 2 * low);
   }
   /* each has three of the four corners, and what one lacks the other has: two
      corners across from each other */
   return util_bitcount(seen[0]) == 3 && util_bitcount(seen[1]) == 3 &&
                (6 - sum[0]) + (6 - sum[1]) == 3
             ? r
             : refuse(c, "its triangles overlap");
}

/* four of mf_f24() */
static inline void
f24x4(uint32_t *o, const float *x)
{
#ifdef __ARM_NEON
   const uint32x4_t u = vreinterpretq_u32_f32(vld1q_f32(x)),
                    s = vandq_u32(vshrq_n_u32(u, 8), vdupq_n_u32(0x800000)),
                    /* rounded to 16 bits of mantissa, a carry goes into the exponent */
                    r = vshrq_n_u32(vaddq_u32(vandq_u32(u, vdupq_n_u32(0x7FFFFFFF)),
                                              vdupq_n_u32(0x40)), 7),
                    big = vcgeq_u32(r, vdupq_n_u32(192 << 16)),
                    some = vcgeq_u32(r, vdupq_n_u32(65 << 16));
   uint32x4_t v = vsubq_u32(r, vdupq_n_u32(64 << 16));
   v = vbslq_u32(big, vdupq_n_u32(0x7FFFFF), v);
   vst1q_u32(o, vandq_u32(vorrq_u32(v, s), some));
#else
   for (int k = 0; k < 4; k++)
      o[k] = mf_f24(x[k]);
#endif
}
static uint32_t vertex_uniform(const struct mf_context *, const struct mf_scalar *);

enum { EXACT = 1 << 17 }; /* whole numbers up to this one have their exact 17 bits */
/* the window positions as four words of a vertex each: x, y in pixels, z behind the
 * nearest one, 1/w */
static bool
positions(const struct mf_kept *k)
{
   struct mf_ready *const r = k->ready;
   if (r->made)
      return true;
   if (r->room < k->n) {
      FREE(r->pos);
      r->room = align(k->n + k->n / 4, 4);
      if (!(r->pos = MALLOC(r->room * sizeof *r->pos))) {
         r->room = 0;
         return false;
      }
   }
   /* The GPU has 17 bits for a depth of 24. So it gets how far each is behind the
      nearest one, and adds that one as a polygon offset: exact, as both are whole
      numbers. Not the vertices beyond a plane: their triangles are the CPU's */
   int32_t near = 0xFFFFFF, far = 0;
   for (unsigned v = 0; v < k->n; v++)
      if (!k->clipped || !k->mask[v]) {
         const int32_t z = ((const int32_t *)k->win)[v / 4 * 16 + 8 + v % 4];
         near = MIN2(near, z);
         far = MAX2(far, z);
      }
   near = far <= EXACT ? 0 : MIN2(near, far);
   r->near = near;
   r->deep = far - near > EXACT;
   for (unsigned v = 0; v < k->n; v += 4) {
      const float *const w = k->win + 4 * v;
      const int32_t *const i = (const int32_t *)w;
      float f[4][4];
      uint32_t o[4][4], q[4][4];
#ifdef __ARM_NEON
      const float32x4_t to = vdupq_n_f32(1 / 256.f);
      vst1q_f32(f[0], vmulq_f32(vcvtq_f32_s32(vld1q_s32(i)), to));
      vst1q_f32(f[1], vmulq_f32(vcvtq_f32_s32(vld1q_s32(i + 4)), to));
      vst1q_f32(f[2], vcvtq_f32_s32(vsubq_s32(vld1q_s32(i + 8), vdupq_n_s32(near))));
      vst1q_f32(f[3], vld1q_f32(w + 12));
#else
      for (unsigned l = 0; l < 4; l++) {
         f[0][l] = i[l] * (1 / 256.f);
         f[1][l] = i[4 + l] * (1 / 256.f);
         f[2][l] = i[8 + l] - near;
         f[3][l] = w[12 + l];
      }
#endif
      for (unsigned x = 0; x < 4; x++)
         f24x4(q[x], f[x]);
#ifdef __ARM_NEON
      const uint32x4x4_t turned = {{vld1q_u32(q[0]), vld1q_u32(q[1]), vld1q_u32(q[2]), vld1q_u32(q[3])}};
      vst4q_u32(o[0], turned);
#else
      for (unsigned x = 0; x < 4; x++)
         for (unsigned l = 0; l < 4; l++)
            o[l][x] = q[x][l];
#endif
      memcpy(r->pos + v, o, MIN2(k->n - v, 4) * 16);
   }
   r->in = 0;
   for (unsigned j = 0; j < k->tris; j++) {
      const uint16_t *const t = k->t + 3 * j;
      r->in += !k->clipped || !(k->mask[t[0]] | k->mask[t[1]] | k->mask[t[2]]);
   }
   return r->made = true;
}
/* A pass over vertices that stay the same, with positions that the ARM has found, for
   this pass or an earlier one: the GPU does the varyings. All these passes take the
   same numbers, so GL_EQUAL holds. false: it is the ARM's. Triangles across a plane
   are the caller's */
enum { FEW = 24 }; /* vertices: fewer are not worth a run of the vertex unit */
static bool
placed(struct mf_context *c, const struct mf_kept *k, unsigned *drawn, unsigned *why)
{
   const struct mf_screen *const s = c->screen;
   struct mf_variant *const v = c->var;
   *why = MF_LEFT_FEW;
   if (k->n < FEW)
      return false;
   *why = MF_LEFT_REST;
   if (s->large || c->split || s->trace || s->less || !fits(c) || k->n > 65535)
      return false;
   if (v->placed_vs != c->vs->id) {
      v->placed = mf_vprog(c, &v->p, true);
      v->placed_vs = v->placed ? c->vs->id : 0;
   }
   const struct mf_vprog *const g = v->placed;
   if (!g || !g->ok)
      return false;
   const unsigned words = align(g->words, 2), own = words - 4, n = k->n;
   struct mf_rows *const rows = own ? mf_rows(c, g, k->lowest, k->highest) : NULL;
   if (own) {
      if (!rows) {
         *why = MF_LEFT_DATA;
         return false;
      }
      for (unsigned i = 0; i < n; i++)
         if (!rows->chunk[k->use[i] / MF_ROWS] && !mf_rows_make(c, rows, k->use[i] / MF_ROWS))
            return false;
   }
   const struct pipe_rasterizer_state *const p = &c->rast->gl;
   if (p->offset_tri && (p->offset_scale || p->offset_units))
      return false; /* the sum with the depth would not be exact */
   if (!positions(k) || !k->ready->in)
      return false;
   *why = MF_LEFT_DEEP;
   if (k->ready->deep)
      return false;
   struct mf_ready *const r = k->ready;
   unsigned bytes = 16;
   for (unsigned j = 0; j < v->p.varyings; j++)
      bytes += 4 * v->p.var[j].comps;
   bytes = align(bytes, 8);
   const unsigned slots = g->p.slots,
                  size = n * (bytes + words * 4) + MAX2(slots, 1) * 16 + r->in * 6 + 1024;
   if (size + 4096 > c->arena_size)
      return false;
   c->z_near = r->near;
   const bool in_picture = state(c, size);
   c->z_near = 0;
   if (!in_picture)
      return true;
   if (r->ia_seq != c->seq) {
      r->ia = arena(c, r->in * 6);
      r->ia_seq = c->seq;
      uint16_t *o = (uint16_t *)(s->mem + r->ia);
      if (r->in == k->tris)
         memcpy(o, k->t, r->in * 6);
      else
         for (unsigned j = 0; j < k->tris; j++) {
            const uint16_t *const t = k->t + 3 * j;
            if (!(k->mask[t[0]] | k->mask[t[1]] | k->mask[t[2]])) {
               memcpy(o, t, 6);
               o += 3;
            }
         }
   }
   const uint32_t in = arena(c, n * words * 4), u = arena(c, MAX2(slots, 1) * 16),
                  to = arena(c, n * bytes);
   uint32_t *o = (uint32_t *)(s->mem + in);
   for (unsigned i = 0; i < n; i++) {
      memcpy(o, r->pos[i], 16);
      o += 4;
      if (own) {
         const uint32_t at = k->use[i];
         const uint32_t *const a = rows->chunk[at / MF_ROWS] + at % MF_ROWS * own;
         for (unsigned w = 0; w < own; w += 2)
            memcpy(o + w, a + w, 8);
         o += own;
      }
   }
   uint32_t uni[128 * 4], sizes = 0;
   for (unsigned j = 0; j < slots * 4; j++)
      uni[j] = vertex_uniform(c, &g->p.slot[j / 4][j % 4]);
   memcpy(s->mem + u, uni, slots * 16);
   for (unsigned j = 0; j < g->p.varyings; j++)
      sizes |= (g->p.var[j].comps - 1) << 2 * j;
   word(c, P_VERTS << 24 | sizes << 8 | (g->p.varyings - 1) << 4 | v->p.varyings);
   word(c, g->addr);
   word(c, (g->p.n - 1) | slots << 10);
   word(c, u);
   word(c, in);
   word(c, to);
   word(c, n);
   word(c, P_DRAW << 24 | (VARYINGS + v->p.varyings) << 16);
   word(c, to);
   word(c, r->in * 3);
   word(c, r->ia);
   *drawn = r->in;
   c->gv.verts += n;
   c->gv.draws++;
   c->gv.tris += r->in;
   c->placed++;
   return true;
}
static bool equal(const struct mf_context *);
/* PND_ES2_DIRECT=3: the time for the positions, by the draws' vertices */
static void
count_shade(unsigned kind, unsigned corners, unsigned n, uint64_t begun)
{
   static const char *const name[9] = {"taken again", "below 24", "below 96", "below 400", "more",
                                     "EQUAL below 24", "EQUAL below 96", "EQUAL below 400", "EQUAL more"};
   static struct {
      unsigned long long draws, corners, n, ns;
   } t[9];
   static unsigned long long all, step[9][MF_STAGES + 1];
   uint64_t at = begun;
   const uint64_t end = os_time_get_nano(), ns = end - begun;
   for (unsigned k = 0; k < MF_STAGES; k++)
      if (mf_stage[k] >= at) { /* else not reached by this draw */
         step[kind][k] += mf_stage[k] - at;
         at = mf_stage[k];
      }
   step[kind][MF_STAGES] += end - at;
   t[kind].draws++;
   t[kind].corners += corners;
   t[kind].n += n;
   t[kind].ns += ns;
   if (++all % 20000)
      return;
   fprintf(stderr, "pinedra positions:");
   for (unsigned k = 0; k < 9; k++)
      fprintf(stderr, "%s %s %llu draws, %llu corners, %llu vertices, %.2f ms", k ? ";" : "", name[k],
              t[k].draws, t[k].corners, t[k].n, t[k].ns / 1e6);
   fprintf(stderr, "\n");
   for (unsigned k = 0; k < 9; k++)
      if (t[k].draws)
         fprintf(stderr, "pinedra steps, %s: us a draw: checks %.1f, search %.1f, indices %.1f, "
                         "setting up %.1f, shader %.1f, rest %.1f\n", name[k],
                 step[k][0] / 1e3 / t[k].draws, step[k][1] / 1e3 / t[k].draws,
                 step[k][2] / 1e3 / t[k].draws, step[k][3] / 1e3 / t[k].draws,
                 step[k][4] / 1e3 / t[k].draws, step[k][5] / 1e3 / t[k].draws);
   memset(step, 0, sizeof step);
   memset(t, 0, sizeof t);
}
static bool
direct(struct mf_context *c, const struct pipe_draw_info *info,
       const struct pipe_draw_start_count_bias *d)
{
   struct mf_batch *b = &c->batch;
   struct mf_variant *const v = c->var;
   int src[8];
   unsigned at = 0;
   uint32_t va[2] = {0};
   uint64_t seq[2] = {0};
   const uint64_t begun = c->screen->direct == 3 ? os_time_get_nano() : 0;
   const unsigned long long agains = c->agains;
   if (!mf_direct_shade(c, info, d))
      return false;
   if (begun)
      count_shade(c->agains != agains ? 0 : (b->n < 24 ? 1 : b->n < 96 ? 2 : b->n < 400 ? 3 : 4) + 4 * equal(c),
                  d->count, b->tris ? b->n : 0, begun);
   if (!b->tris) {
      mf_again_keep(c, NULL, 0);
      return true;
   }
   if (v->src_vs == c->vs->id)
      for (unsigned k = 0; k < v->p.inputs; k++)
         src[k] = v->src[k];
   else {
      bool all = true;
      for (unsigned k = 0; k < v->p.inputs; k++) {
         src[k] =
            draw_find_shader_output(c->draw, v->p.all[k].name, v->p.all[k].index);
         if (src[k] >= (int)b->nout)
            return false;
         v->src[k] = src[k];
         all &= src[k] >= 0; /* else the draw module may have it another time */
      }
      v->src_vs = all ? c->vs->id : 0;
   }
   unsigned drawn = 0;
   const unsigned n = b->tris,
                  cull = (c->rast->gl.cull_face & PIPE_FACE_BACK ? 1 : 0) |
                         (c->rast->gl.cull_face & PIPE_FACE_FRONT ? 2 : 0) |
                         !c->rast->gl.front_ccw << 2;
   if (b->tri_room < n) {
      FREE(b->tri);
      FREE(b->bare);
      FREE(b->cross);
      FREE(b->vis);
      b->tri_room = n + n / 2;
      b->tri = MALLOC(b->tri_room * 6);
      b->bare = MALLOC(b->tri_room);
      b->cross = MALLOC(b->tri_room);
      b->vis = MALLOC(b->tri_room + 4);
      if (!b->tri || !b->bare || !b->cross || !b->vis) {
         b->tri_room = 0;
         return false;
      }
   }
   /* Only sprite_pairs owns a dense, disposable list for this draw.
    * Never compact the persistent dedup cache or the caller's indices. */
   uint16_t *const t = b->paired ? b->elts : b->tri;
   if (!b->again) {
      mf_direct_triangles(c, t, cull, c->screen->direct == 2);
      mf_again_keep(c, t, cull);
   }
   /* Every corner of a pair is referenced. If all triangles were
    * definitely visible, no per-index marking or renumbering is needed.
    * Any uncertain visibility (including a partial vector) falls back. */
   bool complete = b->paired && !b->clipped && !(n & 3);
   if (complete) {
      for (unsigned i = 0; i < n; i += 4) {
         uint32_t vis;
         memcpy(&vis, b->vis + i, sizeof(vis));
         if (vis != 0x01010101u) {
            complete = false;
            break;
         }
      }
   }
   unsigned total = n, used = 0;
   unsigned why = MF_LEFT_LIST;
   if (b->kept.ready && placed(c, &b->kept, &drawn, &why)) {
      if (c->counted) {
         const unsigned corners = 3 * mf_triangles(info->mode, d->count);
         *c->counted -= corners;
         c->gv.corners += corners;
      }
      /* those across a plane are the CPU's, in every pass */
      total = 0;
      if (b->again && b->clipped) {
         mf_direct_taken(b);
         memcpy(t, b->again, n * 6);
      }
      for (unsigned j = 0; b->clipped && j < n; j++) {
         const uint16_t *const i = t + 3 * j;
         const uint8_t m0 = b->mask[i[0]], m1 = b->mask[i[1]], m2 = b->mask[i[2]];
         if (m0 & m1 & m2 || !(m0 | m1 | m2))
            continue;
         memmove(t + 3 * total++, i, 6);
      }
      if (total) {
         mf_direct_light(c, t, total);
         mf_direct_clip(c, t, total);
      }
      c->var = v;
      early(c, drawn);
      return true;
   }
   if (b->again) {
      mf_direct_taken(b);
      memcpy(t, b->again, n * 6);
      memset(b->vis, 1, n);
   }
   if (b->coarse) {
      c->gv.left[why]++;
      c->gv.left_corners[why] += 3 * mf_triangles(info->mode, d->count);
   }
   if (b->clipped) {
      /* Those beyond a plane are left out, those across one kept for the
       * clipper, the others kept if they reach a pixel: then only the kept
       * ones' vertices are lit, and only those of the ones not clipped sent */
      total = 0;
      for (unsigned j = 0; j < n; j++) {
         const uint16_t *i = t + 3 * j;
         const uint8_t m0 = b->mask[i[0]], m1 = b->mask[i[1]],
                       m2 = b->mask[i[2]];
         if (m0 & m1 & m2)
            continue;
         const bool x = (m0 | m1 | m2) != 0;
         if (!x && !mf_direct_kept(b, t, j, cull))
            continue;
         if (total != j)
            memcpy(t + 3 * total, i, 6);
         b->cross[total++] = x;
      }
      mf_direct_light(c, t, total);
      used = mf_direct_used_some(b, t, b->cross, total);
   }
   struct mf_variant *w = NULL;
   struct bare z;
   bool can = false;
   while (at < total) { /* the next ones that need no clipping, or the next
                           that do. Those that reach no pixel are left out */
      const unsigned from = at;
      unsigned kept = 0;
      int kind = -1;
      if (complete) {
         memset(b->mask, 1, b->n);
         kept = at = total;
         kind = 0;
      }
      for (; at < total; at++) {
         const uint16_t *i = t + 3 * at;
         const int x = b->clipped && b->cross[at];
         if (!b->clipped && !mf_direct_kept(b, t, at, cull))
            continue;
         if (kind < 0)
            kind = x;
         else if (x != kind)
            break;
         if (!b->clipped) /* for mf_direct_light() and mf_direct_used() */
            b->mask[i[0]] = b->mask[i[1]] = b->mask[i[2]] = 1;
         if (from + kept != at)
            memcpy(t + 3 * (from + kept), i, 6);
         kept++;
      }
      if (!kept)
         break;
      if (kind) {
         c->var = v;
         mf_direct_clip(c, t + 3 * from, kept);
         continue;
      }
      drawn += kept;
      if (!b->clipped)
         mf_direct_light(c, t + 3 * from, kept);
      c->var = v;
      if (!w) {
         w = inside(c, src);
         can = bare(c, w, &z);
      }
#define AREA(i)                                                                \
   ({                                                                          \
      const int32_t *p_ = b->xy[(i)[0]], *q_ = b->xy[(i)[1]],                  \
                    *r_ = b->xy[(i)[2]];                                       \
      fabsf((float)(q_[0] - p_[0]) * (r_[1] - p_[1]) -                         \
            (float)(r_[0] - p_[0]) * (q_[1] - p_[1])) /                        \
         131072;                                                               \
   })
      bool some = false;
      float all = 0;
      if (can)
         for (unsigned k = 0; k < kept; k++)
            all += AREA(t + 3 * (from + k));
      if (all >= 1000) { /* which can do without a texture; few pixels are not
                            worth another draw, nor the search */
         float px = 0;
         unsigned first = 0;
         for (unsigned k = 0; k <= kept; k++) {
            const uint16_t *i = t + 3 * (from + k);
            if (k < kept && (b->bare[k] = bares(
                                c, &z, src, (unsigned[3]){i[0], i[1], i[2]}))) {
               px += AREA(i);
               continue;
            }
            if (px < 1000)
               memset(b->bare + first, 0, k - first);
            else {
               b->bared += px;
               some = true;
            }
            px = 0;
            first = k + 1;
         }
      }
#undef AREA
      const unsigned m =
         complete ? b->n :
         b->clipped ? used : mf_direct_used(b, t + 3 * from, 3 * kept);
      for (unsigned k = 0, e; k < kept; k = e) {
         e = some ? k + 1 : kept;
         while (e < kept && b->bare[e] == b->bare[k])
            e++;
         const unsigned tris = e - k;
         const bool less = some && b->bare[k];
         c->var = less ? z.v : w;
         const struct mf_prog *const p = &c->var->p;
         unsigned bytes = 16;
         for (unsigned j = 0; j < p->varyings; j++)
            bytes += 4 * p->var[j].comps;
         bytes = align(bytes, 8);
         if (!state(c, m * bytes + tris * 6 + 320))
            break;
         if (!va[less] || seq[less] != c->seq) {
            va[less] = vertices(c, m, bytes);
            seq[less] = c->seq;
            mf_direct_vertices(c, p, src, c->screen->mem + va[less], bytes,
                               complete ? NULL : b->clipped ? b->used : b->mask); /* they differ
                                                in what they read */
            b->had += b->n;
            b->sent += m;
         }
         const uint32_t ia = arena(c, tris * 6);
         if (b->clipped)
            mf_direct_renamed(b, t + 3 * (from + k),
                              (uint16_t *)(c->screen->mem + ia), tris * 3);
         else
            memcpy(c->screen->mem + ia, t + 3 * (from + k), tris * 6);
         word(c, P_DRAW << 24 | (VARYINGS + p->varyings) << 16);
         word(c, va[less]);
         word(c, tris * 3);
         word(c, ia);
         if (c->screen->scaler && c->draws == 1 && c->fb.nr_cbufs &&
             c->fb.cbufs[0] && mf_resource(c->fb.cbufs[0]->texture)->dt)
            c->whole = scaled(c, t + 3 * (from + k), tris, src);
         if (c->screen->trace)
            note(c, c->screen->mem + va[less], bytes,
                 (const uint16_t *)(c->screen->mem + ia), tris * 3);
      }
   }
   if (c->screen->direct == 2 && b->seen >= 1000000) {
      fprintf(stderr,
              "pinedra direct: of %llu triangles %llu face away, %llu lie "
              "between the pixels, %llu miss the only one; of %llu vertices "
              "%llu lit, %llu sent; %llu pixels without a plain texture\n",
              b->seen, b->away, b->tiny, b->missed, b->had, b->lit, b->sent,
              b->bared);
      b->seen = b->away = b->tiny = b->missed = b->had = b->lit = b->sent =
         b->bared = 0;
   }
   c->var = v;
   early(c, drawn);
   return true;
}

/* PND_ES2_DIRECT=3: draws and vertices by the way they went (the direct path, or
 * Mesa's and why), a line for every 2,000,000 vertices */
static void
count_way(struct mf_context *c, const char *way, unsigned verts)
{
   static struct {
      const char *way;
      unsigned long long draws, verts;
   } t[32];
   static unsigned long long all;
   unsigned i = 0;
   while (i < 31 && t[i].way && t[i].way != way)
      i++;
   t[i].way = way;
   t[i].draws++;
   t[i].verts += verts;
   all += verts;
   if (all < 2000000)
      return;
   fprintf(stderr, "pinedra ways: of %llu vertices", all);
   for (i = 0; i < 32 && t[i].way; i++)
      fprintf(stderr, "%s %s %llu (%llu draws)", i ? ";" : ":", t[i].way,
              t[i].verts, t[i].draws);
   fprintf(stderr, "; %llu triangles clipped, %llu only at the sides; planes",
           c->clip_tris, c->clip_sides);
   for (int k = 0; k < 8; k++)
      fprintf(stderr, " %llu", c->clip_plane[k]);
   fprintf(stderr, "\n");
   memset(t, 0, sizeof t);
   memset(c->clip_plane, 0, sizeof c->clip_plane);
   all = c->clip_tris = c->clip_sides = 0;
}

/* The vertices shaded by the GPU, where the draw's buffers stay the same. What is
   beyond a plane is left out, and triangles that may need clipping are the
   CPU's, in their place among the others */
static void on_cpu(struct pipe_context *, const struct pipe_draw_info *,
                   unsigned id, const struct pipe_draw_start_count_bias *);
static bool
equal(const struct mf_context *c)
{
   return c->zsa && c->zsa->depth_enabled &&
          c->zsa->depth_func == PIPE_FUNC_EQUAL;
}
static struct mf_vprog *
vprog(struct mf_context *c, struct mf_variant *v)
{
   if (v->prog_vs != c->vs->id) {
      v->prog = mf_vprog(c, &v->p, false);
      v->prog_vs = v->prog ? c->vs->id : 0;
   }
   return v->prog;
}
/* a scalar of a vertex program's uniforms */
static uint32_t
vertex_uniform(const struct mf_context *c, const struct mf_scalar *x)
{
   const unsigned at = x->index * 4 + x->comp;
   return mf_f24(x->imm                       ? x->value
                 : x->index == MF_VIEW        ? c->viewport.scale[x->comp] * x->value
                 : x->index == MF_VIEW + 1    ? c->viewport.translate[x->comp] * x->value
                 : at < c->cb[0].size / 4     ? c->cb[0].data[at] * x->value
                                              : 0);
}
/* the four components of one of the uniforms that a skinned model's addresses pick */
static bool
bone_row(const struct mf_scalar *x)
{
   bool all = true;
   for (int k = 0; k < 4; k++)
      all &= !x[k].imm && x[k].value == 1 && x[k].comp == k && x[k].index == x->index;
   return all && x->index >= MF_BONE && x->index < MF_BONE + 1024 * MF_ADDRS;
}
static bool
on_gpu(struct pipe_context *p, const struct pipe_draw_info *info, unsigned id,
       const struct pipe_draw_start_count_bias *d)
{
   struct mf_context *c = mf_context(p);
   const struct mf_screen *s = c->screen;
   struct mf_variant *v = c->var;
   if (!s->verts || s->large || c->split || s->trace || s->less || !fits(c) ||
       mf_direct_plain(c, info) || !mf_triangles(info->mode, d->count) ||
       !mf_vs_ready(c->vs, c->cb[0].size))
      return false;
   const unsigned corners = 3 * mf_triangles(info->mode, d->count);
   if (c->exact || equal(c)) {
      *(c->counted = &c->gv.equal) += corners;
      return false;
   }
   struct mf_vprog *g = vprog(c, v);
   if (!g || !g->ok) {
      if (g && (!strcmp(g->p.error, "indirect register") ||
                !strcmp(g->p.error, "destination ADDR")))
         c->gv.indexed += corners;
      else
         c->gv.program += corners;
      return false;
   }
   /* Vertex programs take the units that draw the pixels, and a skinned model's are
      long: in OpenCE's a10 at 640 x 480 a picture took 80 ms with them and 68 without,
      at 320 x 240 47 and 62. By the target, which may be smaller than the window */
   if (g->p.addrs && s->verts_ask && c->fb.width * c->fb.height >= MF_LARGE_SKINNED) {
      c->gv.program += corners;
      return false;
   }
   bool kept = false;
   struct mf_still *t = mf_still(c, g, info, d, &kept);
   if (!t) {
      *(c->counted = kept ? &c->gv.equal : &c->gv.rest) += corners;
      return false;
   }
   /* the lighter program that inside() finds for the CPU's vertices. It takes
      other varyings, so other vertices, which have a copy of their own */
   struct mf_reach reach;
   mf_still_reach(c, t, g, &v->p, &reach);
   c->reach = &reach;
   struct mf_variant *const w = inside(c, NULL);
   c->reach = NULL;
   if (w != v) {
      struct mf_vprog *const g2 = vprog(c, w);
      struct mf_still *const t2 = g2 && g2->ok ? mf_still(c, g2, info, d, &kept) : NULL;
      if (t2) {
         c->var = v = w;
         g = g2;
         t = t2;
      }
   }
   /* few triangles, and a texture that is one colour in places: which of them
      need not read it only the CPU's vertices tell, and that is worth more */
   struct bare z;
   if (t->tris <= MF_BOX && bare(c, v, &z)) {
      c->gv.rest += corners;
      return false;
   }
   if (c->way_room < t->boxes) {
      FREE(c->way);
      c->way_room = t->boxes + 64;
      if (!(c->way = MALLOC(c->way_room))) {
         c->way_room = 0;
         return false;
      }
   }
   const unsigned kinds = mf_still_ways(c, t, g, c->way);
   unsigned across = 0, first = ~0u, last = 0, bytes = 16, drawn = 0;
   for (unsigned b = 0; b < t->boxes; b++)
      if (c->way[b] == MF_ACROSS)
         across++;
      else if (c->way[b] == MF_IN) {
         first = MIN2(first, t->box[b].first);
         last = MAX2(last, t->box[b].last);
      }
   if (kinds >> MF_ACROSS & 1 &&
       (info->mode != PIPE_PRIM_TRIANGLES || 2 * across > t->boxes))
      return false;
   for (unsigned k = 0; k < v->p.varyings; k++)
      bytes += 4 * v->p.var[k].comps;
   bytes = align(bytes, 8);
   /* a skinned model's groups have uniforms each */
   const unsigned n = last - first + 1, slots = g->p.slots, groups = MAX2(t->groups, 1),
                  uniforms = MAX2(slots, 1) * 16 * groups;
   if (kinds >> MF_IN & 1 && n * bytes + uniforms + 8192 > c->arena_size)
      return false;
   uint64_t seq = 0;
   uint32_t to = 0;
   for (unsigned b = 0, e; b < t->boxes; b = e) {
      const uint8_t way = c->way[b];
      for (e = b + 1; e < t->boxes && c->way[e] == way; e++)
         ;
      const unsigned tris = t->groups ? t->tris : MIN2(t->tris, e * MF_BOX) - b * MF_BOX;
      if (way == MF_OUT) {
         c->gv.out += tris;
         continue;
      }
      if (way == MF_ACROSS) {
         struct pipe_draw_start_count_bias part = *d;
         part.start += 3 * t->box[b].begin;
         part.count = 3 * (t->box[e - 1].end - t->box[b].begin);
         c->split = true;
         on_cpu(p, info, id, &part);
         c->split = false;
         c->var = v;
         c->gv.across += tris;
         continue;
      }
      if (!state(c, n * bytes + uniforms + 512))
         break;
      if (seq != c->seq) { /* once for a frame */
         const uint32_t u = arena(c, uniforms);
         uint32_t own[128 * 4], sizes = 0;
         uint16_t picked[128 * 4], rows[128];
         unsigned npicked = 0, nrows = 0;
         for (unsigned k = 0; k < slots * 4; k++) {
            const struct mf_scalar *x = &g->p.slot[k / 4][k % 4];
            if (!(k % 4) && t->groups && bone_row(x)) {
               rows[nrows++] = k;
               k += 3;
               continue;
            }
            if (!x->imm && t->groups && x->index >= MF_BONE &&
                x->index < MF_BONE + 1024 * MF_ADDRS) {
               picked[npicked++] = k;
               continue;
            }
            own[k] = vertex_uniform(c, x);
         }
         for (unsigned q = 0; q < groups; q++) {
            for (unsigned j = 0; j < nrows; j++) {
               const unsigned k = rows[j], pick = g->p.slot[k / 4][0].index - MF_BONE,
                              at = (t->group[q].at[pick >> 10] + (pick & 1023)) * 4;
               if (at + 3 < c->cb[0].size / 4)
                  f24x4(own + k, c->cb[0].data + at);
               else
                  for (unsigned x = 0; x < 4; x++)
                     own[k + x] = at + x < c->cb[0].size / 4 ? mf_f24(c->cb[0].data[at + x]) : 0;
            }
            for (unsigned j = 0; j < npicked; j++) {
               const unsigned k = picked[j];
               const struct mf_scalar *x = &g->p.slot[k / 4][k % 4];
               const unsigned pick = x->index - MF_BONE,
                              at = (t->group[q].at[pick >> 10] + (pick & 1023)) * 4 + x->comp;
               own[k] = mf_f24(at < c->cb[0].size / 4 ? c->cb[0].data[at] * x->value : 0);
            }
            memcpy(c->screen->mem + u + q * slots * 16, own, slots * 16);
         }
         for (unsigned k = 0; k < g->p.varyings; k++)
            sizes |= (g->p.var[k].comps - 1) << 2 * k;
         to = arena(c, n * bytes) - first * bytes;
         for (unsigned q = 0; q < groups; q++) {
            const unsigned at = t->groups ? t->group[q].first : first;
            word(c, P_VERTS << 24 | sizes << 8 | (g->p.varyings - 1) << 4 |
                       v->p.varyings);
            word(c, g->addr);
            word(c, (g->p.n - 1) | slots << 10);
            word(c, u + q * slots * 16);
            word(c, t->va + at * align(g->words, 2) * 4);
            word(c, to + at * bytes);
            word(c, t->groups ? t->group[q].n : n);
         }
         seq = t->seq = c->seq;
         c->gv.verts += n;
      }
      word(c, P_DRAW << 24 | (VARYINGS + v->p.varyings) << 16);
      word(c, to);
      word(c, tris * 3);
      word(c, t->ia + b * MF_BOX * 6);
      drawn += tris;
   }
   c->gv.draws++;
   c->gv.corners += corners;
   c->gv.tris += drawn;
   mf_equal_note(c, t, info, d);
   if (s->direct == 3)
      count_way(c, "shaded by the GPU", d->count);
   early(c, drawn);
   return true;
}

static void
draw(struct pipe_context *p, const struct pipe_draw_info *info, unsigned id,
     const struct pipe_draw_indirect_info *ind,
     const struct pipe_draw_start_count_bias *d, unsigned n)
{
   struct mf_context *c = mf_context(p);
   if (n > 1) {
      util_draw_multi(p, info, id, ind, d, n);
      return;
   }
   if (ind || !d[0].count || !info->instance_count || !c->fs || !c->vs ||
       !c->rast || !c->velems || c->rast->gl.rasterizer_discard)
      return;
   c->mode = info->mode;
   c->var = variant(c);
   if (!c->var->ok)
      return;
   const struct pipe_rasterizer_state *r = &c->rast->draw;
   const bool guard = c->band && mf_triangles(info->mode, 12) &&
                      r->fill_front == PIPE_POLYGON_MODE_FILL &&
                      r->fill_back == PIPE_POLYGON_MODE_FILL;
   if (guard != c->guard) {
      c->guard = guard;
      draw_set_driver_clipping(c->draw, false, false, guard, false);
   }
   c->counted = NULL;
   if (!on_gpu(p, info, id, d)) {
      c->batch.ranged = false;
      on_cpu(p, info, id, d);
      mf_equal_note(c, NULL, info, d);
   }
}
static void
on_cpu(struct pipe_context *p, const struct pipe_draw_info *info, unsigned id,
       const struct pipe_draw_start_count_bias *d)
{
   struct mf_context *c = mf_context(p);
   if (direct(c, info, d)) {
      if (c->screen->direct == 3)
         count_way(c, "direct", d[0].count);
      if (c->screen->trace == 2)
         mf_flush(c);
      return;
   }
   mf_again_off(c);
   if (c->screen->direct == 3 &&
       !(d[0].count > MF_PIECE &&
         (info->mode == PIPE_PRIM_TRIANGLES || info->mode == PIPE_PRIM_QUADS) &&
         !info->primitive_restart))
      count_way(c, c->why ? c->why : "a shader output", d[0].count);
   if (d[0].count > MF_PIECE &&
       (info->mode == PIPE_PRIM_TRIANGLES || info->mode == PIPE_PRIM_QUADS) &&
       !info->primitive_restart &&
       c->screen->direct) { /* too many vertices at once: in pieces of whole
                               triangles and quads */
      for (unsigned at = 0; at < d[0].count; at += MF_PIECE) {
         struct pipe_draw_start_count_bias e = d[0];
         e.start += at;
         e.count = MIN2(e.count - at, MF_PIECE);
         draw(p, info, id, NULL, &e, 1);
      }
      return;
   }
   for (unsigned i = 0; i < c->vbs; i++) {
      const void *b = c->vb[i].is_user_buffer ? c->vb[i].buffer.user : NULL;
      size_t size = ~0;
      if (!b) {
         if (!c->vb[i].buffer.resource)
            continue;
         b = mf_resource(c->vb[i].buffer.resource)->data;
         size = c->vb[i].buffer.resource->width0;
      }
      draw_set_mapped_vertex_buffer(c->draw, i, b, size);
   }
   if (info->index_size)
      draw_set_indexes(
         c->draw,
         info->has_user_indices ? info->index.user
                                : mf_resource(info->index.resource)->data,
         info->index_size,
         info->has_user_indices ? ~0 : info->index.resource->width0);
   draw_set_mapped_constant_buffer(c->draw, PIPE_SHADER_VERTEX, 0,
                                   c->cb[0].data, c->cb[0].size);
   draw_prepare_shader_outputs(c->draw);
   draw_vbo(c->draw, info, id, NULL, d, 1, 0);
   for (unsigned i = 0; i < c->vbs; i++)
      draw_set_mapped_vertex_buffer(c->draw, i, NULL, 0);
   if (info->index_size)
      draw_set_indexes(c->draw, NULL, 0, 0);
   draw_flush(c->draw);
   if (c->screen->trace == 2)
      mf_flush(c);
}

/* ---- state objects ---- */
#define COPY(T, NAME)                                                          \
   static void *NAME(struct pipe_context *p, const struct T *t)                \
   {                                                                           \
      struct T *s = MALLOC_STRUCT(T);                                          \
      if (s)                                                                   \
         *s = *t;                                                              \
      return s;                                                                \
   }
COPY(pipe_blend_state, create_blend)
COPY(pipe_depth_stencil_alpha_state, create_zsa)
   COPY(pipe_sampler_state,
        create_sampler) static void del(struct pipe_context *p, void *s)
{
   FREE(s);
}
static void
bind_blend(struct pipe_context *p, void *s)
{
   mf_context(p)->blend = s;
}
static void
bind_zsa(struct pipe_context *p, void *s)
{
   mf_context(p)->zsa = s;
}
static void *
create_rast(struct pipe_context *p, const struct pipe_rasterizer_state *t)
{
   struct mf_rast *r = CALLOC_STRUCT(mf_rast);
   r->gl = r->draw = *t;
   r->draw.cull_face = PIPE_FACE_NONE;
   r->draw.offset_tri = r->draw.offset_line = r->draw.offset_point =
      r->draw.light_twoside = 0;
   return r;
}
static void
bind_rast(struct pipe_context *p, void *s)
{
   struct mf_context *c = mf_context(p);
   if (c->rast == s)
      return;
   draw_set_rasterizer_state(c->draw, s ? &((struct mf_rast *)s)->draw : NULL,
                             s);
   c->rast = s;
} /* in this order: the draw module may bind the old one again while it flushes */
static void *
create_velems(struct pipe_context *p, unsigned n,
              const struct pipe_vertex_element *e)
{
   struct mf_velems *v = CALLOC_STRUCT(mf_velems);
   v->count = n;
   memcpy(v->v, e, n * sizeof *e);
   return v;
}
static void
bind_velems(struct pipe_context *p, void *s)
{
   struct mf_context *c = mf_context(p);
   c->velems = s;
   if (s)
      draw_set_vertex_elements(c->draw, c->velems->count, c->velems->v);
}
static struct tgsi_token *
tokens(struct pipe_context *p, const struct pipe_shader_state *t)
{
   return t->type == PIPE_SHADER_IR_NIR
             ? (struct tgsi_token *)nir_to_tgsi(t->ir.nir, p->screen)
             : tgsi_dup_tokens(t->tokens);
}
static void *
create_fs(struct pipe_context *p, const struct pipe_shader_state *t)
{
   struct mf_fs *f = CALLOC_STRUCT(mf_fs);
   struct tgsi_shader_info i;
   struct pipe_shader_state s = {.type = PIPE_SHADER_IR_TGSI};
   s.tokens = f->tokens = tokens(p, t);
   tgsi_scan_shader(f->tokens, &i);
   f->samplers = i.samplers_declared;
   f->face = i.uses_frontface;
   f->flags = mf_flags(f->tokens, f->flag, &f->factors, &f->limits);
   mf_coords(f->tokens, f->coord);
   for (unsigned k = 0; k < i.num_inputs && f->nin < 8; k++)
      if (i.input_semantic_name[k] != TGSI_SEMANTIC_POSITION &&
          i.input_semantic_name[k] != TGSI_SEMANTIC_FACE)
         f->in[f->nin++] = (struct mf_link){i.input_semantic_name[k],
                                            i.input_semantic_index[k], 0};
   f->draw = draw_create_fragment_shader(mf_context(p)->draw, &s);
   return f;
}
static void
bind_fs(struct pipe_context *p, void *s)
{
   struct mf_context *c = mf_context(p);
   c->fs = s;
   draw_bind_fragment_shader(c->draw, s ? c->fs->draw : NULL);
}
static void
delete_fs(struct pipe_context *p, void *s)
{
   struct mf_context *c = mf_context(p);
   struct mf_fs *f = s;
   if (f->variants)
      mf_flush(c);
   for (struct mf_variant *v = f->variants, *n; v; v = n) {
      n = v->next;
      if (c->var == v)
         c->var = NULL;
      mf_free(c->screen, v->addr, v->p.n * 16);
      mf_prog_free(&v->p);
      FREE(v->uni);
      FREE(v);
   }
   draw_delete_fragment_shader(c->draw, f->draw);
   tgsi_free_tokens(f->tokens);
   FREE(f);
}
static void *
create_vs(struct pipe_context *p, const struct pipe_shader_state *t)
{
   struct mf_vs *v = CALLOC_STRUCT(mf_vs);
   struct pipe_shader_state s = {.type = PIPE_SHADER_IR_TGSI};
   s.tokens = v->tokens = tokens(p, t);
   if (mf_context(p)->screen->debug)
      tgsi_dump(v->tokens, 0);
   s.stream_output = t->stream_output;
   v->draw = draw_create_vertex_shader(mf_context(p)->draw, &s);
   mf_vs_hook(v, mf_context(p)->screen->debug);
   v->links = mf_links(v->tokens, v->link, PIPE_MAX_SHADER_OUTPUTS);
   mf_vs_place(v);
   static uint32_t ids;
   v->id = p_atomic_inc_return(&ids);
   v->pos = -1;
   for (int k = v->draw->info.num_outputs - 1; k >= 0; k--)
      if (v->draw->info.output_semantic_name[k] == TGSI_SEMANTIC_POSITION &&
          !v->draw->info.output_semantic_index[k])
         v->pos = k;
   return v;
}
static void
bind_vs(struct pipe_context *p, void *s)
{
   struct mf_context *c = mf_context(p);
   draw_bind_vertex_shader(c->draw, s ? ((struct mf_vs *)s)->draw : NULL);
   c->vs = s;
}
static void
delete_vs(struct pipe_context *p, void *s)
{
   struct mf_vs *v = s;
   mf_vprogs_free(mf_context(p), v);
   mf_vs_unhook(v);
   draw_delete_vertex_shader(mf_context(p)->draw, v->draw);
   mf_vs_free(v->lean);
   mf_vs_free(v->code);
   tgsi_free_tokens(v->tokens);
   FREE(v);
}

static void
bind_samplers(struct pipe_context *p, enum pipe_shader_type t, unsigned start,
              unsigned n, void **s)
{
   struct mf_context *c = mf_context(p);
   if (t != PIPE_SHADER_FRAGMENT)
      return;
   for (unsigned i = 0; i < n; i++)
      c->samp[start + i] = s ? s[i] : NULL;
   for (c->samps = PIPE_MAX_SAMPLERS; c->samps && !c->samp[c->samps - 1];
        c->samps--)
      ;
}
static void
set_views(struct pipe_context *p, enum pipe_shader_type t, unsigned start,
          unsigned n, unsigned trail, bool own, struct pipe_sampler_view **v)
{
   struct mf_context *c = mf_context(p);
   for (unsigned i = 0; i < n + trail; i++) {
      struct pipe_sampler_view *x = i < n && v ? v[i] : NULL,
                               **to = &c->view[start + i];
      if (t != PIPE_SHADER_FRAGMENT) {
         if (own && x)
            pipe_sampler_view_reference(&x, NULL);
         continue;
      }
      if (own) {
         pipe_sampler_view_reference(to, NULL);
         *to = x;
      } else
         pipe_sampler_view_reference(to, x);
   }
   if (t != PIPE_SHADER_FRAGMENT)
      return;
   for (c->views = MAX2(c->views, start + n + trail);
        c->views && !c->view[c->views - 1]; c->views--)
      ;
}
static struct pipe_sampler_view *
create_view(struct pipe_context *p, struct pipe_resource *r,
            const struct pipe_sampler_view *t)
{
   struct pipe_sampler_view *v = CALLOC_STRUCT(pipe_sampler_view);
   *v = *t;
   v->reference.count = 1;
   v->texture = NULL;
   pipe_resource_reference(&v->texture, r);
   v->context = p;
   return v;
}
static void
view_destroy(struct pipe_context *p, struct pipe_sampler_view *v)
{
   pipe_resource_reference(&v->texture, NULL);
   FREE(v);
}

static void
set_constants(struct pipe_context *p, enum pipe_shader_type t, uint i, bool own,
              const struct pipe_constant_buffer *b)
{
   struct mf_context *c = mf_context(p);
   const unsigned k = t == PIPE_SHADER_FRAGMENT;
   if (i || t > PIPE_SHADER_FRAGMENT)
      return;
   const unsigned n = b ? b->buffer_size : 0;
   const uint8_t *d = !b               ? NULL
                      : b->user_buffer ? b->user_buffer
                      : b->buffer
                         ? mf_resource(b->buffer)->data + b->buffer_offset
                         : NULL;
   /* the vertex shader's are read where the uploader has them */
   struct pipe_resource *const from = b && !b->user_buffer ? b->buffer : NULL;
   if (!k && from && !((uintptr_t)d & 15)) {
      if (own) {
         pipe_resource_reference(&c->cb[0].held, NULL);
         c->cb[0].held = from;
      } else
         pipe_resource_reference(&c->cb[0].held, from);
      c->cb[0].data = (const float *)d;
      c->cb[0].size = n;
      return;
   }
   if (n > c->cb[k].room) {
      align_free(c->cb[k].own);
      c->cb[k].room = align(n, 256);
      c->cb[k].own = align_calloc(c->cb[k].room, 64);
   }
   if (k && (c->cb[k].size != (d ? n : 0) || (d && memcmp(c->cb[k].own, d, n))))
      c->uni_ok = false;
   c->cb[k].size = d ? n : 0;
   c->cb[k].data = c->cb[k].own;
   if (d)
      memcpy(c->cb[k].own, d, n);
   pipe_resource_reference(&c->cb[k].held, NULL);
   if (own && b && b->buffer) {
      struct pipe_resource *r = b->buffer;
      pipe_resource_reference(&r, NULL);
   }
}
/* glDiscardFramebufferEXT, glInvalidateFramebuffer: depth and stencil are
   neither stored at the frame's end nor loaded by the next; a colour that
   nothing was drawn into yet is not loaded */
static void
invalidate(struct pipe_context *p, struct pipe_resource *t)
{
   struct mf_context *c = mf_context(p);
   struct mf_resource *r = mf_resource(t);
   if (t->target == PIPE_BUFFER)
      return;
   if (mf_is_depth(t->format)) {
      r->lost = true;
      if (c->open && c->fb.zsbuf && c->fb.zsbuf->texture == t)
         c->depth_dead = true;
   } else if (c->open && c->fb.nr_cbufs && c->fb.cbufs[0] &&
              c->fb.cbufs[0]->texture == t) {
      if (!c->drawn && !c->full_color)
         fresh_color(c);
   } else
      r->blank = true;
}
/* two surfaces of one level and the same layers of a texture, in one format,
   are the same target: the frame that draws there goes on (the overlay's at the
   swap, mf_overlay.c, names the window anew) */
static bool
same_surface(const struct pipe_surface *a, const struct pipe_surface *b)
{
   return a == b ||
          (a && b && a->texture == b->texture && a->format == b->format &&
           a->nr_samples == b->nr_samples &&
           a->u.tex.level == b->u.tex.level &&
           a->u.tex.first_layer == b->u.tex.first_layer &&
           a->u.tex.last_layer == b->u.tex.last_layer);
}
static bool
same_fb(const struct pipe_framebuffer_state *a,
        const struct pipe_framebuffer_state *b)
{
   if (a->width != b->width || a->height != b->height ||
       a->samples != b->samples || a->layers != b->layers ||
       a->nr_cbufs != b->nr_cbufs || !same_surface(a->zsbuf, b->zsbuf))
      return false;
   for (unsigned i = 0; i < a->nr_cbufs; i++)
      if (!same_surface(a->cbufs[i], b->cbufs[i]))
         return false;
   return true;
}
static void
set_fb(struct pipe_context *p, const struct pipe_framebuffer_state *f)
{
   struct mf_context *c = mf_context(p);
   if (same_fb(&c->fb, f))
      return;
   mf_flush(c);
   util_copy_framebuffer_state(&c->fb, f);
}
static void
set_vbs(struct pipe_context *p, unsigned start, unsigned n, unsigned trail,
        bool own, const struct pipe_vertex_buffer *b)
{
   struct mf_context *c = mf_context(p);
   util_set_vertex_buffers_count(c->vb, &c->vbs, b, start, n, trail, own);
   draw_set_vertex_buffers(c->draw, start, n, trail, b);
}
static void
set_viewport(struct pipe_context *p, unsigned s, unsigned n,
             const struct pipe_viewport_state *v)
{
   struct mf_context *c = mf_context(p);
   if (!s) {
      c->viewport = *v;
      c->band = true;
      for (int k = 0; k < 2; k++) {
         const float a = fabsf(v->scale[k]), t = v->translate[k];
         c->band &= t - a == floorf(t - a) && t + a == floorf(t + a) &&
                    fabsf(t) + 2 * a <= 8000;
      }
   }
   draw_set_viewport_states(c->draw, s, n, v);
}
static void
set_scissor(struct pipe_context *p, unsigned s, unsigned n,
            const struct pipe_scissor_state *v)
{
   if (!s)
      mf_context(p)->scissor = *v;
}
static void
set_blend_color(struct pipe_context *p, const struct pipe_blend_color *b)
{
   mf_context(p)->blend_color = *b;
}
static void
set_ref(struct pipe_context *p, const struct pipe_stencil_ref r)
{
   mf_context(p)->ref = r;
}
static void
set_clip(struct pipe_context *p, const struct pipe_clip_state *s)
{
   mf_context(p)->clip = *s;
   draw_set_clip_state(mf_context(p)->draw, s);
}
static void
set_stipple(struct pipe_context *p, const struct pipe_poly_stipple *s)
{
}
static void
set_mask(struct pipe_context *p, unsigned m)
{
}

static void
flush(struct pipe_context *p, struct pipe_fence_handle **f, unsigned flags)
{
   const struct pipe_surface *s =
      mf_context(p)->fb.nr_cbufs ? mf_context(p)->fb.cbufs[0] : NULL;
   if (!f && s && mf_resource(s->texture)->dt)
      return; /* nobody sees a window's picture before the swap, which sends it */
   mf_flush(mf_context(p));
   if (f) {
      const uint32_t k = mf_context(p)->screen->last;
      *f = (struct pipe_fence_handle *)(uintptr_t)(k ? k : 0xFFFFFFFF);
   }
}
static void
barrier(struct pipe_context *p, unsigned flags)
{
   mf_flush(mf_context(p));
}

/* Occlusion queries, for OpenGL 1.5: the GPU does not count pixels. GL says so
 * to the program (0 bits, mesa/hook.py); one that does not ask gets "all
 * visible", every pixel of the target. ES 2.0 has no queries */
struct mf_query {
   struct threaded_query tc;
   unsigned type;
   uint64_t pixels;
};
static struct pipe_query *
create_query(struct pipe_context *p, unsigned t, unsigned i)
{
   struct mf_query *q = CALLOC_STRUCT(mf_query);
   if (q)
      q->type = t;
   return (struct pipe_query *)q;
}
static void
destroy_query(struct pipe_context *p, struct pipe_query *q)
{
   FREE(q);
}
static bool
query_on(struct pipe_context *p, struct pipe_query *q)
{
   return true;
}
static bool
query_end(struct pipe_context *p, struct pipe_query *q)
{
   const struct pipe_framebuffer_state *f = &mf_context(p)->fb;
   ((struct mf_query *)q)->pixels = MAX2((uint64_t)f->width * f->height, 1);
   return true;
}
static bool
query_result(struct pipe_context *p, struct pipe_query *pq, bool wait,
             union pipe_query_result *r)
{
   const struct mf_query *q = (struct mf_query *)pq;
   memset(r, 0, sizeof *r);
   if (q->type == PIPE_QUERY_OCCLUSION_COUNTER)
      r->u64 = q->pixels;
   else if (q->type == PIPE_QUERY_OCCLUSION_PREDICATE ||
            q->type == PIPE_QUERY_OCCLUSION_PREDICATE_CONSERVATIVE)
      r->b = true;
   return true;
}
static void
query_active(struct pipe_context *p, bool on)
{
}

static void
blit(struct pipe_context *p, const struct pipe_blit_info *i)
{
   struct mf_context *c = mf_context(p);
   struct blitter_context *b = c->blitter;
   if (util_try_blit_via_copy_region(p, i))
      return;
   if (!util_blitter_is_blit_supported(b, i)) {
      fprintf(stderr, "pinedra: blit from %s to %s\n",
              util_format_short_name(i->src.format),
              util_format_short_name(i->dst.format));
      return;
   }
   util_blitter_save_vertex_buffer_slot(b, c->vb);
   util_blitter_save_vertex_elements(b, c->velems);
   util_blitter_save_vertex_shader(b, c->vs);
   util_blitter_save_rasterizer(b, c->rast);
   util_blitter_save_viewport(b, &c->viewport);
   util_blitter_save_scissor(b, &c->scissor);
   util_blitter_save_fragment_shader(b, c->fs);
   util_blitter_save_blend(b, c->blend);
   util_blitter_save_depth_stencil_alpha(b, c->zsa);
   util_blitter_save_stencil_ref(b, &c->ref);
   util_blitter_save_framebuffer(b, &c->fb);
   util_blitter_save_fragment_sampler_states(b, c->samps, (void **)c->samp);
   util_blitter_save_fragment_sampler_views(b, c->views, c->view);
   util_blitter_save_so_targets(b, 0, NULL);
   util_blitter_blit(b, i);
}

static void
destroy(struct pipe_context *p)
{
   struct mf_context *c = mf_context(p);
   FREE(c->equal.mark);
   FREE(c->equal.wrote);
   mf_overlay_free(c);
   mf_flush(c);
   mf_stills_free(c);
   mf_again_free(c);
   mf_rows_drop(c, NULL);
   if (c->screen->stats)
      fprintf(stderr, "pinedra: %llu draws took an earlier one's positions, %llu are the GPU's\n",
              c->agains, c->placed);
   if (c->screen->stats && c->screen->passes && c->placed + c->gv.left[MF_LEFT_DEEP])
      fprintf(stderr,
              "pinedra: passes left to the CPU: %llu few vertices, %llu too deep, %llu "
              "attributes, %llu a list of their own, %llu else\n",
              c->gv.left[MF_LEFT_FEW], c->gv.left[MF_LEFT_DEEP], c->gv.left[MF_LEFT_DATA],
              c->gv.left[MF_LEFT_LIST], c->gv.left[MF_LEFT_REST]);
   if (c->screen->verts && (c->screen->stats || c->screen->verts > 1))
      fprintf(stderr,
              "pinedra: %llu draws shaded by the GPU (%llu vertices, %llu "
              "triangles; %llu triangles outside, %llu left to the CPU), %llu "
              "copies made\n",
              c->gv.draws, c->gv.verts, c->gv.tris, c->gv.out, c->gv.across,
              c->gv.built);
   if (c->blitter)
      util_blitter_destroy(c->blitter);
   if (c->draw)
      draw_destroy(c->draw);
   if (p->const_uploader && p->const_uploader != p->stream_uploader)
      u_upload_destroy(p->const_uploader);
   if (p->stream_uploader)
      u_upload_destroy(p->stream_uploader);
   util_unreference_framebuffer_state(&c->fb);
   for (unsigned i = 0; i < PIPE_MAX_SHADER_SAMPLER_VIEWS; i++)
      pipe_sampler_view_reference(&c->view[i], NULL);
   for (unsigned i = 0; i < PIPE_MAX_ATTRIBS; i++)
      pipe_vertex_buffer_unreference(&c->vb[i]);
   pipe_resource_reference((struct pipe_resource **)&c->no_color, NULL);
   pipe_resource_reference((struct pipe_resource **)&c->no_tex, NULL);
   for (int i = 0; i < MF_ARENAS; i++)
      mf_free(c->screen, c->arenas[i], c->arena_size);
   align_free(c->verts);
   mf_help_free(c->help);
   mf_direct_free(&c->batch);
   FREE(c->way);
   for (int i = 0; i < 2; i++) {
      align_free(c->cb[i].own);
      pipe_resource_reference(&c->cb[i].held, NULL);
   }
   free(c->cmd);
   free(c->refs);
   free(c->runs);
   mf_frames_free(c->frames);
   FREE(c);
}

struct pipe_context *
mf_create_context(struct pipe_screen *s, void *priv, unsigned flags)
{
   struct mf_context *c = CALLOC_STRUCT(mf_context);
   if (!c)
      return NULL;
   struct pipe_context *p = &c->base;
   c->screen = mf_screen(s);
   p->screen = s;
   p->priv = priv;
   p->destroy = destroy;
   p->draw_vbo = draw;
   p->clear = clear;
   p->flush = flush;
   p->texture_barrier = p->memory_barrier = barrier;
   p->invalidate_resource = invalidate;
   p->blit = blit;
   p->create_blend_state = create_blend;
   p->bind_blend_state = bind_blend;
   p->delete_blend_state = del;
   p->create_depth_stencil_alpha_state = create_zsa;
   p->bind_depth_stencil_alpha_state = bind_zsa;
   p->delete_depth_stencil_alpha_state = del;
   p->create_sampler_state = create_sampler;
   p->bind_sampler_states = bind_samplers;
   p->delete_sampler_state = del;
   p->create_rasterizer_state = create_rast;
   p->bind_rasterizer_state = bind_rast;
   p->delete_rasterizer_state = del;
   p->create_vertex_elements_state = create_velems;
   p->bind_vertex_elements_state = bind_velems;
   p->delete_vertex_elements_state = del;
   p->create_fs_state = create_fs;
   p->bind_fs_state = bind_fs;
   p->delete_fs_state = delete_fs;
   p->create_vs_state = create_vs;
   p->bind_vs_state = bind_vs;
   p->delete_vs_state = delete_vs;
   p->create_sampler_view = create_view;
   p->sampler_view_destroy = view_destroy;
   p->set_sampler_views = set_views;
   p->set_constant_buffer = set_constants;
   p->set_framebuffer_state = set_fb;
   p->set_vertex_buffers = set_vbs;
   p->set_viewport_states = set_viewport;
   p->set_scissor_states = set_scissor;
   p->set_blend_color = set_blend_color;
   p->set_stencil_ref = set_ref;
   p->set_clip_state = set_clip;
   p->set_polygon_stipple = set_stipple;
   p->set_sample_mask = set_mask;
   p->create_query = create_query;
   p->destroy_query = destroy_query;
   p->begin_query = query_on;
   p->end_query = query_end;
   p->get_query_result = query_result;
   p->set_active_query_state = query_active;
   mf_init_context_resources(p);
   p->stream_uploader = u_upload_create_default(p);
   /* The constants, 150 to 200 KB a picture, go around in a few small buffers
      that the second-level cache still holds, not through 1 MB. */
   p->const_uploader = u_upload_create(
      p, 64 * 1024,
      PIPE_BIND_VERTEX_BUFFER | PIPE_BIND_INDEX_BUFFER |
         PIPE_BIND_CONSTANT_BUFFER,
      PIPE_USAGE_STREAM, 0);
   c->arena_size = ARENA;
   c->arena_next = true;
   for (int i = 0; i < MF_ARENAS; i++)
      if (!(c->arena = c->arenas[i] = mf_alloc(c->screen, ARENA)))
         break;
   c->no_tex = picture(c, 1, 1, 0xFF000000);
   c->draw = draw_create_no_llvm(p);
   struct vbuf_render *r = &c->render;
   r->max_indices = 16384;
   r->max_vertex_buffer_bytes = 65536;
   r->get_vertex_info = vertex_info;
   r->allocate_vertices = allocate;
   r->map_vertices = map;
   r->unmap_vertices = unmap;
   r->set_primitive = primitive;
   r->set_view_index = view_index;
   r->draw_elements = elements;
   r->draw_arrays = arrays;
   r->release_vertices = release;
   r->destroy = render_destroy;
   struct draw_stage *v = c->draw ? draw_vbuf_stage(c->draw, r) : NULL;
   if (!c->arena || !c->no_tex || !v || !p->stream_uploader ||
       !p->const_uploader) {
      destroy(p);
      return NULL;
   }
   draw_set_rasterize_stage(c->draw, v);
   draw_set_render(c->draw, r);
   draw_wide_point_threshold(c->draw, 0);
   draw_wide_line_threshold(c->draw, 1e6);
   draw_wide_point_sprites(c->draw, true);
   c->blitter = util_blitter_create(p);
   if (!c->blitter) {
      destroy(p);
      return NULL;
   }
   return mf_thread(c);
}
