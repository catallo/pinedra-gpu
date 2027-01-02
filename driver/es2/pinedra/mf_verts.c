/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* Vertices shaded by the GPU (SPEC_ES2 4.1, ES2_VERTEX.md): draws whose buffers
 * stay the same from picture to picture. Their attributes are copied to the
 * GPU's memory once, as the vertex program reads them, and a box is kept around
 * every 256 triangles. For a draw, the CPU finds where the boxes are from the
 * clip positions of a few points; mf_context.c sends the rest */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include "draw/draw_context.h"
#include "draw/draw_vs.h"
#include "util/format/u_format.h"
#include "util/hash_table.h"
#include "util/u_draw.h"
#include "util/u_memory.h"
#include "mf_driver.h"

enum {
   CHAINS = 1024,
   KEEP = 240,       /* pictures a draw that no longer comes is kept */
   MOST = 24 << 20,  /* bytes of the GPU's memory for all */
   GROUPS = 64, FEW = 4, /* skinned models: the most groups, and the vertices
                            they must have on average */
   RANGE = 1 << 20   /* vertices between the first and the last */
};

struct mf_stills {
   struct mf_still *chain[CHAINS];
   uint64_t swept;
   uint32_t bytes;
};

/* ---- programs ---- */
struct mf_vprog *
mf_vprog(struct mf_context *c, const struct mf_prog *f, bool placed)
{
   struct mf_vs *vs = c->vs;
   struct mf_vkey key;
   const int nout = vs->draw->info.num_outputs,
             pos = vs->pos;
   memset(&key, 0, sizeof key);
   if (pos < 0 || pos >= nout)
      return NULL;
   key.pos = pos;
   key.placed = placed;
   key.varyings = f->varyings;
   for (unsigned k = 0; k < f->varyings; k++) {
      key.comps[k] = f->var[k].comps;
      for (unsigned x = 0; x < f->var[k].comps; x++) {
         const struct mf_varying *a = &f->all[f->var[k].from[x]];
         const int o = draw_find_shader_output(c->draw, a->name, a->index);
         if (o < 0 || o >= nout)
            return NULL;
         key.from[k][x] = o << 2 | f->var[k].sel[x];
      }
   }
   for (struct mf_vprog *v = vs->progs; v; v = v->next)
      if (!memcmp(&v->key, &key, sizeof key))
         return v;
   struct mf_vprog *v = CALLOC_STRUCT(mf_vprog);
   const struct mf_key like = {.dot = c->screen->dot, .narrow = c->screen->narrow};
   if (!v)
      return NULL;
   v->key = key;
   v->next = vs->progs;
   vs->progs = v;
   v->ok = mf_compile_vertex(vs->tokens, &like, &key, &v->p);
   v->deps = v->ok ? util_bitcount64(v->p.on) : 0;
   if (v->ok && placed && (v->p.addrs || v->p.var[0].comps != 4 ||
                           v->p.all[v->p.var[0].from[0]].index != MF_PLACED)) {
      snprintf(v->p.error, sizeof v->p.error, "an address, or the position is not the first input");
      v->ok = false;
   }
   if (v->ok && !placed && (!v->p.affine || !v->deps || v->deps > MF_DEPS)) {
      snprintf(v->p.error, sizeof v->p.error, "the position is no matrix times %d attributes", MF_DEPS);
      v->ok = false;
   }
   for (unsigned k = 0; v->ok && k < v->p.slots; k++) {
      const struct mf_scalar *const x = v->p.slot[k];
      bool all = x->index < MF_VIEW && x->index < MF_BONE;
      for (unsigned i = 0; i < 4; i++)
         all &= !x[i].imm && x[i].value == 1 && x[i].comp == i && x[i].index == x->index;
      v->whole[k / 32] |= (uint32_t)all << k % 32;
   }
   if (v->ok) {
      v->addr = mf_alloc(c->screen, v->p.n * 16);
      v->ok = v->addr != 0;
   }
   if (v->ok)
      memcpy(c->screen->mem + v->addr, v->p.code, v->p.n * 16);
   if (c->screen->debug || c->screen->verts > 1)
      fprintf(stderr, "pinedra: vertex program%s %s%s: %u instructions, %u registers, %u of inputs\n",
              placed ? " for placed vertices" : "",
              v->ok ? "compiled" : "left to the CPU: ", v->ok ? "" : v->p.error,
              v->p.n, v->p.regs, v->p.varyings);
   /* the record of a vertex: where the position's inputs are in it */
   for (unsigned k = 0, w = 0; v->ok && k < v->p.varyings; k++, w = align(w, 2))
      for (unsigned x = 0; x < v->p.var[k].comps; x++, w++) {
         const unsigned bit = 4 * v->p.all[v->p.var[k].from[x]].index + v->p.var[k].sel[x];
         if (!placed && v->p.on >> bit & 1)
            v->dep[util_bitcount64(v->p.on & ((1ull << bit) - 1))] =
               (struct mf_vdep){bit >> 2, bit & 3, w};
         v->words = w + 1;
      }
   return v;
}
void
mf_vprogs_free(struct mf_context *c, struct mf_vs *vs)
{
   if (vs->progs)
      mf_flush(c);
   for (struct mf_vprog *v = vs->progs, *n; v; v = n) {
      mf_rows_drop(c, v);
      n = v->next;
      mf_free(c->screen, v->addr, v->p.n * 16);
      mf_prog_free(&v->p);
      FREE(v);
   }
   vs->progs = NULL;
}

/* ---- draws that stay the same ---- */
static void
drop(struct mf_context *c, struct mf_still *s)
{
   if (s->va)
      mf_free(c->screen, s->va, s->vbytes);
   if (s->ia)
      mf_free(c->screen, s->ia, s->ibytes);
   c->stills->bytes -= s->vbytes + s->ibytes;
   FREE(s->box);
   FREE(s->group);
   FREE(s);
}
static void
sweep(struct mf_context *c, unsigned keep)
{
   for (unsigned h = 0; h < CHAINS; h++)
      for (struct mf_still **p = &c->stills->chain[h], *s; (s = *p);)
         if (s->picture + keep < c->screen->shown && !(c->open && s->seq == c->seq)) {
            *p = s->next;
            drop(c, s);
         } else
            p = &s->next;
   c->stills->swept = c->screen->shown;
}
void
mf_stills_free(struct mf_context *c)
{
   for (unsigned h = 0; c->stills && h < CHAINS; h++)
      for (struct mf_still *s = c->stills->chain[h], *n; s; s = n) {
         n = s->next;
         drop(c, s);
      }
   FREE(c->stills);
   c->stills = NULL;
}

static float
float_of(uint32_t f) /* mf_f24()'s, exactly */
{
   const uint32_t e = f >> 16 & 127;
   union {
      uint32_t u;
      float f;
   } v = {.u = e ? (f >> 23) << 31 | (e + 64) << 23 | (f & 0xFFFF) << 7 : 0};
   return v.f;
}

struct source {
   struct mf_attr at[16];
   const void *elts;
   unsigned size, limit;
};
/* the triangles' corners as vertex numbers, false if one is beyond the buffers */
static bool
corners(const struct source *f, const struct pipe_draw_info *info,
        const struct pipe_draw_start_count_bias *d, uint32_t *list, unsigned n,
        uint32_t *lo, uint32_t *hi)
{
   uint32_t *o = list;
   const unsigned tris = n / 3;
#define E0(k) (d->start + (k))
#define E1(k) (((const uint8_t *)f->elts)[k] + d->index_bias)
#define E2(k) (((const uint16_t *)f->elts)[k] + d->index_bias)
#define E4(k) (((const uint32_t *)f->elts)[k] + d->index_bias)
   if (!f->size) {
      MF_TRIANGLES(o, info->mode, tris, E0)
   } else if (f->size == 1) {
      MF_TRIANGLES(o, info->mode, tris, E1)
   } else if (f->size == 2) {
      MF_TRIANGLES(o, info->mode, tris, E2)
   } else {
      MF_TRIANGLES(o, info->mode, tris, E4)
   }
   *lo = ~0u;
   *hi = 0;
   for (unsigned k = 0; k < n; k++) {
      *lo = MIN2(*lo, list[k]);
      *hi = MAX2(*hi, list[k]);
   }
   return *hi < f->limit && *hi - *lo < RANGE;
}

/* ---- draws that have to agree in depth ---- */
enum {
   MARKS = 256,
   FORGET = 3600, /* pictures without a GL_EQUAL draw that reads them */
   AGAIN = 240,   /* pictures without a reason for all_cpu() before it ends */
   WROTES = 1 << 14
};
/* pictures, and frames where a test shows none */
static uint64_t
moment(const struct mf_context *c)
{
   return c->screen->verts > 1 ? c->seq : c->screen->shown;
}
/* Until no draw has given a reason for some time: 240 pictures, twice as many each
   time it comes back, as the first picture then can be wrong again */
static void
all_cpu(struct mf_context *c, const char *why)
{
   if (!c->exact) {
      if (c->screen->stats)
         fprintf(stderr, "pinedra: all vertices are the CPU's from picture %llu on: %s\n",
                 (unsigned long long)c->screen->shown, why);
      c->exact_wait = c->exact_wait ? MIN2(2 * c->exact_wait, FORGET)
                                    : c->screen->verts > 1 ? 4 : AGAIN;
   }
   c->exact = true;
   c->exact_at = moment(c);
}
static int
by_place(const void *a, const void *b)
{
   const uint8_t *const x = ((const struct mf_span *)a)->lo, *const y = ((const struct mf_span *)b)->lo;
   return x < y ? -1 : x > y;
}
/* No room for another mark: the neighbours with the least between them become one, a
 * quarter of all. What lies between is the CPU's too then, which is never wrong */
static void
join(struct mf_equal *q)
{
   qsort(q->mark, q->marks, sizeof *q->mark, by_place);
   for (const unsigned end = q->marks - q->marks / 4; q->marks > end;) {
      unsigned at = 0;
      size_t least = SIZE_MAX;
      for (unsigned k = 0; k + 1 < q->marks; k++) {
         const size_t gap = (uintptr_t)q->mark[k + 1].lo - (uintptr_t)q->mark[k].hi;
         if (gap < least) {
            least = gap;
            at = k;
         }
      }
      q->mark[at].hi = q->mark[at + 1].hi;
      q->mark[at].picture = MAX2(q->mark[at].picture, q->mark[at + 1].picture);
      memmove(q->mark + at + 1, q->mark + at + 2, (--q->marks - at - 1) * sizeof *q->mark);
   }
}
/* Read with GL_EQUAL. Marks that overlap become one */
static void
mark(struct mf_context *c, const uint8_t *lo, const uint8_t *hi)
{
   struct mf_equal *q = &c->equal;
   const uint64_t now = c->screen->shown;
   unsigned n = 0;
   if (!q->mark && !(q->mark = MALLOC(MARKS * sizeof *q->mark))) {
      all_cpu(c, "memory");
      return;
   }
   for (unsigned k = 0; k < q->marks; k++)
      if (q->mark[k].lo <= lo && hi <= q->mark[k].hi) {
         q->mark[k].picture = now;
         return;
      }
   for (unsigned k = 0; k < q->marks; k++) {
      const struct mf_span m = q->mark[k];
      if (m.lo < hi && lo < m.hi) {
         lo = MIN2(lo, m.lo);
         hi = MAX2(hi, m.hi);
      } else if (m.picture + FORGET >= now)
         q->mark[n++] = m;
   }
   q->marks = n;
   q->version++;
   if (n == MARKS) {
      join(q);
      mark(c, lo, hi); /* may be between two that are one now */
   } else
      q->mark[q->marks++] = (struct mf_span){lo, hi, now};
}
static bool
marked(const struct mf_context *c, const uint8_t *lo, const uint8_t *hi)
{
   for (unsigned k = 0; k < c->equal.marks; k++)
      if (c->equal.mark[k].lo < hi && lo < c->equal.mark[k].hi)
         return true;
   return false;
}
/* does a GL_EQUAL draw read vertices of this one */
static bool
kept(const struct mf_context *c, const struct mf_still *s)
{
   for (unsigned i = 0; c->equal.marks && i < 16; i++)
      if (s->key.at[i].p && s->key.at[i].stride &&
          marked(c, s->key.at[i].p + (size_t)s->from * s->key.at[i].stride,
                 s->key.at[i].p + (size_t)s->to * s->key.at[i].stride +
                    util_format_get_blocksize(s->key.at[i].f)))
         return true;
   return false;
}
/* the least and the greatest vertex of a draw that mf_direct.c did not take */
static bool
range(const struct pipe_draw_info *info,
      const struct pipe_draw_start_count_bias *d, uint32_t *lowest,
      uint32_t *highest)
{
   const unsigned size = info->index_size;
   uint32_t lo = ~0u, hi = 0;
   if (!size) {
      *lowest = d->start;
      *highest = d->start + d->count - 1;
      return true;
   }
   const uint8_t *e = info->has_user_indices
                         ? info->index.user
                         : mf_resource(info->index.resource)->data;
   if (!e || (!info->has_user_indices &&
              (d->start + (uint64_t)d->count) * size >
                 info->index.resource->width0))
      return false;
   e += (size_t)d->start * size;
   for (unsigned k = 0; k < d->count; k++) {
      const uint32_t v = size == 1   ? e[k]
                         : size == 2 ? ((const uint16_t *)e)[k]
                                     : ((const uint32_t *)e)[k];
      if (info->primitive_restart && v == info->restart_index)
         continue;
      lo = MIN2(lo, v);
      hi = MAX2(hi, v);
   }
   *lowest = lo + d->index_bias;
   *highest = hi + d->index_bias;
   return lo <= hi && (int64_t)lo + d->index_bias >= 0;
}
/* After each draw: the vertices of those that write depth are noted for the
   picture. One with GL_EQUAL marks its own, so that draws which read them are the
   CPU's from now on. If none of this picture's draws has read them, its depth
   comes from other buffers or an earlier picture, and nothing says from which
   draws: then the CPU takes all, until such draws have stayed away */
void
mf_equal_note(struct mf_context *c, const struct mf_still *s,
              const struct pipe_draw_info *info,
              const struct pipe_draw_start_count_bias *d)
{
   struct mf_equal *q = &c->equal;
   const struct pipe_depth_stencil_alpha_state *z = c->zsa;
   if (!c->screen->verts || c->screen->large || !z || !z->depth_enabled || !c->fb.zsbuf)
      return;
   if (c->exact && moment(c) > c->exact_at + c->exact_wait) {
      c->exact = false; /* what GL_EQUAL draws have read since then is marked */
      if (c->screen->stats)
         fprintf(stderr, "pinedra: vertices are the GPU's again from picture %llu on\n",
                 (unsigned long long)c->screen->shown);
   }
   const bool equal = z->depth_func == PIPE_FUNC_EQUAL;
   if (!equal && !z->depth_writemask)
      return;
   uint32_t lo, hi;
   if (s) {
      lo = s->from;
      hi = s->to;
   } else if (c->batch.ranged) {
      lo = c->batch.lowest;
      hi = c->batch.highest;
   } else if (!range(info, d, &lo, &hi)) {
      if (equal)
         all_cpu(c, "a GL_EQUAL draw's indices are not known");
      return;
   }
   if (q->picture != c->screen->shown || q->wrotes + 16 > WROTES) {
      q->picture = c->screen->shown;
      q->wrotes = 0;
   }
   if (q->wrotes + 16 > q->wrote_room) {
      struct mf_span *const w =
         realloc(q->wrote, (2 * q->wrote_room + 256) * sizeof *w);
      if (!w) {
         all_cpu(c, "memory");
         return;
      }
      q->wrote = w;
      q->wrote_room = 2 * q->wrote_room + 256;
   }
   /* the attributes' bytes, those of a buffer of whole vertices as one */
   struct mf_span at[16];
   unsigned n = 0;
   for (unsigned i = 0; i < c->velems->count; i++) {
      const struct pipe_vertex_element *e = &c->velems->v[i];
      const struct pipe_vertex_buffer *b = &c->vb[e->vertex_buffer_index];
      if (e->vertex_buffer_index >= c->vbs || e->instance_divisor || !b->stride)
         continue;
      const uint8_t *p = b->is_user_buffer ? b->buffer.user
                         : b->buffer.resource
                            ? mf_resource(b->buffer.resource)->data
                            : NULL;
      if (!p)
         continue;
      p += b->buffer_offset + e->src_offset;
      struct mf_span x = {p + (size_t)lo * b->stride,
                          p + (size_t)hi * b->stride +
                             util_format_get_blocksize(e->src_format),
                          q->picture};
      for (unsigned k = 0; k < n;)
         if (at[k].lo < x.hi && x.lo < at[k].hi) {
            x.lo = MIN2(x.lo, at[k].lo);
            x.hi = MAX2(x.hi, at[k].hi);
            at[k] = at[--n];
         } else
            k++;
      if (n < 16)
         at[n++] = x;
   }
   if (!equal) {
      memcpy(q->wrote + q->wrotes, at, n * sizeof *at);
      q->wrotes += n;
      return;
   }
   bool found = false;
#define MEETS(K)                                                               \
   for (unsigned j = 0; j < n && !found; j++)                                  \
      if (q->wrote[K].lo < at[j].hi && at[j].lo < q->wrote[K].hi) {            \
         found = true;                                                         \
         q->hint = K;                                                          \
      }
   /* a pass has its draws mostly in the order of the one before */
   for (unsigned k = q->hint; k < MIN2(q->wrotes, q->hint + 8) && !found; k++)
      MEETS(k)
   for (unsigned k = q->wrotes; k-- && !found;)
      MEETS(k)
#undef MEETS
   if (!found) {
      all_cpu(c, "a GL_EQUAL draw reads vertices that no draw of this picture wrote depth with");
      return;
   }
   for (unsigned j = 0; j < n; j++)
      mark(c, at[j].lo, at[j].hi);
}

static int
by_number(const void *a, const void *b)
{
   const uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
   return x < y ? -1 : x > y;
}
/* A skinned model: its vertices sorted by their addresses, which are behind the
   words of each in vert, the attributes they come from behind them. vert is
   then as the GPU takes it */
static bool
group(struct mf_context *c, struct mf_still *s, const struct mf_vprog *v,
      uint32_t **vert, unsigned have, uint16_t *idx, unsigned n)
{
   const unsigned words = align(v->words, 2), addrs = v->p.addrs, wide = words + 2 * addrs;
   uint64_t *order = MALLOC(have * sizeof *order);
   uint16_t *to = MALLOC(have * sizeof *to);
   uint32_t *out = MALLOC(have * words * 4);
   bool ok = order && to && out && (s->group = CALLOC(GROUPS, sizeof *s->group));
   for (unsigned k = 0; ok && k < have; k++) {
      const uint32_t *const w = *vert + k * wide + words;
      order[k] = (uint64_t)(w[0] << 16 | (addrs > 1 ? w[1] : 0)) << 32 | k;
   }
   if (ok)
      qsort(order, have, sizeof *order, by_number);
   struct mf_group *g = NULL;
   for (unsigned k = 0; ok && k < have; k++) {
      const uint32_t *const w = *vert + (uint32_t)order[k] * wide;
      if (!k || order[k] >> 32 != order[k - 1] >> 32) {
         if (s->groups == GROUPS) {
            ok = false;
            break;
         }
         g = &s->group[s->groups++];
         g->first = k;
         for (unsigned a = 0; a < addrs; a++) {
            g->at[a] = w[words + a];
            memcpy(&g->raw[a], &w[words + addrs + a], 4);
         }
         for (unsigned i = 0; i < v->deps; i++) {
            g->lo[i] = INFINITY;
            g->hi[i] = -INFINITY;
         }
      }
      g->n++;
      for (unsigned i = 0; i < v->deps; i++) {
         const float p = float_of(w[v->dep[i].word]);
         g->lo[i] = MIN2(g->lo[i], p);
         g->hi[i] = MAX2(g->hi[i], p);
         ok &= isfinite(p);
      }
      memcpy(out + k * words, w, words * 4);
      to[(uint32_t)order[k]] = k;
   }
   ok &= c->screen->verts > 1 || have >= FEW * s->groups;
   for (unsigned k = 0; ok && k < n; k++)
      idx[k] = to[idx[k]];
   FREE(order);
   FREE(to);
   if (ok) {
      FREE(*vert);
      *vert = out;
   } else
      FREE(out);
   return ok;
}

/* Each vertex once, as the program reads it, the triangles and their boxes */
static bool
build(struct mf_context *c, struct mf_still *s, const struct mf_vprog *v,
      const struct source *f, const struct pipe_draw_info *info,
      const struct pipe_draw_start_count_bias *d)
{
   unsigned tris = mf_triangles(info->mode, d->count), n = 3 * tris;
   const unsigned addrs = v->p.addrs, words = align(v->words, 2) + 2 * addrs;
   unsigned room = 2;
   while (room < 2 * n)
      room *= 2;
   uint32_t lo, hi, *list = MALLOC(n * 4), *map = NULL,
                    *table = CALLOC(room, 4), *vert = MALLOC(MIN2(n, 65535) * words * 4);
   uint16_t *idx = MALLOC(n * 2);
   unsigned have = 0;
   bool ok = list && table && vert && idx && corners(f, info, d, list, n, &lo, &hi) &&
             (map = CALLOC(hi - lo + 1, 4));
   for (unsigned k = 0; ok && k < n; k++) {
      uint32_t *m = &map[list[k] - lo], w[32 + 2 * MF_ADDRS] = {0};
      if (!*m) {
         float a[16][4];
         uint32_t got = 0, h;
         for (unsigned r = 0, j = 0; r < v->p.varyings; r++, j = align(j, 2))
            for (unsigned x = 0; x < v->p.var[r].comps; x++, j++) {
               const unsigned i = v->p.all[v->p.var[r].from[x]].index;
               if (!(got >> i & 1))
                  f->at[i].fetch(a[i], f->at[i].p + (size_t)list[k] * f->at[i].stride, 0, 0);
               got |= 1u << i;
               w[j] = mf_f24(a[i][v->p.var[r].sel[x]]);
            }
         for (unsigned q = 0; q < addrs; q++) { /* as the CPU's shader has them */
            const unsigned i = v->p.addr[q].bit >> 2;
            if (!(got >> i & 1))
               f->at[i].fetch(a[i], f->at[i].p + (size_t)list[k] * f->at[i].stride, 0, 0);
            got |= 1u << i;
            const float raw = a[i][v->p.addr[q].bit & 3],
                        at = floorf(raw * s->key.scale[q] + v->p.addr[q].add);
            ok &= at >= 0 && at < 1024;
            w[words - 2 * addrs + q] = ok ? at : 0;
            memcpy(&w[words - addrs + q], &raw, 4);
         }
         if (!ok)
            break;
         h = _mesa_hash_data(w, words * 4) & (room - 1);
         while (table[h] && memcmp(vert + (table[h] - 1) * words, w, words * 4))
            h = (h + 1) & (room - 1);
         if (!table[h]) {
            if (have == 65535) {
               ok = false;
               break;
            }
            memcpy(vert + have * words, w, words * 4);
            table[h] = ++have;
         }
         *m = table[h];
      }
      idx[k] = *m - 1;
   }
   /* Triangles with a corner twice, which join strips, have no area. The core
      would fetch and set up each only to drop it: in OpenCE's a10 they were
      24,700 of 40,300 in the skinned models. One stays if there is no other */
   /* where each box of MF_BOX triangles begins in the draw's own list, for the
      boxes that are left to the CPU: it draws from the program's indices */
   uint32_t *const begin = ok ? MALLOC((DIV_ROUND_UP(tris, MF_BOX) + 1) * 4) : NULL;
   ok &= begin != NULL;
   if (ok) {
      unsigned to = 0;
      begin[0] = 0;
      for (unsigned k = 0; k < n; k += 3)
         if (idx[k] != idx[k + 1] && idx[k + 1] != idx[k + 2] && idx[k] != idx[k + 2]) {
            if (!(to % (3 * MF_BOX)))
               begin[to / (3 * MF_BOX)] = k / 3;
            memmove(idx + to, idx + k, 6);
            to += 3;
         }
      begin[DIV_ROUND_UP(MAX2(to, 3), 3 * MF_BOX)] = tris; /* the end of the last */
      n = MAX2(to, 3);
      tris = n / 3;
   }
   s->n = have;
   s->tris = tris;
   if (addrs && ok)
      ok = group(c, s, v, &vert, have, idx, n);
   for (unsigned j = 0; ok && j < words - 2 * addrs; j++) {
      s->lo[j] = INFINITY;
      s->hi[j] = -INFINITY;
      for (unsigned k = 0; k < have; k++) {
         const float p = float_of(vert[k * (words - 2 * addrs) + j]);
         s->lo[j] = MIN2(s->lo[j], p);
         s->hi[j] = MAX2(s->hi[j], p);
      }
   }
   s->boxes = addrs ? 1 : DIV_ROUND_UP(tris, MF_BOX);
   s->box = ok ? MALLOC(s->boxes * sizeof *s->box) : NULL;
   ok &= s->box != NULL;
   if (ok && addrs)
      s->box[0] = (struct mf_box){.first = 0, .last = have - 1, .end = begin[DIV_ROUND_UP(tris, MF_BOX)]};
   else if (ok) {
      float all[2][MF_DEPS];
      for (unsigned b = 0; b < s->boxes; b++) {
         struct mf_box *x = &s->box[b];
         x->first = 65535;
         x->last = 0;
         x->begin = begin[b];
         x->end = begin[b + 1];
         for (unsigned k = b * 3 * MF_BOX; k < MIN2(n, (b + 1) * 3 * MF_BOX); k++) {
            const bool new = k == b * 3 * MF_BOX;
            x->first = MIN2(x->first, idx[k]);
            x->last = MAX2(x->last, idx[k]);
            for (unsigned i = 0; i < v->deps; i++) {
               const float p = float_of(vert[idx[k] * words + v->dep[i].word]);
               x->lo[i] = new ? p : MIN2(x->lo[i], p);
               x->hi[i] = new ? p : MAX2(x->hi[i], p);
            }
         }
         for (unsigned i = 0; i < v->deps; i++) {
            all[0][i] = b ? MIN2(all[0][i], x->lo[i]) : x->lo[i];
            all[1][i] = b ? MAX2(all[1][i], x->hi[i]) : x->hi[i];
         }
      }
      /* the boxes in units of the draw's own box: from -1 to 1 */
      for (unsigned i = 0; i < v->deps; i++) {
         const float m = s->mid[i] = .5f * all[0][i] + .5f * all[1][i],
                     h = s->half[i] = .5f * all[1][i] - .5f * all[0][i];
         ok &= isfinite(m) && isfinite(h);
         for (unsigned b = 0; b < s->boxes; b++) {
            s->box[b].lo[i] = h > 0 ? (s->box[b].lo[i] - m) / h : 0;
            s->box[b].hi[i] = h > 0 ? (s->box[b].hi[i] - m) / h : 0;
         }
      }
   }
   if (ok) {
      const unsigned size = (words - 2 * addrs) * 4;
      const uint32_t vb = align(have * size, 64), ib = align(n * 2, 64);
      if (c->stills->bytes + vb + ib > MOST)
         sweep(c, 2);
      ok = c->stills->bytes + vb + ib <= MOST;
      s->va = ok ? mf_alloc(c->screen, vb) : 0;
      s->ia = s->va ? mf_alloc(c->screen, ib) : 0;
      ok = s->ia != 0;
      if (s->va && !ok) {
         mf_free(c->screen, s->va, vb);
         s->va = 0;
      }
      if (ok) {
         memcpy(c->screen->mem + s->va, vert, have * size);
         memcpy(c->screen->mem + s->ia, idx, n * 2);
         s->vbytes = vb;
         s->ibytes = ib;
         c->stills->bytes += vb + ib;
      }
   }
   FREE(list);
   FREE(map);
   FREE(begin);
   FREE(table);
   FREE(vert);
   FREE(idx);
   return ok;
}

/* The newest change of these bytes of a buffer, by pages */
uint32_t
mf_changed(const struct mf_store *m, const uint8_t *p, size_t bytes)
{
   if (!m->pages)
      return p_atomic_read(&m->gen);
   uint32_t gen = m->base;
   const size_t at = p - (const uint8_t *)m - 64;
   for (size_t k = at / MF_PAGE; k < m->pages && k <= (at + bytes - 1) / MF_PAGE; k++) {
      const uint32_t g = p_atomic_read(&m->page[k]);
      if (g && (int32_t)(g - gen) > 0)
         gen = g;
   }
   return gen;
}
/* and of all vertices of a draw */
static uint32_t
newest(const struct mf_still *s, const struct mf_store *const store[16])
{
   uint32_t gen = 0;
   bool any = false;
   for (unsigned i = 0; i < 16; i++) {
      const uint8_t *const p = s->key.at[i].p;
      const size_t stride = s->key.at[i].stride;
      if (!p)
         continue;
      const uint32_t g = mf_changed(store[i], p + s->from * stride,
                                 (s->to - s->from) * stride +
                                    util_format_get_blocksize(s->key.at[i].f));
      if (!any || (int32_t)(g - gen) > 0)
         gen = g;
      any = true;
   }
   return gen;
}

/* The draw's copy in the GPU's memory. NULL: it has none, as its buffers are the
   program's own memory, changed since the last picture or are here for the first
   time, or a GL_EQUAL draw reads its vertices (*left: the draw is the CPU's for
   that) */
struct mf_still *
mf_still(struct mf_context *c, const struct mf_vprog *v,
         const struct pipe_draw_info *info,
         const struct pipe_draw_start_count_bias *d, bool *left)
{
   struct mf_still_key key;
   struct source f = {.size = info->index_size, .limit = ~0u};
   const struct mf_store *store[16];
   uint32_t now[2] = {0};
   const bool test = c->screen->verts > 1;
   if (!c->stills && !(c->stills = CALLOC_STRUCT(mf_stills)))
      return NULL;
   memset(&key, 0, sizeof key);
   uint32_t attrs = 0;
   for (unsigned r = 0; r < v->p.varyings; r++) {
      key.comps[r] = v->p.var[r].comps;
      for (unsigned x = 0; x < v->p.var[r].comps; x++) {
         const unsigned i = v->p.all[v->p.var[r].from[x]].index;
         key.from[r][x] = i << 2 | v->p.var[r].sel[x];
         attrs |= 1u << i;
      }
   }
   for (unsigned a = 0; a < v->p.addrs; a++) /* not in the record */
      attrs |= 1u << (v->p.addr[a].bit >> 2);
   u_foreach_bit (i, attrs) {
      if (i >= c->velems->count)
         return NULL;
      const struct pipe_vertex_element *e = &c->velems->v[i];
      const struct pipe_vertex_buffer *b = &c->vb[e->vertex_buffer_index];
      if (e->vertex_buffer_index >= c->vbs || e->instance_divisor ||
          b->is_user_buffer || !b->buffer.resource)
         return NULL;
      const struct mf_resource *m = mf_resource(b->buffer.resource);
      const unsigned from = b->buffer_offset + e->src_offset,
                     bytes = util_format_get_blocksize(e->src_format),
                     size = m->base.width0;
      if (!m->data || m->store->persistent || from > size || bytes > size - from)
         return NULL;
      if (b->stride)
         f.limit = MIN2(f.limit, (size - from - bytes) / b->stride + 1);
      store[i] = m->store;
      f.at[i] = (struct mf_attr){m->data + from, b->stride, e->src_format,
                                 util_format_fetch_rgba_func(e->src_format)};
      if (!f.at[i].fetch)
         return NULL;
      key.at[i].p = f.at[i].p;
      key.at[i].stride = b->stride;
      key.at[i].f = e->src_format;
   }
   if (info->index_size) {
      const struct mf_resource *m =
         info->has_user_indices ? NULL : mf_resource(info->index.resource);
      if (!m || !m->data || m->store->persistent ||
          (uint64_t)(d->start + (uint64_t)d->count) * info->index_size >
             m->base.width0)
         return NULL;
      f.elts = key.elts = m->data + d->start * info->index_size;
      now[0] = mf_changed(m->store, f.elts, (size_t)d->count * info->index_size);
      key.bias = d->index_bias;
   } else
      key.start = d->start;
   for (unsigned a = 0; a < v->p.addrs; a++) {
      const unsigned at = v->p.addr[a].scale;
      key.scale[a] = v->p.addr[a].mul *
                     (at == 0xFFFF ? 1 : at < c->cb[0].size / 4 ? c->cb[0].data[at] : 0);
      key.add[a] = v->p.addr[a].add;
      key.bit[a] = v->p.addr[a].bit;
   }
   key.on = v->p.on;
   key.count = d->count;
   key.mode = info->mode;
   key.size = info->index_size;

   if (c->screen->shown > c->stills->swept + 60)
      sweep(c, KEEP);
   struct mf_still **chain =
      &c->stills->chain[_mesa_hash_data(&key, sizeof key) % CHAINS];
   struct mf_still *s = *chain;
   while (s && memcmp(&s->key, &key, sizeof key))
      s = s->next;
   if (s && s->ranged)
      now[1] = newest(s, store);
   if (!s || now[0] != s->gen[0] || (s->ranged && now[1] != s->gen[1])) {
      struct mf_still *const n = CALLOC_STRUCT(mf_still);
      if (!n)
         return NULL;
      if (s && now[0] == s->gen[0] && !s->no) { /* the same indices */
         n->ranged = true;
         n->from = s->from;
         n->to = s->to;
         n->marks = c->equal.version - 1;
      }
      if (s) { /* the frame that is open may read it: for sweep() */
         s->key.count = 0;
         s->picture = 0;
      }
      s = n;
      s->key = key;
      s->gen[0] = now[0];
      s->gen[1] = now[1];
      s->next = *chain;
      *chain = s;
      s->since = c->screen->shown;
      s->born = p_atomic_read(&c->screen->gens);
   }
   s->picture = c->screen->shown;
   if (s->no || (!test && s->picture < s->since + 2))
      return NULL;
   if (!s->ranged) {
      s->no = !range(info, d, &s->from, &s->to);
      s->ranged = true;
      s->marks = c->equal.version - 1;
      if (s->no)
         return NULL;
      s->gen[1] = newest(s, store);
      if (!test && (int32_t)(s->gen[1] - s->born) > 0) { /* changed since */
         s->since = s->picture;
         return NULL;
      }
   }
   if (s->marks != c->equal.version) {
      s->marks = c->equal.version;
      s->kept = kept(c, s);
   }
   *left = s->kept;
   if (s->kept)
      return NULL;
   if (!s->va) {
      s->no = !build(c, s, v, &f, info, d);
      c->gv.built++;
   }
   return s->va ? s : NULL;
}

/* What the varyings of f can be at the draw's vertices. A component that is a
   matrix times inputs plus a constant goes from its value in the middle of the
   inputs' ranges as far as the sum of its slopes, as in mf_still_ways() */
void
mf_still_reach(struct mf_context *c, const struct mf_still *s,
               const struct mf_vprog *v, const struct mf_prog *f,
               struct mf_reach *o)
{
   PIPE_ALIGN_VAR(16) float out[16 * PIPE_MAX_SHADER_OUTPUTS];
   struct {
      unsigned bit;
      float mid, half;
   } in[32];
   unsigned n = 0;
   uint64_t need = 0;
   float at[8][4], far[8][4];
   for (unsigned k = 0; k < 8; k++)
      for (unsigned x = 0; x < 4; x++) {
         o->lo[k][x] = -INFINITY;
         o->hi[k][x] = INFINITY;
         far[k][x] = 0;
         if (k < f->varyings && x < f->var[k].comps && v->p.from[k][x] != ~0ull)
            need |= v->p.from[k][x];
      }
   for (unsigned r = 0, w = 0; r < v->p.varyings; r++, w = align(w, 2))
      for (unsigned x = 0; x < v->p.var[r].comps; x++, w++) {
         const unsigned bit = 4 * v->p.all[v->p.var[r].from[x]].index + v->p.var[r].sel[x];
         if (need >> bit & 1) {
            in[n].bit = bit;
            in[n].mid = .5f * s->lo[w] + .5f * s->hi[w];
            in[n++].half = .5f * s->hi[w] - .5f * s->lo[w];
            need &= ~(1ull << bit);
         }
      }
   if (need) /* an input that is not in the record */
      return;
   float *const a = mf_vs_places(c->vs, false, 0);
   for (unsigned q = 0; q < v->p.addrs; q++) /* nothing here depends on them */
      for (unsigned l = 0; l < 4; l++)
         a[16 * (v->p.addr[q].bit >> 2) + 4 * (v->p.addr[q].bit & 3) + l] = s->group[0].raw[q];
   for (unsigned p = 0; p <= n; p += 4) {
      for (unsigned l = 0; l < 4; l++)
         for (unsigned i = 0; i < n; i++)
            a[16 * (in[i].bit >> 2) + 4 * (in[i].bit & 3) + l] =
               in[i].mid + (p + l == i + 1 ? in[i].half : 0);
      mf_vs_four(c->vs, false, 0, c->cb[0].data, c->cb[0].size, out);
      for (unsigned l = 0; l < 4 && p + l <= n; l++)
         for (unsigned k = 0; k < f->varyings; k++)
            for (unsigned x = 0; x < f->var[k].comps; x++) {
               const uint64_t on = v->p.from[k][x];
               const float y = out[4 * v->key.from[k][x] + l];
               if (on == ~0ull)
                  continue;
               if (!(p + l))
                  at[k][x] = y;
               else if (on >> in[p + l - 1].bit & 1)
                  far[k][x] += fabsf(y - at[k][x]);
            }
   }
   for (unsigned k = 0; k < f->varyings; k++)
      for (unsigned x = 0; x < f->var[k].comps; x++)
         if (v->p.from[k][x] != ~0ull) {
            const unsigned j = f->var[k].from[x], y = f->var[k].sel[x];
            o->lo[j][y] = at[k][x] - far[k][x];
            o->hi[j][y] = at[k][x] + far[k][x];
         }
}

/* How far a clip position is inside each plane: the first *clips are the GPU's,
   which it cannot cross, the others the sides of the viewport */
static unsigned
planes_of(const struct mf_context *c, float plane[12][4], unsigned *clips)
{
   const struct pipe_rasterizer_state *r = &c->rast->draw;
   const float gx = mf_direct_guard(c, 0), gy = mf_direct_guard(c, 1);
   unsigned n = 0;
#define PLANE(X, Y, Z, W) memcpy(plane[n++], (const float[4]){X, Y, Z, W}, 16)
   PLANE(-gx, 0, 0, 1);
   PLANE(gx, 0, 0, 1);
   PLANE(0, -gy, 0, 1);
   PLANE(0, gy, 0, 1);
   PLANE(0, 0, 1, r->clip_halfz ? 0 : 1);
   PLANE(0, 0, -1, 1);
   for (unsigned k = 0; k < 2; k++)
      if (r->clip_plane_enable >> k & 1) {
         const float *u = c->clip.ucp[k];
         PLANE(u[0], u[1], u[2], u[3]);
      }
   *clips = n;
   PLANE(-1, 0, 0, 1);
   PLANE(1, 0, 0, 1);
   PLANE(0, -1, 0, 1);
   PLANE(0, 1, 0, 1);
#undef PLANE
   return n;
}
/* does a program with mf_prog.guard give one of these its point behind the eye */
static bool
lost(const struct mf_context *c, const struct mf_vprog *v, const float (*clip)[4], unsigned n)
{
   bool o = v->p.guard && c->rast->draw.clip_plane_enable;
   for (unsigned i = 0; v->p.guard && i < n; i++)
      o |= clip[i][0] == 0 && clip[i][1] == 0 && clip[i][3] < 0;
   return o;
}

/* Are the points from clip[0] as far as the sum of its distances to the others
   surely inside all planes, and clip[0] in the viewport? Most groups of a model
   on the screen are, and this takes far less than each plane's distances. The
   bounds are wider than those and so is the margin: never yes where they say no */
static bool
within(const struct mf_context *c, const float (*clip)[4], unsigned n)
{
   const struct pipe_rasterizer_state *r = &c->rast->draw;
   float far[4] = {0}, deep = 0;
   const float back = clip[0][3] - clip[0][2]; /* small: z is close to w */
   for (unsigned i = 1; i < n; i++) {
      for (int x = 0; x < 4; x++)
         far[x] += fabsf(clip[i][x] - clip[0][x]);
      deep += fabsf(clip[i][3] - clip[i][2] - back);
   }
   const float w = clip[0][3], x = fabsf(clip[0][0]), y = fabsf(clip[0][1]), z = clip[0][2],
               least = w - far[3], most = w + far[3], tiny = (most + fabsf(z) + far[2]) * (1 / 2048.f);
   if (r->clip_plane_enable || !(x <= w && y <= w))
      return false;
   const float a = mf_direct_guard(c, 0) * (x + far[0]), b = mf_direct_guard(c, 1) * (y + far[1]);
#define CLEAR(D) (least - (D) > (most + (D)) * (1 / 2048.f))
   return CLEAR(a) && CLEAR(b) && back - deep > (fabsf(back) + deep) * (1 / 2048.f) &&
          (r->clip_halfz ? 0 : least) + z - far[2] > tiny;
#undef CLEAR
}

/* Where a skinned model is, as a whole: MF_OUT if all its groups are beyond the
   same plane, so that no triangle comes back, MF_IN if they are all inside all.
   With its addresses given the position is of degree 1 in each component it
   takes, so the least and the most of a plane's distance are in corners of a
   group's box: for each corner of the weights a matrix times the rest */
static unsigned
where(struct mf_context *c, const struct mf_still *s, const struct mf_vprog *v)
{
   PIPE_ALIGN_VAR(16) float out[16 * PIPE_MAX_SHADER_OUTPUTS];
   float plane[12][4];
   unsigned clips, beyond = ~0u;
   const unsigned planes = planes_of(c, plane, &clips);
   uint32_t reads;
   const bool lean = mf_vs_lean(c->vs, &reads);
   float *const in = mf_vs_places(c->vs, lean, 0);
   bool inside = true;
   for (unsigned k = 0; k < s->groups; k++) {
      const struct mf_group *const g = &s->group[k];
      unsigned rest[MF_DEPS], weight[MF_DEPS], nr = 0, nw = 0, all = ~0u;
      for (unsigned a = 0; a < v->p.addrs; a++)
         for (unsigned l = 0; l < 4; l++)
            in[16 * (v->p.addr[a].bit >> 2) + 4 * (v->p.addr[a].bit & 3) + l] = g->raw[a];
      for (unsigned i = 0; i < v->deps; i++) {
         float *const x = &in[16 * v->dep[i].attr + 4 * v->dep[i].comp];
         if (!(g->lo[i] < g->hi[i]))
            x[0] = x[1] = x[2] = x[3] = g->lo[i];
         else if (v->p.weigh >> (4 * v->dep[i].attr + v->dep[i].comp) & 1)
            weight[nw++] = i;
         else
            rest[nr++] = i;
      }
      if (nw > 2)
         return MF_ACROSS;
      for (unsigned e = 0; e < 1u << nw; e++) {
         float clip[MF_DEPS + 1][4];
         for (unsigned j = 0; j < nw; j++) {
            const unsigned i = weight[j];
            float *const x = &in[16 * v->dep[i].attr + 4 * v->dep[i].comp];
            x[0] = x[1] = x[2] = x[3] = e >> j & 1 ? g->hi[i] : g->lo[i];
         }
         for (unsigned p = 0; p <= nr; p += 4) {
            for (unsigned j = 0; j < nr; j++) {
               const unsigned i = rest[j];
               for (unsigned l = 0; l < 4; l++)
                  in[16 * v->dep[i].attr + 4 * v->dep[i].comp + l] =
                     p + l == j + 1 ? g->hi[i] : .5f * g->lo[i] + .5f * g->hi[i];
            }
            mf_vs_four(c->vs, lean, 0, c->cb[0].data, c->cb[0].size, out);
            for (unsigned l = 0; l < 4 && p + l <= nr; l++)
               for (int x = 0; x < 4; x++)
                  clip[p + l][x] = out[16 * v->key.pos + 4 * x + l];
         }
         if (lost(c, v, clip, nr + 1))
            return MF_ACROSS;
         if (within(c, clip, nr + 1)) {
            all = 0;
            continue;
         }
         for (unsigned p = 0; p < planes; p++) {
            float base = 0, far = 0;
            for (unsigned i = 0; i <= nr; i++) {
               float f = 0;
               for (int x = 0; x < 4; x++)
                  f += clip[i][x] * plane[p][x];
               if (!i)
                  base = f;
               else
                  far += fabsf(f - base);
            }
            const float margin = (fabsf(base) + far) * (1 / 4096.f);
            if (!(base + far < -margin))
               all &= ~(1u << p);
            if (p < clips && !(base - far > margin)) /* or not a number */
               inside = false;
         }
      }
      beyond &= all;
      if (!inside && !beyond)
         return MF_ACROSS;
   }
   return beyond & ((1u << planes) - 1) ? MF_OUT : inside ? MF_IN : MF_ACROSS;
}

/* Where each box is, into way: MF_OUT beyond a plane or a side of the viewport,
   MF_IN inside all planes, else MF_ACROSS. The sides are no planes to clip at:
   the GPU's guard band is wider, and what is between them is drawn as it is.
   Gives a bit for each that there is.
   The clip position is a matrix times the inputs plus a constant, so how far a
   point is inside a plane is too: from the middle of the draw's box and one
   point for each input come its slopes, and from them the least and the most in
   each box. The margin is for the GPU's 17 bits */
unsigned
mf_still_ways(struct mf_context *c, const struct mf_still *s,
              const struct mf_vprog *v, uint8_t *way)
{
   PIPE_ALIGN_VAR(16) float out[16 * PIPE_MAX_SHADER_OUTPUTS];
   float clip[MF_DEPS + 1][4], base[12], slope[12][MF_DEPS], plane[12][4];
   uint32_t reads;
   const bool lean = mf_vs_lean(c->vs, &reads);
   float *const in = mf_vs_places(c->vs, lean, 0);
   unsigned clips, kinds = 0;
   const unsigned planes = planes_of(c, plane, &clips);
   if (s->groups)
      return 1 << (way[0] = where(c, s, v));
   for (unsigned p = 0; p <= v->deps; p += 4) {
      for (unsigned l = 0; l < 4; l++)
         for (unsigned i = 0; i < v->deps; i++)
            in[16 * v->dep[i].attr + 4 * v->dep[i].comp + l] =
               s->mid[i] + (p + l == i + 1 ? s->half[i] : 0);
      mf_vs_four(c->vs, lean, 0, c->cb[0].data, c->cb[0].size, out);
      for (unsigned l = 0; l < 4 && p + l <= v->deps; l++)
         for (int x = 0; x < 4; x++)
            clip[p + l][x] = out[16 * v->key.pos + 4 * x + l];
   }
   /* Where w is 0 the program gives a point behind the eye instead (mf_prog.guard).
      That is out of what any of the planes keeps, and inside them all w is more
      than 0, so the boxes hold. But the slopes do not if a point here has it */
   if (lost(c, v, clip, v->deps + 1)) {
      memset(way, MF_ACROSS, s->boxes);
      return 1 << MF_ACROSS;
   }
   for (unsigned p = 0; p < planes; p++)
      for (unsigned i = 0; i <= v->deps; i++) {
         const float *const q = clip[i], *const e = plane[p],
                     f = q[0] * e[0] + q[1] * e[1] + q[2] * e[2] + q[3] * e[3];
         if (!i)
            base[p] = f;
         else
            slope[p][i - 1] = f - base[p];
      }
   for (unsigned b = 0; b < s->boxes; b++) {
      const struct mf_box *x = &s->box[b];
      unsigned w = MF_IN;
      for (unsigned p = 0; p < planes; p++) {
         float lo = base[p], hi = base[p], size = fabsf(base[p]);
         for (unsigned i = 0; i < v->deps; i++) {
            const float g = slope[p][i], l = g * x->lo[i], h = g * x->hi[i];
            lo += MIN2(l, h);
            hi += MAX2(l, h);
            size += fabsf(g);
         }
         size *= 1 / 16384.f;
         if (hi < -size) {
            w = MF_OUT;
            break;
         }
         if (p < clips && !(lo > size)) /* or not a number */
            w = MF_ACROSS;
      }
      way[b] = w;
      kinds |= 1 << w;
   }
   return kinds;
}
