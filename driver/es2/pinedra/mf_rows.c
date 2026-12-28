/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* Vertices that stay the same while the indices are new in every picture, as a
 * level's are: their attributes as a vertex program of the GPU reads them (mf_verts.c
 * keeps whole draws, which such indices make new each time). A table for each program
 * and place in the buffers, made for 64 vertices at a time when one of them is drawn.
 * It is in the ARM's memory: placed() in mf_context.c copies from it what a pass needs,
 * behind the position. */
#include <stdlib.h>
#include "util/format/u_format.h"
#include "util/u_memory.h"
#include "mf_driver.h"

enum { TABLES = 64, MOST = 16 << 20 };

struct attrs { /* without gaps: compared as bytes */
   struct {
      const uint8_t *p;
      uint32_t stride, f;
   } at[16];
};
struct table {
   struct mf_rows o;
   const struct mf_vprog *v; /* NULL: free */
   struct attrs a;
   uint32_t gen, limit;
   uint64_t since, used; /* the frames since which it is unchanged, that took it last */
   unsigned chunks;
};
struct mf_tables {
   struct table t[TABLES];
   size_t bytes;
};

static void
drop(struct mf_tables *s, struct table *t)
{
   for (unsigned k = 0; k < t->chunks; k++)
      if (t->o.chunk[k]) {
         FREE(t->o.chunk[k]);
         t->o.chunk[k] = NULL;
         s->bytes -= MF_ROWS * t->o.words * 4;
      }
}
static void
empty(struct mf_tables *s, struct table *t)
{
   drop(s, t);
   FREE(t->o.chunk);
   memset(t, 0, sizeof *t);
}
void
mf_rows_drop(struct mf_context *c, const struct mf_vprog *v)
{
   for (unsigned k = 0; c->tables && k < TABLES; k++)
      if (c->tables->t[k].v && (!v || c->tables->t[k].v == v))
         empty(c->tables, &c->tables->t[k]);
   if (!v) {
      FREE(c->tables);
      c->tables = NULL;
   }
}

/* For the vertices from lowest to highest. NULL: not to be had, as they are the
 * program's own memory or changed lately */
struct mf_rows *
mf_rows(struct mf_context *c, const struct mf_vprog *v, uint32_t lowest, uint32_t highest)
{
   struct attrs a;
   uint32_t gen = 0, limit = ~0u, attrs = 0;
   bool any = false;
   memset(&a, 0, sizeof a);
   for (unsigned r = 1; r < v->p.varyings; r++) /* 0 is the position */
      for (unsigned x = 0; x < v->p.var[r].comps; x++)
         attrs |= 1u << v->p.all[v->p.var[r].from[x]].index;
   u_foreach_bit (i, attrs) {
      if (i >= c->velems->count || i >= 16)
         return NULL;
      const struct pipe_vertex_element *e = &c->velems->v[i];
      const struct pipe_vertex_buffer *b = &c->vb[e->vertex_buffer_index];
      if (e->vertex_buffer_index >= c->vbs || e->instance_divisor || b->is_user_buffer ||
          !b->buffer.resource)
         return NULL;
      const struct mf_resource *m = mf_resource(b->buffer.resource);
      const unsigned from = b->buffer_offset + e->src_offset,
                     bytes = util_format_get_blocksize(e->src_format), size = m->base.width0;
      if (!m->data || !m->store || m->store->persistent || from > size ||
          bytes > size - from || !util_format_fetch_rgba_func(e->src_format))
         return NULL;
      if (b->stride)
         limit = MIN2(limit, (size - from - bytes) / b->stride + 1);
      a.at[i].p = m->data + from;
      a.at[i].stride = b->stride;
      a.at[i].f = e->src_format;
      if (highest >= limit)
         return NULL;
      const uint32_t g = mf_changed(m->store, a.at[i].p + (size_t)lowest * b->stride,
                                    (size_t)(highest - lowest) * b->stride + bytes);
      if (!any || (int32_t)(g - gen) > 0)
         gen = g;
      any = true;
   }
   if (!any || (!c->tables && !(c->tables = CALLOC_STRUCT(mf_tables))))
      return NULL;
   struct mf_tables *const s = c->tables;
   struct table *t = NULL, *old = &s->t[0];
   for (unsigned k = 0; k < TABLES && !t; k++) {
      struct table *const q = &s->t[k];
      if (q->v == v && !memcmp(&q->a, &a, sizeof a))
         t = q;
      else if (q->used < old->used)
         old = q;
   }
   if (!t || t->limit != limit) {
      t = t ? t : old;
      empty(s, t);
      t->v = v;
      t->a = a;
      t->gen = gen;
      t->limit = limit;
      t->since = c->seq;
      t->o.words = align(v->words, 2) - 4;
   }
   t->used = c->seq;
   if ((int32_t)(gen - t->gen) > 0) {
      drop(s, t);
      t->gen = gen;
      t->since = c->seq;
   }
   /* a change says so before its bytes are there */
   if (c->seq <= t->since + 2)
      return NULL;
   if (highest / MF_ROWS >= t->chunks) {
      const unsigned n = highest / MF_ROWS + 1 + highest / MF_ROWS / 2;
      uint32_t **const p = realloc(t->o.chunk, n * sizeof *p);
      if (!p)
         return NULL;
      memset(p + t->chunks, 0, (n - t->chunks) * sizeof *p);
      t->o.chunk = p;
      t->chunks = n;
   }
   if (s->bytes > MOST)
      for (unsigned k = 0; k < TABLES; k++)
         if (s->t[k].v)
            drop(s, &s->t[k]);
   return &t->o;
}

/* 64 vertices of it. false: no memory */
bool
mf_rows_make(struct mf_context *c, struct mf_rows *o, unsigned chunk)
{
   struct table *const t = (struct table *)o;
   const struct mf_vprog *const v = t->v;
   const uint32_t from = chunk * MF_ROWS, n = MIN2(MF_ROWS, t->limit - from);
   uint32_t *const w = CALLOC(MF_ROWS * o->words, 4);
   if (!w)
      return false;
   for (unsigned r = 1, j = 0; r < v->p.varyings; r++, j = align(j, 2))
      for (unsigned x = 0; x < v->p.var[r].comps; x++, j++) {
         const unsigned i = v->p.all[v->p.var[r].from[x]].index;
         const util_format_fetch_rgba_func_ptr fetch = util_format_fetch_rgba_func(t->a.at[i].f);
         for (uint32_t k = 0; k < n; k++) {
            float f[4];
            fetch(f, t->a.at[i].p + (size_t)(from + k) * t->a.at[i].stride, 0, 0);
            w[k * o->words + j] = mf_f24(f[v->p.var[r].sel[x]]);
         }
      }
   o->chunk[chunk] = w;
   c->tables->bytes += MF_ROWS * o->words * 4;
   return true;
}
