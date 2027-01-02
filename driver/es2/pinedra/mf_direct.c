/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* Triangles without the draw module: four vertices at a time from the program's
 * buffers through the compiled shader to the window, in one pass. What is not
 * plain (points, lines, restarted strips, flat shading, user clip planes,
 * shaders with loops) returns false and goes the long way through Mesa.
 * Triangles that cross a clip plane go to Mesa's clipper, in their place
 * between the others. The results differ from the draw module's in 1/w (NEON's
 * estimate), in the side planes (the GPU's guard band) and below 1.2e-38, so a
 * build without NEON draws a few scenes otherwise (tests/goldens_nodirect.json). */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include "draw/draw_private.h"
#include "draw/draw_vs.h"
#include "util/format/u_format.h"
#include "util/u_draw.h"
#include "util/os_time.h"
#include "util/u_memory.h"
#include "mf_driver.h"

#if defined(__ARM_NEON)
#include <arm_neon.h>
#ifdef __arm__
#include "mf_math.h"
#else
static inline int32_t
mf_roundd(double x)
{
   return lrint(x);
}
#endif

enum { MAX_ATTR = 16 };

static void
turn(float32x4_t v[4]) /* four vertices <-> four components */
{
   const float32x4x2_t a = vtrnq_f32(v[0], v[1]), b = vtrnq_f32(v[2], v[3]);
   v[0] = vcombine_f32(vget_low_f32(a.val[0]), vget_low_f32(b.val[0]));
   v[1] = vcombine_f32(vget_low_f32(a.val[1]), vget_low_f32(b.val[1]));
   v[2] = vcombine_f32(vget_high_f32(a.val[0]), vget_high_f32(b.val[0]));
   v[3] = vcombine_f32(vget_high_f32(a.val[1]), vget_high_f32(b.val[1]));
}

/* the four addresses as arguments, not an array: an array went from ARM
 * registers to the stack, through NEON to the stack again, and back to ARM
 * registers in here. Out of line: inlined, its switch over the formats made
 * mf_direct_shade() 1.2 ms slower in Celeste's menus */
static void __attribute__((noinline))
fetch(float *in, const struct mf_attr *a, const uint8_t *s0, const uint8_t *s1,
      const uint8_t *s2, const uint8_t *s3)
{
   const float32x4_t zero = vdupq_n_f32(0), one = vdupq_n_f32(1);
#define LANES(N)                                                               \
   v = vld##N##q_lane_f32((const float *)s0, v, 0);                          \
   v = vld##N##q_lane_f32((const float *)s1, v, 1);                          \
   v = vld##N##q_lane_f32((const float *)s2, v, 2);                          \
   v = vld##N##q_lane_f32((const float *)s3, v, 3)
   const int16x4_t none = vdup_n_s16(0);
#define SHORTS(N)                                                              \
   v = vld##N##_lane_s16((const int16_t *)s0, v, 0);                         \
   v = vld##N##_lane_s16((const int16_t *)s1, v, 1);                         \
   v = vld##N##_lane_s16((const int16_t *)s2, v, 2);                         \
   v = vld##N##_lane_s16((const int16_t *)s3, v, 3)
   switch (a->f) {
   case PIPE_FORMAT_R32G32B32_FLOAT: {
      float32x4x3_t v = {{zero, zero, zero}};
      LANES(3);
      vst1q_f32(in, v.val[0]);
      vst1q_f32(in + 4, v.val[1]);
      vst1q_f32(in + 8, v.val[2]);
      vst1q_f32(in + 12, one);
      return;
   }
   case PIPE_FORMAT_R32G32_FLOAT: {
      float32x4x2_t v = {{zero, zero}};
      LANES(2);
      vst1q_f32(in, v.val[0]);
      vst1q_f32(in + 4, v.val[1]);
      vst1q_f32(in + 8, zero);
      vst1q_f32(in + 12, one);
      return;
   }
   case PIPE_FORMAT_R32G32B32A32_FLOAT: {
      float32x4x4_t v = {{zero, zero, zero, zero}};
      LANES(4);
      vst1q_f32(in, v.val[0]);
      vst1q_f32(in + 4, v.val[1]);
      vst1q_f32(in + 8, v.val[2]);
      vst1q_f32(in + 12, v.val[3]);
      return;
   }
   case PIPE_FORMAT_R8G8B8A8_UNORM: {
      uint32x4_t v = vdupq_n_u32(0);
      v = vld1q_lane_u32((const uint32_t *)s0, v, 0);
      v = vld1q_lane_u32((const uint32_t *)s1, v, 1);
      v = vld1q_lane_u32((const uint32_t *)s2, v, 2);
      v = vld1q_lane_u32((const uint32_t *)s3, v, 3);
      const uint32x4_t m = vdupq_n_u32(255);
      const float32x4_t k = vdupq_n_f32(1.0f / 255.0f);
      vst1q_f32(in, vmulq_f32(vcvtq_f32_u32(vandq_u32(v, m)), k));
      vst1q_f32(in + 4,
                vmulq_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(v, 8), m)), k));
      vst1q_f32(in + 8,
                vmulq_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(v, 16), m)), k));
      vst1q_f32(in + 12, vmulq_f32(vcvtq_f32_u32(vshrq_n_u32(v, 24)), k));
      return;
   }
   case PIPE_FORMAT_R16G16B16A16_SNORM: {
      int16x4x4_t v = {{none, none, none, none}};
      SHORTS(4);
      for (int k = 0; k < 4; k++)
         vst1q_f32(in + 4 * k, vmulq_n_f32(vcvtq_f32_s32(vmovl_s16(v.val[k])),
                                           1.0f / 0x7fff));
      return;
   }
   case PIPE_FORMAT_R16G16B16A16_SSCALED: {
      int16x4x4_t v = {{none, none, none, none}};
      SHORTS(4);
      for (int k = 0; k < 4; k++)
         vst1q_f32(in + 4 * k, vcvtq_f32_s32(vmovl_s16(v.val[k])));
      return;
   }
   case PIPE_FORMAT_R16G16_SNORM: {
      int16x4x2_t v = {{none, none}};
      SHORTS(2);
      for (int k = 0; k < 2; k++)
         vst1q_f32(in + 4 * k, vmulq_n_f32(vcvtq_f32_s32(vmovl_s16(v.val[k])),
                                           1.0f / 0x7fff));
      vst1q_f32(in + 8, zero);
      vst1q_f32(in + 12, one);
      return;
   }
   case PIPE_FORMAT_R16G16_SSCALED: {
      int16x4x2_t v = {{none, none}};
      SHORTS(2);
      for (int k = 0; k < 2; k++)
         vst1q_f32(in + 4 * k, vcvtq_f32_s32(vmovl_s16(v.val[k])));
      vst1q_f32(in + 8, zero);
      vst1q_f32(in + 12, one);
      return;
   }
   default: {
      float32x4_t v[4];
      float t[4][4];
      a->fetch(t[0], s0, 0, 0);
      a->fetch(t[1], s1, 0, 0);
      a->fetch(t[2], s2, 0, 0);
      a->fetch(t[3], s3, 0, 0);
      for (int l = 0; l < 4; l++)
         v[l] = vld1q_f32(t[l]);
      turn(v);
      for (int k = 0; k < 4; k++)
         vst1q_f32(in + 4 * k, v[k]);
   }
   }
#undef LANES
#undef SHORTS
}

#ifndef __arm__
static inline float32x4_t
ftz(float32x4_t x) /* a denormal becomes a zero of its sign */
{
   const uint32x4_t u = vreinterpretq_u32_f32(x),
                    tiny = vceqq_u32(vandq_u32(u, vdupq_n_u32(0x7F800000)),
                                     vdupq_n_u32(0));
   return vreinterpretq_f32_u32(
      vbslq_u32(tiny, vandq_u32(u, vdupq_n_u32(0x80000000)), u));
}
static inline uint32x4_t
isinf4(float32x4_t x)
{
   return vceqq_u32(vandq_u32(vreinterpretq_u32_f32(x), vdupq_n_u32(0x7FFFFFFF)),
                    vdupq_n_u32(0x7F800000));
}
#endif
static inline float32x4_t
inverse(float32x4_t w)
{
#ifdef __arm__
   /* NEON's estimate and two Newton-Raphson steps: within about an ulp of
    * 1/w, without VFP's divisions. mf_direct_clip() takes it from the batch,
    * so a vertex is in the same place in every triangle */
   return mf_rcp4(w);
#else
   /* what ARMv7's NEON gives, on AArch64: denormals flushed to zero at
    * every step, VRECPS's 2 - a * b rounded after the multiplication (AArch64's
    * FRECPS is fused), and infinity times zero 2 */
   const float32x4_t two = vdupq_n_f32(2);
   w = ftz(w);
   float32x4_t r = ftz(vrecpeq_f32(w));
   for (int k = 0; k < 2; k++) {
      const uint32x4_t special = vorrq_u32(
         vandq_u32(isinf4(w), vceqq_f32(r, vdupq_n_f32(0))),
         vandq_u32(vceqq_f32(w, vdupq_n_f32(0)), isinf4(r)));
      const float32x4_t step =
         vbslq_f32(special, two, ftz(vsubq_f32(two, ftz(vmulq_f32(w, r)))));
      r = ftz(vmulq_f32(r, step));
   }
   return r;
#endif
}
static inline bool
all(uint32x4_t m)
{
   const uint32x2_t t = vand_u32(vget_low_u32(m), vget_high_u32(m));
   return vget_lane_u32(t, 0) & vget_lane_u32(t, 1);
} /* of comparisons: all ones or 0 */

/* a vertex for plain() in mf_context.c: x and y in pixels, 1/w, then at 4 an
 * output of the shader */
void
mf_direct_corner(const struct mf_batch *b, unsigned v, int output, float o[8])
{
   const float *s = b->soa + (v / 4) * b->step + v % 4;
   o[0] = b->xy[v][0] / 256.f;
   o[1] = b->xy[v][1] / 256.f;
   o[3] = s[12];
   for (int k = 0; k < 4; k++)
      o[4 + k] = output < 0 || b->written[output] >> k & 1
                    ? s[16 * (output + 1) + 4 * k]
                    : 0; /* not stored: mf_vs_written() */
}

static bool
no(struct mf_context *c, const char *why)
{
   static const char *told[24];
   unsigned i = 0;
   c->why = why;
   if (c->screen->direct != 2)
      return false;
   while (i < 24 && told[i] && told[i] != why)
      i++;
   if (i < 24 && !told[i]) {
      told[i] = why;
      fprintf(stderr, "pinedra direct: not for %s\n", why);
   }
   return false;
}

static inline unsigned
element(const void *e, unsigned size, unsigned i)
{
   return size == 2   ? ((const uint16_t *)e)[i]
          : size == 1 ? ((const uint8_t *)e)[i]
                      : ((const uint32_t *)e)[i];
}

static void
room(struct mf_batch *b, unsigned floats, unsigned n, unsigned count)
{
   if (b->soa_room < floats) {
      align_free(b->soa);
      b->soa_room = floats + floats / 2;
      b->soa = align_malloc(b->soa_room * 4, 64);
   }
   if (b->mask_room < n + 4) {
      FREE(b->mask);
      b->mask_room = n + n / 2 + 4;
      b->mask = MALLOC(b->mask_room);
      FREE(b->xy);
      b->xy = MALLOC(b->mask_room * sizeof *b->xy);
      FREE(b->renamed);
      b->renamed = MALLOC(b->mask_room * 2);
      FREE(b->need);
      b->need = MALLOC(b->mask_room);
      FREE(b->used);
      b->used = MALLOC(b->mask_room);
   }
   if (b->elts_room < count) {
      FREE(b->elts);
      FREE(b->list);
      b->elts_room = count + count / 2;
      b->elts = MALLOC(b->elts_room * 2);
      b->list = MALLOC(b->elts_room * 4);
   }
}

/* four vertices from the program's buffers through the shader, its outputs
 * straight into their place in the batch */
/* components that an attribute has in dedup()'s copy; varying() puts the others
 * in place */
static unsigned
flat_comps(enum pipe_format f)
{
   return f == PIPE_FORMAT_R32G32B32_FLOAT ? 3
          : f == PIPE_FORMAT_R32G32_FLOAT  ? 2
                                           : 4;
}
/* The attributes the shader reads that differ from vertex to vertex, sorted
 * once a draw by their format: four() then takes each kind in a loop of its own,
 * its loads inline, where a switch in one loop over them all jumped to a
 * different case each time (Celeste's position, three floats, then its texture
 * coordinates, two), and mispredicted. What the formats add, a z of 0 or a w of
 * 1, is put in place here, once */
enum { F3, F2, F4, U8, OTHER, KINDS };
struct kinds {
   uint8_t n[KINDS], i[KINDS][MAX_ATTR];
   int first; /* an attribute whose vertices four() preloads, or -1 */
};
static void
varying(const struct mf_batch *b, uint32_t inputs, struct kinds *g, float *in)
{
   memset(g->n, 0, sizeof g->n);
   g->first = -1;
   for (unsigned i = 0; i < b->nin; i++)
      if (b->at[i].stride && inputs >> i & 1) {
         float *const d = in + 16 * i;
         int k;
         switch (b->at[i].f) {
         case PIPE_FORMAT_R32G32B32_FLOAT:
            k = F3;
            vst1q_f32(d + 12, vdupq_n_f32(1));
            break;
         case PIPE_FORMAT_R32G32_FLOAT:
            k = F2;
            vst1q_f32(d + 8, vdupq_n_f32(0));
            vst1q_f32(d + 12, vdupq_n_f32(1));
            break;
         case PIPE_FORMAT_R32G32B32A32_FLOAT:
            k = F4;
            break;
         case PIPE_FORMAT_R8G8B8A8_UNORM:
            k = U8;
            break;
         default:
            k = OTHER;
         }
         g->i[k][g->n[k]++] = i;
         if (g->first < 0)
            g->first = i;
      }
}
static inline void
four(struct mf_context *c, unsigned v, bool lean, unsigned who,
     const struct kinds *g, float *in, float *out)
{
   const struct mf_batch *b = &c->batch;
   uint32_t e[4];
   /* the vertices two groups on into the cache while these are loaded: they
    * are where the indices say, which the A9 does not foresee. As the
    * attributes of a vertex are mostly in one buffer, those of one attribute */
   if (g->first >= 0 && v + 8 < b->n) {
      const struct mf_attr *a = &b->at[g->first];
#pragma GCC unroll 4
      for (unsigned l = 0; l < 4; l++) {
         const unsigned k = MIN2(v + 8 + l, b->n - 1);
         __builtin_prefetch(
            a->p + (size_t)(b->listed ? b->use[k] : b->first + k) * a->stride);
      }
   }
#pragma GCC unroll 4
   for (unsigned l = 0; l < 4; l++) {
      const unsigned k = MIN2(v + l, b->n - 1);
      e[l] = b->listed ? b->use[k] : b->first + k;
   }
   const float32x4_t zero = vdupq_n_f32(0);
#define AT(l) ((const float *)(a->p + (size_t)e[l] * a->stride))
#define LANES(N)                                                                  v = vld##N##q_lane_f32(AT(0), v, 0);                                           v = vld##N##q_lane_f32(AT(1), v, 1);                                           v = vld##N##q_lane_f32(AT(2), v, 2);                                           v = vld##N##q_lane_f32(AT(3), v, 3)
   for (unsigned k = 0; k < g->n[F3]; k++) {
      const struct mf_attr *a = &b->at[g->i[F3][k]];
      float *const d = in + 16 * g->i[F3][k];
      float32x4x3_t v = {{zero, zero, zero}};
      LANES(3);
      vst1q_f32(d, v.val[0]);
      vst1q_f32(d + 4, v.val[1]);
      vst1q_f32(d + 8, v.val[2]);
   }
   for (unsigned k = 0; k < g->n[F2]; k++) {
      const struct mf_attr *a = &b->at[g->i[F2][k]];
      float *const d = in + 16 * g->i[F2][k];
      float32x4x2_t v = {{zero, zero}};
      LANES(2);
      vst1q_f32(d, v.val[0]);
      vst1q_f32(d + 4, v.val[1]);
   }
   for (unsigned k = 0; k < g->n[F4]; k++) {
      const struct mf_attr *a = &b->at[g->i[F4][k]];
      float *const d = in + 16 * g->i[F4][k];
      float32x4x4_t v = {{zero, zero, zero, zero}};
      LANES(4);
      vst1q_f32(d, v.val[0]);
      vst1q_f32(d + 4, v.val[1]);
      vst1q_f32(d + 8, v.val[2]);
      vst1q_f32(d + 12, v.val[3]);
   }
#undef LANES
   for (unsigned k = 0; k < g->n[U8]; k++) {
      const struct mf_attr *a = &b->at[g->i[U8][k]];
      float *const d = in + 16 * g->i[U8][k];
      uint32x4_t u = vdupq_n_u32(0);
      u = vld1q_lane_u32((const uint32_t *)AT(0), u, 0);
      u = vld1q_lane_u32((const uint32_t *)AT(1), u, 1);
      u = vld1q_lane_u32((const uint32_t *)AT(2), u, 2);
      u = vld1q_lane_u32((const uint32_t *)AT(3), u, 3);
      const uint32x4_t m = vdupq_n_u32(255);
      const float32x4_t s = vdupq_n_f32(1.0f / 255.0f);
      vst1q_f32(d, vmulq_f32(vcvtq_f32_u32(vandq_u32(u, m)), s));
      vst1q_f32(d + 4,
                vmulq_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(u, 8), m)), s));
      vst1q_f32(d + 8,
                vmulq_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(u, 16), m)), s));
      vst1q_f32(d + 12, vmulq_f32(vcvtq_f32_u32(vshrq_n_u32(u, 24)), s));
   }
   for (unsigned k = 0; k < g->n[OTHER]; k++) {
      const struct mf_attr *a = &b->at[g->i[OTHER][k]];
      fetch(in + 16 * g->i[OTHER][k], a, (const uint8_t *)AT(0),
            (const uint8_t *)AT(1), (const uint8_t *)AT(2),
            (const uint8_t *)AT(3));
   }
#undef AT
   mf_vs_four(c->vs, lean, who, c->cb[0].data, c->cb[0].size, out);
}
/* The same for a draw whose vertices dedup() keeps in the shader's own layout,
 * one after another: no indices, no lanes, and a stream the A9 foresees */
struct flat {
   unsigned n;
   struct {
      const float *p;
      float *d;
      unsigned comps;
   } a[MF_DEDUP_ATTR];
};
static bool
flat(const struct mf_batch *b, uint32_t inputs, float *in, struct flat *f)
{
   const float *p = b->flat;
   f->n = 0;
   if (!p)
      return false;
   for (unsigned i = 0; i < b->nin; i++)
      if (b->at[i].stride) {
         const unsigned comps = flat_comps(b->at[i].f);
         if (inputs >> i & 1) {
            f->a[f->n].p = p;
            f->a[f->n].d = in + 16 * i;
            f->a[f->n++].comps = comps;
         }
         p += align(b->n, 4) * comps;
      }
   return true;
}
static inline void
four_flat(struct mf_context *c, unsigned v, bool lean, unsigned who,
          const struct flat *f, float *out)
{
   for (unsigned k = 0; k < f->n; k++) {
      const unsigned comps = f->a[k].comps;
      const float *const p = f->a[k].p + v * comps;
      float *const d = f->a[k].d;
      __builtin_prefetch(p + 48);
      const float32x4_t x = vld1q_f32(p), y = vld1q_f32(p + 4);
      vst1q_f32(d, x);
      vst1q_f32(d + 4, y);
      if (comps > 2)
         vst1q_f32(d + 8, vld1q_f32(p + 8));
      if (comps > 3)
         vst1q_f32(d + 12, vld1q_f32(p + 12));
   }
   mf_vs_four(c->vs, lean, who, c->cb[0].data, c->cb[0].size, out);
}
static void
same(const struct mf_batch *b, float *in)
{
   for (unsigned i = 0; i < b->nin; i++)
      if (!b->at[i].stride) {
         const uint8_t *p = b->at[i].p;
         fetch(in + 16 * i, &b->at[i], p, p, p, p);
      }
}

/* The shader for the vertices that triangles use, where mf_direct_shade() gave
   only the positions: of a closed model half the triangles face away, and
   lighting costs far more than the position. Triangles beyond a clip plane are
   not counted */
enum { VERTS = 256, TRIS = 512 }; /* a piece for mf_share() */
struct light {
   struct mf_context *c;
   struct kinds g;
   struct flat f[2];
   float *in[2];
   bool kept;
   unsigned lit[2];
};
static void
light_part(void *data, unsigned from, unsigned to, unsigned who)
{
   struct light *const j = data;
   struct mf_context *const c = j->c;
   struct mf_batch *const b = &c->batch;
   unsigned lit = 0;
   for (unsigned v = from; v < to; v += 4)
      if (b->need[v / 4] == 1) {
         float *const o = b->soa + v / 4 * b->step + 16;
         if (j->kept)
            four_flat(c, v, false, who, &j->f[who], o);
         else
            four(c, v, false, who, &j->g, j->in[who], o);
         b->need[v / 4] = 2;
         lit += 4;
      }
   j->lit[who] += lit;
}
void
mf_direct_light(struct mf_context *c, const uint16_t *t, unsigned tris)
{
   struct mf_batch *b = &c->batch;
   if (!b->late)
      return;
   if (!b->clipped) { /* the mask marks the vertices, see mf_direct_used() */
      for (unsigned v = 0; v < b->n; v += 4) {
         uint32_t m;
         memcpy(&m, b->mask + v, 4); /* it has room for whole fours */
         if (m)
            b->need[v / 4] |= 1;
      }
      tris = 0;
   }
   for (const uint16_t *const end = t + 3 * tris; t < end; t += 3) {
      if (b->mask[t[0]] & b->mask[t[1]] & b->mask[t[2]])
         continue;
      for (int k = 0; k < 3; k++)
         b->need[t[k] / 4] |= 1;
   }
   struct light j = {.c = c};
   for (unsigned w = 0; w < 2; w++) {
      j.in[w] = mf_vs_places(c->vs, false, w);
      same(b, j.in[w]);
      varying(b, ~0u, &j.g, j.in[w]);
      j.kept = flat(b, ~0u, j.in[w], &j.f[w]);
   }
   mf_share(c, b->n, VERTS, light_part, &j);
   b->lit += j.lit[0] + j.lit[1];
}

/* How far beyond the viewport, at the sides, a triangle needs no clipping: in
 * its draws (c->guard), as far as the GPU's guard band takes positions
 * (±8192 pixels, SPEC F3), less the margin set_viewport() keeps; else up to the
 * viewport's edge. The plane is x <= w / g (and y, with the other axis's) */
float
mf_direct_guard(const struct mf_context *c, int axis)
{
   const float s = fabsf(c->viewport.scale[axis]),
               t = fabsf(c->viewport.translate[axis]);
   return c->guard ? s / (8000 - t) : 1;
}

/* ---- a non-indexed triangle list's vertices, each once ----
 * A model drawn without indices has each vertex in all its triangles: glmark2's
 * have 6 places a vertex (its horse 21,516 for 3,582). Vertices the same in
 * every byte of every attribute the shader reads give the same outputs (ES2
 * has no gl_VertexID), so the draw takes the way of indices that use few of a
 * range (listed): the shader runs once a vertex. The table of a draw is kept
 * while its vertices are the same: the same places, and no change to their
 * bytes since, by the buffer's generation (mf_store.gen) or, for the
 * program's own arrays and buffers written while mapped (persistent), by a
 * copy of the different ones. Finding the same vertices costs about as much as the shader
 * that it saves (glmark2's horse, 0.5 us a vertex on the A9), so a draw whose
 * vertices change from frame to frame is left as it is, as one where less than
 * a fifth would be saved. The table also has the vertices in the shader's
 * layout (flat). PND_ES2_DEDUP=0: never, 1: without that */
enum { DEDUP_MIN = 96 };

/* A streaming sprite buffer often duplicates the two shared corners of
 * every triangle pair. Compare all six words, including colour and UV.
 * Use only the numbering of this draw, even if the client reuses a pointer.
 * Both windings keep the original primitive order. */
static inline bool
sprite_equal(const uint8_t *a, const uint8_t *b)
{
   const uint8x16_t d = veorq_u8(vld1q_u8(a), vld1q_u8(b));
   const uint8x8_t tail = veor_u8(vld1_u8(a + 16), vld1_u8(b + 16));
   const uint8x8_t any = vorr_u8(vorr_u8(vget_high_u8(d), vget_low_u8(d)), tail);
   return !vget_lane_u64(vreinterpret_u64_u8(any), 0);
}

static inline unsigned
sprite_uv(const struct mf_batch *b)
{
   return b->at[1].f == PIPE_FORMAT_R32G32_FLOAT ? 1 : 2;
}

static inline bool
sprite_layout(const struct mf_batch *b)
{
   const struct mf_attr *a = b->at;
   if (b->nin != 3)
      return false;
   const unsigned t = sprite_uv(b), k = 3 - t; /* either order of the program's inputs */
   return a[0].stride == 24 && a[1].stride == 24 &&
          a[2].stride == 24 && a[0].f == PIPE_FORMAT_R32G32B32_FLOAT &&
          a[t].f == PIPE_FORMAT_R32G32_FLOAT &&
          a[k].f == PIPE_FORMAT_R8G8B8A8_UNORM &&
          (uintptr_t)a[t].p == (uintptr_t)a[0].p + 16 &&
          (uintptr_t)a[k].p == (uintptr_t)a[0].p + 12;
}

static unsigned
sprite_pairs(struct mf_batch *b, unsigned first, unsigned count)
{
   if (count < 12 || count > 65535 || count % 6 || !sprite_layout(b))
      return 0;
   room(b, 0, 0, count);
   if (!b->elts || !b->list)
      return 0;
   const uint8_t *p = b->at[0].p + (size_t)first * 24;
   unsigned m = 0;
   for (unsigned k = 0; k < count; k += 6, p += 144, m += 4) {
      if (k + 12 < count)
         __builtin_prefetch(p + 288);
      uint16_t *t = b->elts + k;
      if (sprite_equal(p + 72, p + 48) && sprite_equal(p + 120, p)) {
         t[3] = m + 2;
         t[5] = m;
      } else if (sprite_equal(p + 72, p + 24) && sprite_equal(p + 120, p + 48)) {
         t[3] = m + 1;
         t[5] = m + 2;
      } else {
         return 0;
      }
      t[0] = m;
      t[1] = m + 1;
      t[2] = m + 2;
      t[4] = m + 3;
      b->list[m] = first + k;
      b->list[m + 1] = first + k + 1;
      b->list[m + 2] = first + k + 2;
      b->list[m + 3] = first + k + 4;
   }
   b->from = b->elts;
   b->use = b->list;
   return m;
}

static inline uint32_t
mix(uint32_t h, uint32_t w)
{
   h ^= w * 0x9E3779B1u;
   h = (h << 13 | h >> 19) * 5 + 0xE6546B64u;
   return h;
}

/* the table for count vertices from first into elts and list; the number of
   different ones, 0 if more than 65534 */
static unsigned
dedup_build(struct mf_batch *b, const uint8_t *const *p, const unsigned *stride,
            const unsigned *bytes, unsigned na, unsigned first, unsigned count,
            uint16_t *elts, uint32_t *list)
{
   unsigned size = 1024;
   while (size < 2 * count)
      size *= 2;
   if (b->dtab_room < size) {
      FREE(b->dtab);
      b->dtab = MALLOC(size * 4);
      b->dtab_room = b->dtab ? size : 0;
      if (!b->dtab)
         return 0;
   }
   uint32_t *const t = b->dtab;
   memset(t, 0, size * 4);
   const uint32_t m = size - 1;
   unsigned n = 0;
   b->dedup_built++;
   for (unsigned k = 0; k < count; k++) {
      const unsigned v = first + k;
      uint32_t h = 0x811C9DC5u;
      for (unsigned a = 0; a < na; a++) {
         uint32_t w[4] = {0};
         memcpy(w, p[a] + (size_t)v * stride[a], bytes[a]);
         h = mix(mix(mix(mix(h, w[0]), w[1]), w[2]), w[3]);
      }
      h ^= h >> 16;
      for (uint32_t s = h & m;; s = (s + 1) & m) {
         const uint32_t e = t[s];
         if (!e) { /* a new one: the hash's top half and its number + 1 */
            if (n == 65534)
               return 0;
            t[s] = (h & 0xFFFF0000u) | (n + 1);
            list[n] = v;
            elts[k] = n++;
            break;
         }
         if ((e ^ h) >> 16)
            continue;
         const unsigned u = list[(e & 0xFFFF) - 1];
         unsigned a = 0;
         while (a < na && !memcmp(p[a] + (size_t)u * stride[a],
                                  p[a] + (size_t)v * stride[a], bytes[a]))
            a++;
         if (a == na) {
            elts[k] = (e & 0xFFFF) - 1;
            break;
         }
      }
   }
   return n;
}

static void
dedup_drop(struct mf_dedup *d)
{
   FREE(d->elts);
   FREE(d->list);
   align_free(d->flat);
   for (unsigned a = 0; a < MF_DEDUP_ATTR; a++)
      FREE(d->copy[a]);
   memset(d, 0, sizeof *d);
}

/* the n vertices of a table in the shader's layout: attribute after attribute,
 * four vertices' x, then their y ... NULL: no memory, four() reads them where
 * they are */
static float *
dedup_flat(const struct mf_batch *b, const uint32_t *list, unsigned n)
{
   unsigned floats = 0;
   for (unsigned i = 0; i < b->nin; i++)
      if (b->at[i].stride)
         floats += align(n, 4) * flat_comps(b->at[i].f);
   float *const all = align_malloc(floats * 4, 64), *o = all;
   if (!all)
      return NULL;
   for (unsigned i = 0; i < b->nin; i++) {
      const struct mf_attr *a = &b->at[i];
      if (!a->stride)
         continue;
      const unsigned comps = flat_comps(a->f);
      for (unsigned v = 0; v < n; v += 4, o += 4 * comps) {
         const uint8_t *p[4];
         float t[16];
         for (unsigned l = 0; l < 4; l++)
            p[l] = a->p + (size_t)list[MIN2(v + l, n - 1)] * a->stride;
         fetch(t, a, p[0], p[1], p[2], p[3]);
         memcpy(o, t, 16 * comps);
      }
   }
   return all;
}

/* Are the vertices of a client array what they were? Each is compared with the
 * copy of the one it is the same as (dedup_build()). So only the array comes
 * from the memory; the copies are few enough for the second cache */
struct same {
   const uint8_t *p, *copy;
   const uint16_t *elts;
   unsigned stride, bytes;
   bool differ;
};
typedef uint32_t __attribute__((aligned(1), may_alias)) any32; /* not memcpy():
                                      GCC then goes by way of the stack */
static ALWAYS_INLINE bool
differ(const struct same *j, unsigned from, unsigned to, unsigned words)
{
   const uint8_t *p = j->p + (size_t)from * j->stride;
   uint32_t x = 0;
   for (unsigned k = from; k < to; k++, p += j->stride) {
      const any32 *const a = (const any32 *)p,
                  *const b = (const any32 *)(j->copy + j->elts[k] * words * 4);
      __builtin_prefetch(p + 256);
      x |= a[0] ^ b[0];
      if (words > 1)
         x |= a[1] ^ b[1];
      if (words > 2)
         x |= a[2] ^ b[2];
      if (words > 3)
         x |= a[3] ^ b[3];
   }
   return x;
}
static void
same_part(void *data, unsigned from, unsigned to, unsigned who)
{
   struct same *const j = data;
   bool d = __atomic_load_n(&j->differ, __ATOMIC_RELAXED);
   for (unsigned end; from < to && !d; from = end) {
      end = MIN2(from + 256, to);
      switch (j->bytes) {
      case 4: d = differ(j, from, end, 1); break;
      case 8: d = differ(j, from, end, 2); break;
      case 12: d = differ(j, from, end, 3); break;
      case 16: d = differ(j, from, end, 4); break;
      default:
         for (unsigned k = from; k < end && !d; k++)
            d = memcmp(j->p + (size_t)k * j->stride,
                       j->copy + j->elts[k] * j->bytes, j->bytes);
      }
   }
   if (d)
      __atomic_store_n(&j->differ, true, __ATOMIC_RELAXED);
}

/* the draw's vertices each once, in b->from and b->use: their number, or 0
   (the draw as it is). An entry a draw: its table, kept while every attribute
   is as it was, by its buffer's generation or, without one, by a copy of the
   different vertices. A draw whose vertices changed twice since its first table (a buffer
   written every frame) is not looked at again, nor one where less than a fifth
   would be saved */
static unsigned
dedup(struct mf_context *c, const uint32_t *gen, unsigned first, unsigned count)
{
   struct mf_batch *b = &c->batch;
   struct mf_dedup key = {.first = first, .count = count};
   unsigned bytes[MF_DEDUP_ATTR];
   for (unsigned i = 0; i < b->nin; i++) {
      if (!b->at[i].stride)
         continue; /* the same for all */
      const unsigned a = key.na++;
      key.p[a] = b->at[i].p;
      key.stride[a] = b->at[i].stride;
      key.fmt[a] = b->at[i].f;
      key.gen[a] = gen[i];
      bytes[a] = util_format_get_blocksize(b->at[i].f);
      if (bytes[a] > 16)
         return 0;
   }
   if (!key.na)
      return 0;
   struct mf_dedup *d = NULL, *old = &b->dedup[0];
   for (unsigned k = 0; k < MF_DEDUP_ENTRIES && !d; k++) {
      struct mf_dedup *e = &b->dedup[k];
      if (e->age < old->age)
         old = e;
      if (e->age && e->na == key.na && e->first == first &&
          e->count == count && !memcmp(e->p, key.p, key.na * sizeof *key.p) &&
          !memcmp(e->stride, key.stride, key.na * 4) &&
          !memcmp(e->fmt, key.fmt, key.na * 4))
         d = e;
   }
   if (d) {
      d->age = ++b->dedup_age;
      if (!d->n)
         return 0;
      bool same = true;
      for (unsigned a = 0; a < key.na && same; a++) {
         if (key.gen[a]) {
            same = d->gen[a] == key.gen[a];
            continue;
         }
         struct same j = {key.p[a] + (size_t)first * key.stride[a],
                          d->copy[a], d->elts, key.stride[a], bytes[a],
                          !d->copy[a]};
         mf_share(c, count, 2048, same_part, &j);
         same = !j.differ;
      }
      room(b, 0, 0, count);
      if (!b->elts || !b->list)
         return 0;
      if (same) {
         /* where they are: the entry stays until another draw looks */
         b->from = d->elts;
         b->use = d->list;
         b->deduped++;
         b->flat = d->flat;
         return d->n;
      }
      if (++d->changes >= 2) {
         const unsigned changes = d->changes;
         dedup_drop(d);
         *d = key;
         d->changes = changes;
         d->age = ++b->dedup_age; /* n 0: no more */
         return 0;
      }
   } else {
      d = old;
      dedup_drop(d);
      room(b, 0, 0, count);
      if (!b->elts || !b->list)
         return 0;
   }
   const unsigned changes = d->changes;
   unsigned n = dedup_build(b, key.p, key.stride, bytes, key.na, first,
                            count, b->elts, b->list);
   if (c->screen->direct == 2)
      fprintf(stderr, "pinedra direct: %u vertices without indices, %u of them "
                      "different%s\n",
              count, n, !n || n * 5 > count * 4 ? ", left as they are" : "");
   if (n * 5 > count * 4)
      n = 0;
   FREE(d->elts);
   FREE(d->list);
   align_free(d->flat);
   for (unsigned a = 0; a < MF_DEDUP_ATTR; a++)
      FREE(d->copy[a]);
   *d = key;
   d->n = n;
   d->changes = changes;
   d->age = ++b->dedup_age;
   if (!n)
      return 0;
   bool kept = (d->elts = MALLOC(count * 2)) && (d->list = MALLOC(n * 4));
   for (unsigned a = 0; a < key.na && kept; a++)
      if (!key.gen[a]) {
         d->copy[a] = MALLOC(n * bytes[a]);
         kept = d->copy[a] != NULL;
         for (unsigned v = 0; v < n && kept; v++)
            memcpy(d->copy[a] + v * bytes[a],
                   key.p[a] + (size_t)b->list[v] * key.stride[a], bytes[a]);
      }
   if (kept) {
      memcpy(d->elts, b->elts, count * 2);
      memcpy(d->list, b->list, n * 4);
      if (c->screen->dedup > 1)
         b->flat = d->flat = dedup_flat(b, d->list, n);
   } else { /* no memory: this draw's table only */
      dedup_drop(d);
   }
   b->from = b->elts;
   b->use = b->list;
   b->deduped++;
   return n;
}

/* Four adjacent records in the shader's layout. The position and colour
 * share a 16-byte load, with a separate load for the texture coordinates.
 * The default fourth position component and missing texture components
 * have already been set by varying(). */
static inline void
four_sprites(struct mf_context *c, unsigned v, unsigned who, float *in,
             float *out)
{
   const struct mf_batch *b = &c->batch;
   const uint8_t *p[4];
   float *const uvs = in + 16 * sprite_uv(b), *const col = in + 48 - 16 * sprite_uv(b);
#pragma GCC unroll 4
   for (unsigned l = 0; l < 4; ++l) {
      const unsigned k = MIN2(v + l, b->n - 1);
      const unsigned idx = b->listed ? b->use[k] : b->first + k;
      p[l] = b->at[0].p + (size_t)idx * 24;
   }
   const uint32x4x2_t ab = vtrnq_u32(vreinterpretq_u32_u8(vld1q_u8(p[0])),
                                       vreinterpretq_u32_u8(vld1q_u8(p[1])));
   const uint32x4x2_t cd = vtrnq_u32(vreinterpretq_u32_u8(vld1q_u8(p[2])),
                                       vreinterpretq_u32_u8(vld1q_u8(p[3])));
   const uint32x4_t x = vcombine_u32(vget_low_u32(ab.val[0]), vget_low_u32(cd.val[0]));
   const uint32x4_t y = vcombine_u32(vget_low_u32(ab.val[1]), vget_low_u32(cd.val[1]));
   const uint32x4_t z = vcombine_u32(vget_high_u32(ab.val[0]), vget_high_u32(cd.val[0]));
   const uint32x4_t u = vcombine_u32(vget_high_u32(ab.val[1]), vget_high_u32(cd.val[1]));
   const uint32x4x2_t uv = vuzpq_u32(
      vreinterpretq_u32_u8(vcombine_u8(vld1_u8(p[0] + 16), vld1_u8(p[1] + 16))),
      vreinterpretq_u32_u8(vcombine_u8(vld1_u8(p[2] + 16), vld1_u8(p[3] + 16))));
   vst1q_f32(in, vreinterpretq_f32_u32(x));
   vst1q_f32(in + 4, vreinterpretq_f32_u32(y));
   vst1q_f32(in + 8, vreinterpretq_f32_u32(z));
   vst1q_f32(uvs, vreinterpretq_f32_u32(uv.val[0]));
   vst1q_f32(uvs + 4, vreinterpretq_f32_u32(uv.val[1]));
   const uint32x4_t m = vdupq_n_u32(255);
   const float32x4_t s = vdupq_n_f32(1.0f / 255.0f);
   vst1q_f32(col, vmulq_f32(vcvtq_f32_u32(vandq_u32(u, m)), s));
   vst1q_f32(col + 4,
             vmulq_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(u, 8), m)), s));
   vst1q_f32(col + 8,
             vmulq_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(u, 16), m)), s));
   vst1q_f32(col + 12, vmulq_f32(vcvtq_f32_u32(vshrq_n_u32(u, 24)), s));
   mf_vs_four(c->vs, false, who, c->cb[0].data, c->cb[0].size, out);
}

struct shade {
   struct mf_context *c;
   struct kinds g;
   struct flat f[2];
   float *in[2];
   bool kept, sprites;
   uint8_t any[2], every[2]; /* the planes that a vertex is beyond, and all */
};
/* whole numbers to 17 bits, a half away from zero, as mf_f24() */
static inline int32x4_t
round17(int32x4_t x)
{
   const uint32x4_t u = vreinterpretq_u32_f32(vcvtq_f32_s32(x));
   return vcvtq_s32_f32(vreinterpretq_f32_u32(
      vbicq_u32(vaddq_u32(u, vdupq_n_u32(0x40)), vdupq_n_u32(0x7F))));
}
static void
shade_part(void *data, unsigned from, unsigned to, unsigned who)
{
   struct shade *const j = data;
   struct mf_context *const c = j->c;
   struct mf_batch *const b = &c->batch;
   const struct pipe_rasterizer_state *const r = &c->rast->draw;
   const float *const sc = c->viewport.scale, *const tr = c->viewport.translate;
   const unsigned n = b->n, pos = b->pos;
   const bool late = b->late, kept = j->kept, coarse = b->coarse;
   const float32x4_t zero = vdupq_n_f32(0), sx = vdupq_n_f32(sc[0]),
                     sy = vdupq_n_f32(sc[1]), sz = vdupq_n_f32(sc[2]),
                     tx = vdupq_n_f32(tr[0]), ty = vdupq_n_f32(tr[1]),
                     tz = vdupq_n_f32(tr[2]), by = vdupq_n_f32(256),
                     magic = vdupq_n_f32(12582912);
   const int32x4_t mbits = vdupq_n_s32(0x4B400000);
   const bool half = r->clip_halfz;
   const float32x4_t gx = vdupq_n_f32(mf_direct_guard(c, 0)), gy = vdupq_n_f32(mf_direct_guard(c, 1));
   const unsigned ucp = r->clip_plane_enable;
   float32x4_t up[2][4];
   for (unsigned k = 0; k < 2; k++)
      for (int j = 0; j < 4; j++)
         up[k][j] = vdupq_n_f32(c->clip.ucp[k][j]);
   float *o = b->soa + from / 4 * b->step;
   uint8_t any = 0, every = 255;
   for (unsigned v = from; v < to; v += 4, o += b->step) {
      /* the position's two lines of the group after next into the cache: the
       * shader's stores then hit, and the loads of them below. All the group's
       * lines cost more than they saved */
      if (v + 8 < n) {
         __builtin_prefetch(o + 2 * b->step + 16 + 16 * pos, 1);
         __builtin_prefetch(o + 2 * b->step + 16 + 16 * pos + 8, 1);
      }
      if (j->sprites)
         four_sprites(c, v, who, j->in[who], o + 16);
      else if (kept)
         four_flat(c, v, late, who, &j->f[who], o + 16);
      else
         four(c, v, late, who, &j->g, j->in[who], o + 16);
      const float *p = o + 16 + 16 * pos;
      const float32x4_t x = vld1q_f32(p), y = vld1q_f32(p + 4),
                        z = vld1q_f32(p + 8), w = vld1q_f32(p + 12);
      /* not a number: outside, so the comparisons are for inside */
      const float32x4_t xf = vmulq_f32(x, gx), yf = vmulq_f32(y, gy);
      const uint32x4_t i0 = vcgeq_f32(vsubq_f32(w, xf), zero),
                       i1 = vcgeq_f32(vaddq_f32(xf, w), zero),
                       i2 = vcgeq_f32(vsubq_f32(w, yf), zero),
                       i3 = vcgeq_f32(vaddq_f32(yf, w), zero),
                       i4 = vcgeq_f32(half ? z : vaddq_f32(z, w), zero),
                       i5 = vcgeq_f32(vsubq_f32(w, z), zero);
      uint32x4_t in6 = vandq_u32(
         vandq_u32(vandq_u32(i0, i1), vandq_u32(i2, i3)), vandq_u32(i4, i5));
      /* a user plane: the draw module's dot4, in its order. Two values, not an
       * array, and only for a draw with one: as an array on the stack, with a
       * branch for each plane, a tenth of this loop's time without any */
      uint32x4_t iu0 = vdupq_n_u32(~0u), iu1 = iu0;
#define USER(k)                                                                   vcgeq_f32(vaddq_f32(vaddq_f32(vaddq_f32(vmulq_f32(x, up[k][0]),                                                            vmulq_f32(y, up[k][1])),                                                 vmulq_f32(z, up[k][2])),                                                 vmulq_f32(w, up[k][3])),                                                  zero)
      if (ucp) {
         if (ucp & 1)
            iu0 = USER(0);
         if (ucp & 2)
            iu1 = USER(1);
         in6 = vandq_u32(in6, vandq_u32(iu0, iu1));
      }
#undef USER
      if (all(in6)) {
         memset(b->mask + v, 0, 4);
         every = 0;
      } else {
#define BIT(m, k) vbicq_u32(vdupq_n_u32(1 << k), m)
         uint32_t t[4];
         vst1q_u32(t, vorrq_u32(
                         vorrq_u32(vorrq_u32(BIT(i0, 0), BIT(i1, 1)),
                                   vorrq_u32(BIT(i2, 2), BIT(i3, 3))),
                         vorrq_u32(vorrq_u32(BIT(i4, 4), BIT(i5, 5)),
                                   vorrq_u32(BIT(iu0, 6), BIT(iu1, 7)))));
#undef BIT
#pragma GCC unroll 4
         for (int l = 0; l < 4; l++) {
            b->mask[v + l] = t[l];
            any |= t[l];
            every &= t[l];
         }
      }
      const float32x4_t i = inverse(w),
                        wx = vaddq_f32(vmulq_f32(vmulq_f32(x, i), sx), tx),
                        wy = vaddq_f32(vmulq_f32(vmulq_f32(y, i), sy), ty),
                        wz = vaddq_f32(vmulq_f32(vmulq_f32(z, i), sz), tz);
      /* 24.8, to the nearest, halves to even: the last bits of a number
       * around 1.5 * 2^23. Right up to 16384, so for all that is not clipped */
      int32x4x2_t xy = {
         {vsubq_s32(vreinterpretq_s32_f32(vaddq_f32(vmulq_f32(wx, by), magic)),
                    mbits),
          vsubq_s32(vreinterpretq_s32_f32(vaddq_f32(vmulq_f32(wy, by), magic)),
                    mbits)}};
      if (coarse) {
         xy.val[0] = round17(xy.val[0]);
         xy.val[1] = round17(xy.val[1]);
      }
      vst1q_s32((int32_t *)o, xy.val[0]);
      vst1q_s32((int32_t *)o + 4, xy.val[1]);
#ifdef __arm__
      {
         /* in two fixed registers: GCC 10 puts a pair it is given for
          * vst2q_s32() on the stack, stores and loads it back */
         register int32x4_t xa __asm__("q8") = xy.val[0];
         register int32x4_t xb __asm__("q9") = xy.val[1];
         __asm__ volatile("vst2.32 {d16-d19}, [%[d]]"
                          :
                          : [d] "r"(b->xy[v]), "w"(xa), "w"(xb)
                          : "memory");
      }
#else
      vst2q_s32(b->xy[v], xy);
#endif
      vst1q_f32(o + 12, i);
      int32_t *oz = (int32_t *)o + 8;
#ifdef __arm__
      /* z in 24 bits: 0 up to 0, 0xFFFFFF from 1 on (and 0 for not a number),
       * else z * 16777215 + 0.5 in float, truncated. All four in NEON: no trip
       * to VFP, whose every switch with NEON costs the A9 about 16 cycles */
      const int32x4_t q = vbslq_s32(
         vcltq_f32(wz, vdupq_n_f32(1)),
         vreinterpretq_s32_u32(vcvtq_u32_f32(
            vaddq_f32(vmulq_f32(wz, vdupq_n_f32(16777215)), vdupq_n_f32(.5f)))),
         vdupq_n_s32(0xFFFFFF));
      int32x4_t zi = vandq_s32(q, vreinterpretq_s32_u32(vcgtq_f32(wz, zero)));
      vst1q_s32(oz, zi);
#else
      float t[4];
      vst1q_f32(t, wz);
      for (int l = 0; l < 4; l++)
         oz[l] = mf_depth24(t[l]);
#endif
   }
   j->any[who] |= any;
   j->every[who] &= every;
}

/* Fills c->batch. False: the draw module's turn, nothing has been done */
const char *
mf_direct_plain(const struct mf_context *c, const struct pipe_draw_info *info)
{
   const struct pipe_rasterizer_state *r = &c->rast->draw;
   const struct tgsi_shader_info *s = &c->vs->draw->info;
   const unsigned size = info->index_size;
   if (!mf_triangles(info->mode, 12))
      return "points and lines";
   if (info->instance_count != 1 || info->view_mask ||
       (size && info->primitive_restart))
      return "instances and restarted strips";
   if (r->fill_front != PIPE_POLYGON_MODE_FILL ||
       r->fill_back != PIPE_POLYGON_MODE_FILL || r->flatshade ||
       r->flatshade_first || r->poly_stipple_enable || r->clamp_vertex_color)
      return "unfilled or flat polygons";
   /* GL's user clip planes on the position (glClipPlane: Neverball's
    * reflections), the first two: bits 6 and 7 of a vertex's mask, as the draw
    * module's */
   if (r->clip_plane_enable & ~3u)
      return "more than two clip planes";
   if (!r->depth_clip_near || !r->depth_clip_far ||
       s->num_written_clipdistance || s->num_written_culldistance ||
       s->writes_clipvertex || s->writes_edgeflag || s->writes_viewport_index)
      return "special clipping";
   if (c->draw->identity_viewport ||
       s->properties[TGSI_PROPERTY_VS_WINDOW_SPACE_POSITION])
      return "window coordinates";
   const float *sc = c->viewport.scale, *tr = c->viewport.translate;
   if (!(fabsf(sc[0]) + fabsf(tr[0]) < 16000 &&
         fabsf(sc[1]) + fabsf(tr[1]) < 16000))
      return "a huge viewport";
   return NULL;
}
/* The vertices of an earlier pass into the batch, for what the ARM has to do with
 * them. The GPU takes a pass without */
void
mf_direct_taken(struct mf_batch *b)
{
   const struct mf_kept *const k = &b->kept;
   const unsigned n = b->n;
   memset(b->need, 0, DIV_ROUND_UP(n, 4));
   for (unsigned v = 0; v < n; v += 4)
      memcpy(b->soa + v / 4 * b->step, k->win + 4 * v, 64);
   memcpy(b->xy, k->xy, n * sizeof *b->xy);
   memcpy(b->mask, k->mask, n);
}
#define STAGE(K)                                                               \
   do {                                                                        \
      if (c->screen->direct == 3)                                              \
         mf_stage[K] = os_time_get_nano();                                     \
   } while (0)
bool
mf_direct_shade(struct mf_context *c, const struct pipe_draw_info *info,
                const struct pipe_draw_start_count_bias *d)
{
   struct mf_batch *b = &c->batch;
   const struct tgsi_shader_info *s = &c->vs->draw->info;
   struct mf_attr *const at = b->at;
   const unsigned size = info->index_size;
   unsigned count = d->count;
   const void *elts = NULL;
   b->ranged = false;
   b->again = NULL;
   b->paired = false;
   b->kept.ready = NULL;
   mf_again_begin(c);
   if (!c->screen->direct)
      return false;
   c->why = NULL;
   if (!mf_triangles(info->mode, 12))
      return no(c, "points and lines");
   if (!mf_triangles(info->mode, count)) {
      b->tris = 0;
      return true;
   }
   const char *const why = mf_direct_plain(c, info);
   if (why)
      return no(c, why);
   const float *sc = c->viewport.scale, *tr = c->viewport.translate;
   if (!mf_vs_ready(c->vs, c->cb[0].size))
      return no(c, "an interpreted shader");
   const unsigned nin = s->num_inputs, nout = s->num_outputs;
   const int pos = c->vs->pos;
   if (nin > MAX_ATTR || nin > c->velems->count || pos < 0 || pos >= (int)nout)
      return no(c, "missing attributes");

   uint32_t limit = ~0u; /* the number of vertices the buffers hold */
   uint32_t gen[MAX_ATTR] = {0}; /* their buffers' generations, 0: none */
   for (unsigned i = 0; i < c->velems->count; i++) {
      const struct pipe_vertex_element *e = &c->velems->v[i];
      const struct pipe_vertex_buffer *v = &c->vb[e->vertex_buffer_index];
      const uint8_t *p = v->is_user_buffer ? v->buffer.user : NULL;
      if (e->vertex_buffer_index >= c->vbs || e->instance_divisor ||
          (!v->is_user_buffer && !v->buffer.resource))
         return no(c, "missing buffers");
      const unsigned from = v->buffer_offset + e->src_offset,
                     bytes = util_format_get_blocksize(e->src_format);
      if (!v->is_user_buffer) {
         const unsigned have = v->buffer.resource->width0;
         if (from > have || bytes > have - from)
            return no(c, "buffers too small");
         p = mf_resource(v->buffer.resource)->data;
         const struct mf_store *const m = mf_resource(v->buffer.resource)->store;
         if (i < nin && m && !m->persistent)
            gen[i] = __atomic_load_n(&m->gen, __ATOMIC_RELAXED);
         if (v->stride)
            limit = MIN2(limit, (have - from - bytes) / v->stride + 1);
      }
      if (!p)
         return no(c, "missing buffers");
      if (i < nin)
         at[i] = (struct mf_attr){p + from, v->stride, e->src_format,
                                  util_format_fetch_rgba_func(e->src_format)};
      if (i < nin && !at[i].fetch)
         return no(c, "a format");
   }

   STAGE(0);
   struct mf_kept *const kept = &b->kept;
   if (mf_again_find(c, info, d, kept) && kept->highest < limit) {
      /* an earlier pass's: only the program is left, for mf_direct_light() */
      const unsigned n = kept->n;
      b->lowest = kept->lowest;
      b->highest = kept->highest;
      b->ranged = true;
      b->tris = kept->tris;
      if (!b->tris)
         return true;
      b->flat = NULL;
      b->mode = PIPE_PRIM_TRIANGLES;
      b->from = b->again = kept->t;
      b->from_size = 2;
      b->base = b->first = 0;
      b->use = kept->use;
      b->listed = b->late = true;
      b->n = n;
      b->nout = nout;
      b->nin = nin;
      b->pos = pos;
      for (unsigned k = 0; k < nout && k < PIPE_MAX_SHADER_OUTPUTS; k++)
         b->written[k] = mf_vs_written(c->vs, k);
      b->step = 16 * (nout + 1);
      room(b, DIV_ROUND_UP(n, 4) * b->step, n, 0);
      if (!b->soa || !b->mask || !b->xy || !b->renamed || !b->need || !b->used)
         return no(c, "memory");
      b->clipped = kept->clipped; /* the vertices: mf_direct_taken() */
      b->edge[0] = c->guard ? tr[0] - fabsf(sc[0]) : 0;
      b->edge[1] = c->guard ? tr[1] - fabsf(sc[1]) : 0;
      b->edge[2] = c->guard ? tr[0] + fabsf(sc[0]) : 1 << 15;
      b->edge[3] = c->guard ? tr[1] + fabsf(sc[1]) : 1 << 15;
      return true;
   }

   STAGE(1);
   /* the vertices: a range of them, or a list if few of a range are used */
   unsigned first = d->start, n = count;
   bool listed = false;
   b->flat = NULL;
   if (size) {
      elts = info->has_user_indices ? info->index.user
                                    : mf_resource(info->index.resource)->data;
      if (!info->has_user_indices &&
          (uint64_t)(d->start + (uint64_t)count) * size >
             info->index.resource->width0)
         return no(c, "indices beyond the buffer");
      elts = (const uint8_t *)elts + d->start * size;
      unsigned lo = ~0u, hi = 0, i = 0;
      if (size == 2) {
         const uint16_t *e = elts;
         uint16x8_t l = vdupq_n_u16(0xFFFF), h = vdupq_n_u16(0);
         for (; i + 8 <= count; i += 8) {
            __builtin_prefetch(e + i + 128); /* 256 bytes on: the indices are
                                                read here first, from memory */
            const uint16x8_t v = vld1q_u16(e + i);
            l = vminq_u16(l, v);
            h = vmaxq_u16(h, v);
         }
         uint16_t t[16];
         vst1q_u16(t, l);
         vst1q_u16(t + 8, h);
         for (int k = 0; k < 8; k++) {
            lo = MIN2(lo, t[k]);
            hi = MAX2(hi, t[k + 8]);
         }
      }
      for (; i < count; i++) {
         const unsigned e = element(elts, size, i);
         lo = MIN2(lo, e);
         hi = MAX2(hi, e);
      }
      const int64_t top = (int64_t)hi + d->index_bias;
      if ((int64_t)lo + d->index_bias < 0 || top >= limit || hi - lo >= 1 << 20)
         return no(c, "indices out of range");
      n = hi - lo + 1;
      first = lo + d->index_bias;
      b->lowest = first;
      b->highest = top;
      b->ranged = true;
      /* more vertices between the least and the greatest index than indices:
       * only those used (a range of twice as many shaded 3.4 vertices a
       * triangle in Celeste's merged mountain, against 0.95) */
      listed = n > count + 16 || n > 65535;
      if (listed) {
         room(b, 0, 0, count);
         if (b->map_room < n) {
            FREE(b->map);
            b->map_room = n + n / 2;
            b->map = CALLOC(b->map_room, 4);
            b->turn = 0;
         }
         if (++b->turn == 1 << 16) {
            memset(b->map, 0, b->map_room * 4);
            b->turn = 1;
         }
         n = 0;
         for (unsigned k = 0; k < count; k++) {
            const unsigned e = element(elts, size, k) - lo;
            uint32_t m = b->map[e];
            if (m >> 16 != b->turn) {
               if (n == 65535)
                  return no(c, "too many vertices");
               m = b->map[e] = b->turn << 16 | n;
               b->list[n++] = e + first;
            }
            b->elts[k] = m;
         }
         b->from = b->elts;
         b->use = b->list;
         b->from_size = 2;
         b->base = 0;
      } else {
         b->from = elts;
         b->from_size = size;
         b->base = lo;
      }
   } else {
      if ((uint64_t)first + n > limit)
         return no(c, "vertices beyond the buffer");
      b->lowest = first;
      b->highest = first + n - 1;
      b->ranged = true;
      b->nin = nin;
      unsigned u = 0;
      if (c->screen->dedup && !c->split && info->mode == PIPE_PRIM_TRIANGLES) {
         if (c->screen->sprites)
            u = sprite_pairs(b, first, count);
         b->paired = u != 0;
         if (!u && count >= DEDUP_MIN)
            u = dedup(c, gen, first, count);
      }
      if (u) {
         n = u;
         listed = true;
         b->from_size = 2;
         b->base = 0;
      } else {
         if (n > 65535)
            return no(c, "too many vertices");
         b->from = NULL;
         b->from_size = 0;
         b->base = 0;
      }
   }
   STAGE(2);
   b->mode = info->mode;
   b->tris = mf_triangles(info->mode, count);
   b->n = n;
   b->nout = nout;
   b->pos = pos;
   for (unsigned k = 0; k < nout && k < PIPE_MAX_SHADER_OUTPUTS; k++)
      b->written[k] = mf_vs_written(c->vs, k);
   b->step = 16 * (nout + 1);
   b->first = first;
   b->listed = listed;
   b->nin = nin;
   room(b, DIV_ROUND_UP(n, 4) * b->step, n, 0);
   if (!b->soa || !b->mask || !b->xy || !b->renamed || !b->need || !b->used)
      return no(c, "memory");

   uint32_t reads = ~0u;
   const bool late = b->late = n >= 16 && mf_vs_lean(c->vs, &reads);
   if (late)
      memset(b->need, 0, DIV_ROUND_UP(n, 4));
   struct shade j = {.c = c, .every = {255, 255}};
   for (unsigned w = 0; w < 2; w++) {
      j.in[w] = mf_vs_places(c->vs, late, w);
      same(b, j.in[w]);
      varying(b, reads, &j.g, j.in[w]);
      j.kept = flat(b, reads, j.in[w], &j.f[w]);
   }
   STAGE(3);
   j.sprites = c->screen->sprites && !j.kept && !late && sprite_layout(b);
   mf_share(c, n, VERTS, shade_part, &j);
   STAGE(4);
   const uint8_t any = j.any[0] | j.any[1], every = j.every[0] & j.every[1];
   b->clipped = any != 0;
   b->edge[0] = c->guard ? tr[0] - fabsf(sc[0]) : 0;
   b->edge[1] = c->guard ? tr[1] - fabsf(sc[1]) : 0;
   b->edge[2] = c->guard ? tr[0] + fabsf(sc[0]) : 1 << 15;
   b->edge[3] = c->guard ? tr[1] + fabsf(sc[1]) : 1 << 15;
   if (every)
      b->tris = 0; /* all beyond the same plane */
   return true;
}

/* the triangles' vertices as the GPU takes them */
static void
mf_direct_indices(const struct mf_batch *b, uint16_t *o)
{
#define TRIS(E) MF_TRIANGLES(o, b->mode, b->tris, E)
#define E0(k)   (k)
#define E1(k)   (((const uint8_t *)b->from)[k] - b->base)
#define E2(k)   (((const uint16_t *)b->from)[k] - b->base)
#define E4(k)   (((const uint32_t *)b->from)[k] - b->base)
#ifdef __arm__
   /* a list of triangles: its indices less the base, eight at a time; the
    * same 16 bits as E2 and E4 give */
   if (b->mode == PIPE_PRIM_TRIANGLES && (b->from_size == 2 || b->from_size == 4)) {
      const unsigned n = 3 * b->tris;
      unsigned k = 0;
      if (b->from_size == 2) {
         const uint16_t *f = b->from;
         const uint16x8_t base = vdupq_n_u16(b->base);
         for (; k + 8 <= n; k += 8, o += 8)
            vst1q_u16(o, vsubq_u16(vld1q_u16(f + k), base));
         for (; k < n; k++)
            *o++ = E2(k);
      } else {
         const uint32_t *f = b->from;
         const uint32x4_t base = vdupq_n_u32(b->base);
         for (; k + 8 <= n; k += 8, o += 8)
            vst1q_u16(o, vcombine_u16(vmovn_u32(vsubq_u32(vld1q_u32(f + k), base)),
                                      vmovn_u32(vsubq_u32(vld1q_u32(f + k + 4), base))));
         for (; k < n; k++)
            *o++ = E4(k);
      }
      return;
   }
#endif
   if (b->from_size == 2) {
      TRIS(E2)
   } else if (!b->from_size) {
      TRIS(E0)
   } else if (b->from_size == 4) {
      TRIS(E4)
   } else {
      TRIS(E1)
   }
}

static void visible(struct mf_batch *, const uint16_t *, unsigned k, unsigned n,
                    unsigned cull);
struct triangles {
   struct mf_batch *b;
   uint16_t *t;
   unsigned cull;
   bool list, count;
};
static void
triangles_part(void *data, unsigned from, unsigned to, unsigned who)
{
   const struct triangles *const j = data;
   if (j->list && !j->b->paired) {
      struct mf_batch part = {.from = (const uint8_t *)j->b->from +
                                      3 * from * j->b->from_size,
                              .from_size = j->b->from_size,
                              .base = j->b->base,
                              .mode = PIPE_PRIM_TRIANGLES,
                              .tris = to - from};
      mf_direct_indices(&part, j->t + 3 * from);
   }
   if (j->count)
      memset(j->b->vis + from, 2, to - from);
   else
      visible(j->b, j->t, from, to, j->cull);
}
/* mf_direct_indices(), and for each triangle into b->vis: 0 reaches no pixel, 1
 * does, 2 only mf_direct_seen() can tell. count: for PND_ES2_DIRECT=2, all 2,
 * so that it counts them */
void
mf_direct_triangles(struct mf_context *c, uint16_t *t, unsigned cull,
                    bool count)
{
   struct mf_batch *const b = &c->batch;
   struct triangles j = {
      b, t, cull, b->mode == PIPE_PRIM_TRIANGLES && b->from_size, count};
   if (!j.list)
      mf_direct_indices(b, t);
   mf_share(c, b->tris, TRIS, triangles_part, &j);
}

/* Does a triangle that is not clipped reach a pixel of the viewport? The GPU
   finds out too, but only after it has fetched the vertices, and for a small one
   that lies between the pixels' centres after the whole setup. cull: as in the
   register CULL. The same integers as the GPU's, so nothing is left out that it
   would draw */
bool
mf_direct_seen(struct mf_batch *b, const uint16_t *t, unsigned cull)
{
   const int32_t *p = b->xy[t[0]], *q = b->xy[t[1]], *r = b->xy[t[2]];
   b->seen++;
   const int64_t area = (int64_t)(q[0] - p[0]) * (r[1] - p[1]) -
                        (int64_t)(r[0] - p[0]) * (q[1] - p[1]);
   const bool ccw = area < 0, front = ccw != !!(cull & 4);
   if (!area || (cull & 1 && !front) || (cull & 2 && front)) {
      b->away++;
      return false;
   }
   /* the centres are at 128 in 256: the first at or after the least x, the last
    * at or before the greatest */
   const int x0 = MAX2((MIN3(p[0], q[0], r[0]) + 127) >> 8, b->edge[0]),
             x1 = MIN2((MAX3(p[0], q[0], r[0]) - 128) >> 8, b->edge[2] - 1),
             y0 = MAX2((MIN3(p[1], q[1], r[1]) + 127) >> 8, b->edge[1]),
             y1 = MIN2((MAX3(p[1], q[1], r[1]) - 128) >> 8, b->edge[3] - 1);
   if (x1 < x0 || y1 < y0) {
      b->tiny++;
      return false;
   }
   if (x1 == x0 && y1 == y0) { /* one: strictly outside an edge? On an edge
                                  counts as inside here, the GPU decides */
      const int x = x0 * 256 + 128, y = y0 * 256 + 128;
      const int64_t s = ccw ? -1 : 1;
      const int32_t *const v[4] = {p, q, r, p};
      for (int e = 0; e < 3; e++)
         if (s * ((int64_t)(v[e + 1][0] - v[e][0]) * (y - v[e][1]) -
                  (int64_t)(v[e + 1][1] - v[e][1]) * (x - v[e][0])) <
             0) {
            b->missed++;
            return false;
         }
   }
   return true;
}

/* mf_direct_seen() for the triangles from k to n, four at a time, see
 * mf_direct_triangles(). 2: a triangle with the centre of one pixel in its box,
 * or the last few. The same integers: the area exactly in 64 bits. Triangles
 * with a vertex beyond a plane get any answer; nobody asks */
static void
visible(struct mf_batch *b, const uint16_t *t, unsigned k, unsigned n,
        unsigned cull)
{
   uint8_t *const vis = b->vis;
   {
      const uint32x4_t away = vdupq_n_u32(cull & 4 ? ~0u : 0),
                       back = vdupq_n_u32(cull & 1 ? ~0u : 0),
                       front = vdupq_n_u32(cull & 2 ? ~0u : 0);
      const int32x4_t e0 = vdupq_n_s32(b->edge[0]), e1 = vdupq_n_s32(b->edge[1]),
                      e2 = vdupq_n_s32(b->edge[2] - 1),
                      e3 = vdupq_n_s32(b->edge[3] - 1),
                      c127 = vdupq_n_s32(127), c128 = vdupq_n_s32(128);
      const int32_t(*const xy)[2] = b->xy;
      for (; k + 4 <= n; k += 4) {
         const uint16_t *i = t + 3 * k;
         int32x4_t x[3], y[3];
         for (int j = 0; j < 3; j++) {
            const int32x4x2_t v = vuzpq_s32(
               vcombine_s32(vld1_s32(xy[i[j]]), vld1_s32(xy[i[3 + j]])),
               vcombine_s32(vld1_s32(xy[i[6 + j]]), vld1_s32(xy[i[9 + j]])));
            x[j] = v.val[0];
            y[j] = v.val[1];
         }
         const int32x4_t ax = vsubq_s32(x[1], x[0]), ay = vsubq_s32(y[1], y[0]),
                         bx = vsubq_s32(x[2], x[0]), by = vsubq_s32(y[2], y[0]);
         int64x2_t lo = vmull_s32(vget_low_s32(ax), vget_low_s32(by)),
                   hi = vmull_s32(vget_high_s32(ax), vget_high_s32(by));
         lo = vmlsl_s32(lo, vget_low_s32(bx), vget_low_s32(ay));
         hi = vmlsl_s32(hi, vget_high_s32(bx), vget_high_s32(ay));
         const int32x4_t top = vcombine_s32(vshrn_n_s64(lo, 32),
                                            vshrn_n_s64(hi, 32)),
                         bottom = vcombine_s32(vmovn_s64(lo), vmovn_s64(hi));
         const uint32x4_t none = vceqq_s32(vorrq_s32(top, bottom), vdupq_n_s32(0)),
                          ccw = vcltq_s32(top, vdupq_n_s32(0)),
                          facing = veorq_u32(ccw, away),
                          gone = vorrq_u32(
                             none, vorrq_u32(vbicq_u32(back, facing),
                                             vandq_u32(front, facing)));
         const int32x4_t lx = vmaxq_s32(
                            vshrq_n_s32(vaddq_s32(vminq_s32(vminq_s32(x[0], x[1]), x[2]), c127), 8), e0),
                         hx = vminq_s32(
                            vshrq_n_s32(vsubq_s32(vmaxq_s32(vmaxq_s32(x[0], x[1]), x[2]), c128), 8), e2),
                         ly = vmaxq_s32(
                            vshrq_n_s32(vaddq_s32(vminq_s32(vminq_s32(y[0], y[1]), y[2]), c127), 8), e1),
                         hy = vminq_s32(
                            vshrq_n_s32(vsubq_s32(vmaxq_s32(vmaxq_s32(y[0], y[1]), y[2]), c128), 8), e3);
         const uint32x4_t empty = vorrq_u32(vcltq_s32(hx, lx), vcltq_s32(hy, ly)),
                          one = vandq_u32(vceqq_s32(hx, lx), vceqq_s32(hy, ly)),
                          out = vorrq_u32(gone, empty);
         /* 0, 1, or 2 where one pixel's centre decides */
         const uint32x4_t v = vbicq_u32(
            vbslq_u32(one, vdupq_n_u32(2), vdupq_n_u32(1)), out);
         const uint16x4_t v16 = vmovn_u32(v);
         vst1_lane_u32((uint32_t *)(vis + k),
                       vreinterpret_u32_u8(vmovn_u16(vcombine_u16(v16, v16))), 0);
      }
   }
   memset(vis + k, 2, n - k);
}

/* For a draw without clipping, whose mask is 1 for the vertices that the n
 * indices use and 0 for the others: their number. The indices get new ones
 * without gaps */
unsigned
mf_direct_used(struct mf_batch *b, uint16_t *t, unsigned n)
{
   unsigned k = 0;
   for (unsigned v = 0; v < b->n; v++) {
      b->renamed[v] = k;
      k += b->mask[v];
   }
   if (k < b->n)
      for (unsigned i = 0; i < n; i++)
         t[i] = b->renamed[t[i]];
   return k;
}

/* The same for a draw with clipping, whose mask holds the planes: the vertices
 * that the n triangles which do not cross a plane use, marked in used, and
 * their new numbers in renamed. The triangles keep the old ones (the clipper
 * and the tests read the shader's outputs by them): mf_direct_renamed() gives
 * the GPU's */
unsigned
mf_direct_used_some(struct mf_batch *b, const uint16_t *t, const uint8_t *cross,
                    unsigned n)
{
   unsigned k = 0;
   memset(b->used, 0, b->n);
   for (unsigned i = 0; i < n; i++)
      if (!cross[i])
         b->used[t[3 * i]] = b->used[t[3 * i + 1]] = b->used[t[3 * i + 2]] = 1;
   for (unsigned v = 0; v < b->n; v++) {
      b->renamed[v] = k;
      k += b->used[v];
   }
   return k;
}

/* n indices with mf_direct_used_some()'s numbers */
void
mf_direct_renamed(const struct mf_batch *b, const uint16_t *t, uint16_t *o,
                  unsigned n)
{
   for (unsigned i = 0; i < n; i++)
      o[i] = b->renamed[t[i]];
}

#ifdef __arm__
/* mf_direct_vertices() for a program with at most two varyings, of c0 and c1
 * components (0: none): each vertex straight from the registers with lane
 * stores, in its order. No transpose, no buffer on the stack, and nothing past
 * a vertex's end: 31 ns a 40-byte vertex write-combined, against 99 for the
 * transpose through the stack, and 61 varying by varying (.exp/wc/vxwc.c on
 * .62). In assembly with the registers fixed: from intrinsics GCC 10 builds
 * each store's register tuple on the stack. Position in q8 to q11, the first
 * varying in q12 to q15, the second in q0 to q3; lane l of q n is
 * d(2n + l / 2)[l % 2] */
#define PL0 "vst4.32 {d16[0],d18[0],d20[0],d22[0]}, [%[d]]!\n\t"
#define PL1 "vst4.32 {d16[1],d18[1],d20[1],d22[1]}, [%[d]]!\n\t"
#define PL2 "vst4.32 {d17[0],d19[0],d21[0],d23[0]}, [%[d]]!\n\t"
#define PL3 "vst4.32 {d17[1],d19[1],d21[1],d23[1]}, [%[d]]!\n\t"
#define A0L0 ""
#define A0L1 ""
#define A0L2 ""
#define A0L3 ""
#define A1L0 "vst1.32 {d24[0]}, [%[d]]!\n\t"
#define A1L1 "vst1.32 {d24[1]}, [%[d]]!\n\t"
#define A1L2 "vst1.32 {d25[0]}, [%[d]]!\n\t"
#define A1L3 "vst1.32 {d25[1]}, [%[d]]!\n\t"
#define A2L0 "vst2.32 {d24[0],d26[0]}, [%[d]]!\n\t"
#define A2L1 "vst2.32 {d24[1],d26[1]}, [%[d]]!\n\t"
#define A2L2 "vst2.32 {d25[0],d27[0]}, [%[d]]!\n\t"
#define A2L3 "vst2.32 {d25[1],d27[1]}, [%[d]]!\n\t"
#define A3L0 "vst3.32 {d24[0],d26[0],d28[0]}, [%[d]]!\n\t"
#define A3L1 "vst3.32 {d24[1],d26[1],d28[1]}, [%[d]]!\n\t"
#define A3L2 "vst3.32 {d25[0],d27[0],d29[0]}, [%[d]]!\n\t"
#define A3L3 "vst3.32 {d25[1],d27[1],d29[1]}, [%[d]]!\n\t"
#define A4L0 "vst4.32 {d24[0],d26[0],d28[0],d30[0]}, [%[d]]!\n\t"
#define A4L1 "vst4.32 {d24[1],d26[1],d28[1],d30[1]}, [%[d]]!\n\t"
#define A4L2 "vst4.32 {d25[0],d27[0],d29[0],d31[0]}, [%[d]]!\n\t"
#define A4L3 "vst4.32 {d25[1],d27[1],d29[1],d31[1]}, [%[d]]!\n\t"
#define E0L0 ""
#define E0L1 ""
#define E0L2 ""
#define E0L3 ""
#define E1L0 "vst1.32 {d0[0]}, [%[d]]!\n\t"
#define E1L1 "vst1.32 {d0[1]}, [%[d]]!\n\t"
#define E1L2 "vst1.32 {d1[0]}, [%[d]]!\n\t"
#define E1L3 "vst1.32 {d1[1]}, [%[d]]!\n\t"
#define E2L0 "vst2.32 {d0[0],d2[0]}, [%[d]]!\n\t"
#define E2L1 "vst2.32 {d0[1],d2[1]}, [%[d]]!\n\t"
#define E2L2 "vst2.32 {d1[0],d3[0]}, [%[d]]!\n\t"
#define E2L3 "vst2.32 {d1[1],d3[1]}, [%[d]]!\n\t"
#define E3L0 "vst3.32 {d0[0],d2[0],d4[0]}, [%[d]]!\n\t"
#define E3L1 "vst3.32 {d0[1],d2[1],d4[1]}, [%[d]]!\n\t"
#define E3L2 "vst3.32 {d1[0],d3[0],d5[0]}, [%[d]]!\n\t"
#define E3L3 "vst3.32 {d1[1],d3[1],d5[1]}, [%[d]]!\n\t"
#define E4L0 "vst4.32 {d0[0],d2[0],d4[0],d6[0]}, [%[d]]!\n\t"
#define E4L1 "vst4.32 {d0[1],d2[1],d4[1],d6[1]}, [%[d]]!\n\t"
#define E4L2 "vst4.32 {d1[0],d3[0],d5[0],d7[0]}, [%[d]]!\n\t"
#define E4L3 "vst4.32 {d1[1],d3[1],d5[1],d7[1]}, [%[d]]!\n\t"
#define LANES(c0, c1)                                                          \
   static void lanes_##c0##c1(const struct mf_batch *b, const int *r,          \
                              uint8_t *o, unsigned bytes, const uint8_t *used, \
                              unsigned from, unsigned to)                      \
   {                                                                           \
      const float *s = b->soa + from / 4 * b->step;                            \
      const float32x4_t zero = vdupq_n_f32(0);                                 \
      register float32x4_t p0 __asm__("q8"), p1 __asm__("q9"), p2 __asm__("q10"),          \
         p3 __asm__("q11");                                                        \
      register float32x4_t a0 __asm__("q12") = zero, a1 __asm__("q13") = zero,         \
                           a2 __asm__("q14") = zero, a3 __asm__("q15") = zero;         \
      register float32x4_t e0 __asm__("q0") = zero, e1 __asm__("q1") = zero,           \
                           e2 __asm__("q2") = zero, e3 __asm__("q3") = zero;           \
      for (unsigned v = from; v < to; v += 4, s += b->step) {                  \
         if (used && v + 4 <= b->n) {                                          \
            uint32_t m;                                                        \
            memcpy(&m, used + v, 4);                                           \
            if (!m)                                                            \
               continue;                                                       \
         }                                                                     \
         const unsigned m = MIN2(4, b->n - v);                                 \
         if (v + 8 < b->n) {                                                   \
            /* the lines read here of the group after next: the batch is past  \
             * the L1 by now, and these loads were most of the time */          \
            const float *t = s + 2 * b->step;                                  \
            __builtin_prefetch(t);                                             \
            __builtin_prefetch(t + 8);                                         \
            if (c0 && r[0] >= 0)                                               \
               __builtin_prefetch(t + r[0]);                                   \
            if (c0 > 2 && r[2] >= 0)                                           \
               __builtin_prefetch(t + r[2]);                                   \
            if (c1 && r[4] >= 0)                                               \
               __builtin_prefetch(t + r[4]);                                   \
            if (c1 > 2 && r[6] >= 0)                                           \
               __builtin_prefetch(t + r[6]);                                   \
         }                                                                     \
         p0 = vld1q_f32(s);                                                    \
         p1 = vld1q_f32(s + 4);                                                \
         p2 = vld1q_f32(s + 8);                                                \
         p3 = vld1q_f32(s + 12);                                               \
         /* only the components stored (mf_vs_written()): the others stay 0    \
          * in their registers */                                              \
         if (c0 > 0 && r[0] >= 0)                                              \
            a0 = vld1q_f32(s + r[0]);                                          \
         if (c0 > 1 && r[1] >= 0)                                              \
            a1 = vld1q_f32(s + r[1]);                                          \
         if (c0 > 2 && r[2] >= 0)                                              \
            a2 = vld1q_f32(s + r[2]);                                          \
         if (c0 > 3 && r[3] >= 0)                                              \
            a3 = vld1q_f32(s + r[3]);                                          \
         if (c1 > 0 && r[4] >= 0)                                              \
            e0 = vld1q_f32(s + r[4]);                                          \
         if (c1 > 1 && r[5] >= 0)                                              \
            e1 = vld1q_f32(s + r[5]);                                          \
         if (c1 > 2 && r[6] >= 0)                                              \
            e2 = vld1q_f32(s + r[6]);                                          \
         if (c1 > 3 && r[7] >= 0)                                              \
            e3 = vld1q_f32(s + r[7]);                                          \
         VERTEX(c0, c1, 0)                                                     \
         VERTEX(c0, c1, 1)                                                     \
         VERTEX(c0, c1, 2)                                                     \
         VERTEX(c0, c1, 3)                                                     \
      }                                                                        \
   }
#define VERTEX(c0, c1, l)                                                      \
   if (l < m && (!used || used[v + l])) {                                      \
      float *d = (float *)o;                                                   \
      __asm__ volatile(PL##l A##c0##L##l E##c1##L##l                           \
                       : [d] "+r"(d)                                           \
                       : "w"(p0), "w"(p1), "w"(p2), "w"(p3), "w"(a0),          \
                         "w"(a1), "w"(a2), "w"(a3), "w"(e0), "w"(e1),          \
                         "w"(e2), "w"(e3)                                      \
                       : "memory");                                            \
      o += bytes;                                                              \
   }
LANES(0, 0)
LANES(1, 0) LANES(2, 0) LANES(3, 0) LANES(4, 0)
LANES(1, 1) LANES(1, 2) LANES(1, 3) LANES(1, 4)
LANES(2, 1) LANES(2, 2) LANES(2, 3) LANES(2, 4)
LANES(3, 1) LANES(3, 2) LANES(3, 3) LANES(3, 4)
LANES(4, 1) LANES(4, 2) LANES(4, 3) LANES(4, 4)
#undef LANES
#undef VERTEX
static void (*const lanes_for[5][5])(const struct mf_batch *, const int *,
                                     uint8_t *, unsigned, const uint8_t *,
                                     unsigned, unsigned) = {
   {lanes_00},
   {lanes_10, lanes_11, lanes_12, lanes_13, lanes_14},
   {lanes_20, lanes_21, lanes_22, lanes_23, lanes_24},
   {lanes_30, lanes_31, lanes_32, lanes_33, lanes_34},
   {lanes_40, lanes_41, lanes_42, lanes_43, lanes_44},
};
#endif

/* where a varying's component x is in a group of four vertices, or -1: 0 in all,
 * not stored (mf_vs_written()) */
static inline int
component(const struct mf_batch *b, const int *src, const struct mf_varying *v,
          unsigned x)
{
   const int r = src[v->from[x]];
   return r >= 0 && b->written[r] >> v->sel[x] & 1
             ? 16 * (r + 1) + 4 * v->sel[x]
             : -1;
}
struct vertices {
   const struct mf_batch *b;
   const struct mf_prog *p;
   const int *src;
   uint8_t *o;
   unsigned bytes;
   const uint8_t *used;
};
static void
vertices_part(void *data, unsigned from, unsigned to, unsigned who)
{
   const struct vertices *const j = data;
   const struct mf_batch *const b = j->b;
   const struct mf_prog *const p = j->p;
   const int *const src = j->src;
   const uint8_t *const used = j->used;
   const unsigned bytes = j->bytes;
   /* No mask means all vertices, in order. No rename table was built,
    * so each worker starts at its own original vertex number. */
   uint8_t *o = j->o + (used ? b->renamed[from] : from) * bytes;
#ifdef __arm__
   if (p->varyings <= 2) {
      int r[8];
      for (unsigned k = 0; k < p->varyings; k++)
         for (unsigned x = 0; x < p->var[k].comps; x++)
            r[4 * k + x] = component(b, src, &p->var[k], x);
      lanes_for[p->varyings > 0 ? p->var[0].comps : 0]
               [p->varyings > 1 ? p->var[1].comps : 0](b, r, o, bytes, used,
                                                       from, to);
      return;
   }
#endif
   const float *s = b->soa + from / 4 * b->step;
   for (unsigned v = from; v < to; v += 4, s += b->step) {
      if (used && v + 4 <= b->n) {
         uint32_t m;
         memcpy(&m, used + v, 4);
         if (!m)
            continue;
      }
      float t[4][4 + 4 * 8 + 4];
      float32x4_t q[4] = {vld1q_f32(s), vld1q_f32(s + 4), vld1q_f32(s + 8),
                          vld1q_f32(s + 12)};
      unsigned at = 4;
      turn(q);
      for (int l = 0; l < 4; l++)
         vst1q_f32(t[l], q[l]);
      for (unsigned k = 0; k < p->varyings; k++) {
         for (unsigned x = 0; x < 4; x++) {
            const int f =
               x < p->var[k].comps ? component(b, src, &p->var[k], x) : -1;
            q[x] = f >= 0 ? vld1q_f32(s + f) : vdupq_n_f32(0);
         }
         turn(q);
         for (int l = 0; l < 4; l++)
            vst1q_f32(t[l] + at, q[l]);
         at += p->var[k].comps;
      }
      for (unsigned l = 0; l < MIN2(4, b->n - v); l++) {
         if (used && !used[v + l])
            continue;
         /* whole lines of four, except where another piece's vertex may follow */
         if (v + 4 < to)
            for (unsigned k = 0; k < at; k += 4)
               vst1q_f32((float *)o + k, vld1q_f32(t[l] + k));
         else
            memcpy(o, t[l], at * 4);
         o += bytes;
      }
   }
}
/* The marked vertices at b->renamed offsets, or all in order for NULL.
 * src: the shader's output for each varying, or -1 */
void
mf_direct_vertices(struct mf_context *c, const struct mf_prog *p,
                   const int *src, uint8_t *o, unsigned bytes,
                   const uint8_t *used)
{
   struct vertices j = {&c->batch, p, src, o, bytes, used};
   mf_share(c, c->batch.n, VERTS, vertices_part, &j);
}

/* A full RGBA varying is laid out as four consecutive vectors. Test the
 * exact white value in one pass, using the same padded lanes as within().
 * Reduce once per group instead of bouncing between ARM and NEON four times. */
bool
mf_direct_ones(const struct mf_batch *b, int output)
{
   if (output < 0 || (b->written[output] & 15) != 15)
      return false;
   const float *s = b->soa + 16 * (output + 1);
   const float32x4_t one = vdupq_n_f32(1.0f);
   for (unsigned v = 0; v < b->n; v += 4, s += b->step) {
      const uint32x4_t rg = vandq_u32(vceqq_f32(vld1q_f32(s), one),
                                      vceqq_f32(vld1q_f32(s + 4), one));
      const uint32x4_t ba = vandq_u32(vceqq_f32(vld1q_f32(s + 8), one),
                                      vceqq_f32(vld1q_f32(s + 12), one));
      if (!all(vandq_u32(rg, ba)))
         return false;
   }
   return true;
}

/* does the component keep within lo and hi in all vertices that are used? */
bool
mf_direct_within(const struct mf_batch *b, int output, unsigned comp, float lo,
                 float hi)
{
   const float *s = b->soa + 16 * (output + 1) + 4 * comp;
   const float32x4_t l = vdupq_n_f32(lo), h = vdupq_n_f32(hi);
   if (output < 0 || !(b->written[output] >> comp & 1))
      return lo <= 0 && hi >= 0; /* 0 throughout */
   for (unsigned v = 0; v < b->n; v += 4, s += b->step) {
      if (b->late && b->need[v / 4] != 2)
         continue;
      const float32x4_t f = vld1q_f32(s);
      if (!all(vandq_u32(vcgeq_f32(f, l), vcleq_f32(f, h))))
         return false;
   }
   return true;
}

/* A corner of a polygon that is being clipped: its clip position, and what the
 * draw module would write for it (window position, 1/w, the varyings) */
struct corner {
   float clip[4], v[4 + 4 * 8];
   int at; /* among the vertices written, -1 not yet */
};
/* from `out` towards `in` by t, in the same order of operations as Mesa's */
static inline void
between(float *d, float t, const float *out, const float *in)
{
   const float32x4_t o = vld1q_f32(out);
   vst1q_f32(d, vaddq_f32(o, vmulq_n_f32(vsubq_f32(vld1q_f32(in), o), t)));
}
static void
cut(struct corner *d, float t, const struct corner *out, const struct corner *in,
    unsigned inputs, const float *sc, const float *tr)
{
   between(d->clip, t, out->clip, in->clip);
   const float w = 1.0f / d->clip[3];
   for (int x = 0; x < 3; x++)
      d->v[x] = d->clip[x] * w * sc[x] + tr[x];
   d->v[3] = w;
   for (unsigned k = 1; k <= inputs; k++)
      between(d->v + 4 * k, t, out->v + 4 * k, in->v + 4 * k);
   d->at = -1;
}
/* The same triangles as Mesa's do_clip_tri() makes, in the same order, without the
 * stages around it, which cost more than the clipping. False: nothing is done */
static bool
clip(struct mf_context *c, const uint16_t *tri, unsigned n, const float plane[][4])
{
   enum {
      CORNERS = 32, /* of a polygon: three, and one more for each of eight planes */
      VERTS = 1024,
      IDX = 3 * VERTS
   };
   const struct mf_batch *b = &c->batch;
   const struct mf_variant *const v = c->var;
   const float *sc = c->viewport.scale, *tr = c->viewport.translate;
   const unsigned inputs = v->p.inputs, size = 4 * (1 + inputs);
   float *o = NULL;
   uint16_t idx[IDX];
   unsigned verts = 0, ni = 0;
   if (!c->screen->clip || !c->fs->smooth || inputs > 8 || v->src_vs != c->vs->id)
      return false;
   for (unsigned t = 0; t < n; t++) {
      struct corner made[CORNERS + 3], *list[2][CORNERS + 1], **in = list[0], **to = list[1];
      unsigned m = 0, used = 3, have = 3;
      for (int k = 0; k < 3; k++) {
         struct corner *const q = in[k] = &made[k];
         const unsigned i = tri[3 * t + k];
         const float *const s = b->soa + (i / 4) * b->step + i % 4;
         q->at = -1;
         m |= b->mask[i];
         for (int x = 0; x < 4; x++)
            q->clip[x] = b->written[b->pos] >> x & 1 ? s[16 * (b->pos + 1) + 4 * x] : 0;
         for (int x = 0; x < 3; x++)
            q->v[x] = q->clip[x] * s[12] * sc[x] + tr[x];
         q->v[3] = s[12];
         for (unsigned j = 0; j < inputs; j++) {
            const int f = v->src[j];
            for (int x = 0; x < 4; x++)
               q->v[4 + 4 * j + x] = b->written[f] >> x & 1 ? s[16 * (f + 1) + 4 * x] : 0;
         }
      }
      for (; m && have >= 3; m &= m - 1) {
         const float *const p = plane[ffs(m) - 1];
#define INSIDE(q) ((q)->clip[0] * p[0] + (q)->clip[1] * p[1] + (q)->clip[2] * p[2] + (q)->clip[3] * p[3])
         struct corner *last = in[0];
         float d0 = INSIDE(last);
         unsigned k = 0;
         in[have] = in[0];
         bool bad = util_is_inf_or_nan(d0);
         for (unsigned i = 1; i <= have && !bad; i++) {
            struct corner *const q = in[i];
            const float d = INSIDE(q);
            bad = util_is_inf_or_nan(d) || k + 2 > CORNERS || used == ARRAY_SIZE(made);
            if (bad)
               break;
            if (d0 >= 0)
               to[k++] = last;
            if (d0 >= 0 ? d < 0 : !(d < 0)) {
               struct corner *const x = to[k++] = &made[used++];
               const float all = d - d0;
               /* from the end that is nearer to the plane */
               if (d < 0 ? -d < d0 : !(-d0 < d))
                  cut(x, d / all, q, last, inputs, sc, tr);
               else
                  cut(x, -d0 / all, last, q, inputs, sc, tr);
            }
            last = q;
            d0 = d;
         }
#undef INSIDE
         have = bad ? 0 : k;
         struct corner **const s = in;
         in = to;
         to = s;
      }
      if (have < 3)
         continue;
      if (o && (verts + have > VERTS || ni + 3 * (have - 2) > IDX)) {
         mf_clipped(c, idx, ni, verts);
         o = NULL;
      }
      if (!o) {
         if (!(o = mf_clipped_room(c, inputs, VERTS)))
            return true;
         verts = ni = 0;
      }
      for (unsigned k = 0; k < have; k++)
         if (in[k]->at < 0) {
            memcpy(o + verts * size, in[k]->v, size * 4);
            in[k]->at = verts++;
         }
      for (unsigned k = 2; k < have; k++) {
         idx[ni++] = in[k - 1]->at;
         idx[ni++] = in[k]->at;
         idx[ni++] = in[0]->at;
      }
   }
   if (o)
      mf_clipped(c, idx, ni, verts);
   return true;
}

/* n triangles that cross clip planes, through the clipper above or Mesa's; the
 * results come back by way of emit() */
void
mf_direct_clip(struct mf_context *c, const uint16_t *tri, unsigned n)
{
   const struct mf_batch *b = &c->batch;
   struct draw_context *draw = c->draw;
   const bool half = c->rast->draw.clip_halfz;
   const float *sc = c->viewport.scale, *tr = c->viewport.translate;
   const float gx = mf_direct_guard(c, 0), gy = mf_direct_guard(c, 1); /* as mf_direct_shade() */
   const float plane[6][4] = {{-gx, 0, 0, 1}, {gx, 0, 0, 1},
                              {0, -gy, 0, 1}, {0, gy, 0, 1},
                              {0, 0, 1, 1},   {0, 0, -1, 1}};
   c->clip_tris += n;
   for (unsigned t = 0; t < n; t++) {
      const unsigned m = b->mask[tri[3 * t]] | b->mask[tri[3 * t + 1]] |
                         b->mask[tri[3 * t + 2]];
      for (int k = 0; k < 8; k++)
         c->clip_plane[k] += m >> k & 1;
      c->clip_sides += !(m & ~0xFu);
   }
   float all[8][4], kept[6][4]; /* the draw module's own, for its draws */
   memcpy(all, plane, sizeof plane);
   memcpy(all + 6, draw->plane + 6, 2 * sizeof *all); /* GL's user planes */
   if (half)
      all[4][3] = 0;
   if (clip(c, tri, n, all))
      return;
   memcpy(kept, draw->plane, sizeof kept);
   memcpy(draw->plane, all, sizeof kept);
   draw_prepare_shader_outputs(draw);
   const unsigned stride =
      sizeof(struct vertex_header) + 16 * draw_total_vs_outputs(draw);
   for (unsigned from = 0; from < n; from += 256) {
      const unsigned k = MIN2(n - from, 256);
      char *m = CALLOC(3 * k, stride);
      ushort e[768];
      unsigned length = 3 * k;
      if (!m)
         break;
      for (unsigned i = 0; i < 3 * k; i++) {
         struct vertex_header *h = (struct vertex_header *)(m + i * stride);
         const unsigned v = tri[3 * from + i];
         const float *s = b->soa + (v / 4) * b->step + 16 + v % 4;
         e[i] = i;
         for (unsigned o = 0; o < b->nout; o++, s += 16)
            for (int j = 0; j < 4; j++)
               h->data[o][j] = b->written[o] >> j & 1 ? s[4 * j] : 0;
         float *p = h->data[b->pos];
         memcpy(h->clip_pos, p, 16);
         h->clipmask = b->mask[v];
         h->edgeflag = 1;
         h->pad = 0;
         h->vertex_id = UNDEFINED_VERTEX_ID;
         if (!b->mask[v]) {
            const float w = b->soa[(v / 4) * b->step + 12 + v % 4];
            p[0] = p[0] * w * sc[0] + tr[0];
            p[1] = p[1] * w * sc[1] + tr[1];
            p[2] = p[2] * w * sc[2] + tr[2];
            p[3] = w;
         }
      }
      const struct draw_vertex_info vi = {.verts = (struct vertex_header *)m,
                                          .vertex_size = stride,
                                          .stride = stride,
                                          .count = 3 * k};
      const struct draw_prim_info pi = {.linear = false,
                                        .elts = e,
                                        .count = 3 * k,
                                        .prim = PIPE_PRIM_TRIANGLES,
                                        .primitive_lengths = &length,
                                        .primitive_count = 1};
      draw_pipeline_run(draw, &vi, &pi);
      draw_flush(draw);
      FREE(m);
   }
   memcpy(draw->plane, kept, sizeof kept);
}
#else
const char *
mf_direct_plain(const struct mf_context *c, const struct pipe_draw_info *info)
{
   return "no NEON";
}
float
mf_direct_guard(const struct mf_context *c, int axis)
{
   return 1;
}
bool
mf_direct_shade(struct mf_context *c, const struct pipe_draw_info *info,
                const struct pipe_draw_start_count_bias *d)
{
   return false;
}
void
mf_direct_corner(const struct mf_batch *b, unsigned v, int output, float o[8])
{
}
void
mf_direct_light(struct mf_context *c, const uint16_t *t, unsigned tris)
{
}
bool
mf_direct_seen(struct mf_batch *b, const uint16_t *t, unsigned cull)
{
   return true;
}
unsigned
mf_direct_used(struct mf_batch *b, uint16_t *t, unsigned n)
{
   return b->n;
}
unsigned
mf_direct_used_some(struct mf_batch *b, const uint16_t *t, const uint8_t *cross,
                    unsigned n)
{
   return b->n;
}
void
mf_direct_taken(struct mf_batch *b)
{
}
void
mf_direct_renamed(const struct mf_batch *b, const uint16_t *t, uint16_t *o,
                  unsigned n)
{
}
void
mf_direct_triangles(struct mf_context *c, uint16_t *t, unsigned cull,
                    bool count)
{
}
void
mf_direct_vertices(struct mf_context *c, const struct mf_prog *p,
                   const int *src, uint8_t *o, unsigned bytes,
                   const uint8_t *used)
{
}
bool
mf_direct_within(const struct mf_batch *b, int output, unsigned comp, float lo,
                 float hi)
{
   return false;
}
void
mf_direct_clip(struct mf_context *c, const uint16_t *tri, unsigned n)
{
}
#endif
uint64_t mf_stage[MF_STAGES];
void
mf_direct_free(struct mf_batch *b)
{
   align_free(b->soa);
   FREE(b->mask);
   FREE(b->xy);
   FREE(b->renamed);
   FREE(b->need);
   FREE(b->tri);
   FREE(b->bare);
   FREE(b->cross);
   FREE(b->vis);
   FREE(b->used);
   FREE(b->elts);
   FREE(b->list);
   FREE(b->map);
   FREE(b->dtab);
   for (unsigned k = 0; k < MF_DEDUP_ENTRIES; k++) {
      FREE(b->dedup[k].elts);
      FREE(b->dedup[k].list);
      align_free(b->dedup[k].flat);
      for (unsigned a = 0; a < MF_DEDUP_ATTR; a++)
         FREE(b->dedup[k].copy[a]);
   }
}
