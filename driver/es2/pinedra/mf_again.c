/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* Several passes over the same triangles with GL_EQUAL: the first, which writes the
 * depth, leaves its positions and the triangles that reach a pixel, and the others
 * take them. They then run their program only for those triangles' vertices, which
 * are kept without gaps. A pass takes them only if everything its positions and the
 * choice of triangles come from is the same: the instructions of the position, their
 * constants, attributes and indices, and the viewport, clipping and culling. */
#include <stdio.h>
#include <stdlib.h>
#include "draw/draw_vs.h"
#include "tgsi/tgsi_info.h"
#include "tgsi/tgsi_parse.h"
#include "tgsi/tgsi_scan.h"
#include "tgsi/tgsi_util.h"
#include "util/simple_mtx.h"
#include "util/u_math.h"
#include "util/u_memory.h"
#include "mf_driver.h"

enum {
   CONSTS = 16, INPUTS = 4, TEMPS = 64,
   KEPT = 256,  /* draws */
   WANTED = 64, /* buffers whose positions GL_EQUAL draws read */
   LONG = 600   /* frames until one of those is forgotten */
};

/* ---- the instructions of a position ---- */
/* In a form that does not depend on the rest of the program: temporaries, inputs and
 * constants numbered as they come, immediates by value. Of both only the components that
 * are read count: the compiler fills the others with what other parts need. Each form is there once, so
 * that two programs have the same one if the pointers are the same. They stay */
struct mf_place {
   struct mf_place *next;
   unsigned n;
   uint32_t w[];
};
static simple_mtx_t lock = _SIMPLE_MTX_INITIALIZER_NP;
static struct mf_place *places;

struct form {
   uint32_t w[512];
   unsigned n;
   int temp[TEMPS];
   unsigned temps;
   bool ok;
};
static void
put(struct form *f, uint32_t w)
{
   if (f->n < ARRAY_SIZE(f->w))
      f->w[f->n++] = w;
   else
      f->ok = false;
}
static unsigned
number(unsigned *list, unsigned *n, unsigned most, unsigned x, bool *ok)
{
   for (unsigned k = 0; k < *n; k++)
      if (list[k] == x)
         return k;
   if (*n == most) {
      *ok = false;
      return 0;
   }
   list[*n] = x;
   return (*n)++;
}
static unsigned
temp(struct form *f, int index)
{
   if (index < 0 || index >= TEMPS) {
      f->ok = false;
      return 0;
   }
   if (f->temp[index] < 0)
      f->temp[index] = f->temps++;
   return f->temp[index];
}
void
mf_vs_place(struct mf_vs *v)
{
   const struct tgsi_shader_info *const s = &v->draw->info;
   struct tgsi_full_instruction *l = MALLOC(s->num_instructions * sizeof *l);
   struct form *f = CALLOC_STRUCT(form);
   uint32_t (*imm)[4] = CALLOC(s->immediate_count + 1, sizeof *imm);
   uint8_t *live = CALLOC(s->num_instructions + 1, 1), need[TEMPS] = {0}, out = 15;
   unsigned n = 0, ni = 0;
   int pos = -1;
   struct tgsi_parse_context p;
   v->place = NULL;
   for (unsigned k = 0; k < s->num_outputs; k++)
      if (s->output_semantic_name[k] == TGSI_SEMANTIC_POSITION && !s->output_semantic_index[k])
         pos = k;
   if (!l || !f || !imm || !live || pos < 0 || s->opcode_count[TGSI_OPCODE_IF] ||
       s->opcode_count[TGSI_OPCODE_UIF] || s->opcode_count[TGSI_OPCODE_BGNLOOP] ||
       s->opcode_count[TGSI_OPCODE_CAL] || s->file_count[TGSI_FILE_SYSTEM_VALUE])
      goto end;
   tgsi_parse_init(&p, v->tokens);
   while (!tgsi_parse_end_of_tokens(&p)) {
      tgsi_parse_token(&p);
      if (p.FullToken.Token.Type == TGSI_TOKEN_TYPE_INSTRUCTION && n < s->num_instructions)
         l[n++] = p.FullToken.FullInstruction;
      else if (p.FullToken.Token.Type == TGSI_TOKEN_TYPE_IMMEDIATE && ni < s->immediate_count) {
         for (unsigned k = 0; k < p.FullToken.FullImmediate.Immediate.NrTokens - 1u && k < 4; k++)
            imm[ni][k] = p.FullToken.FullImmediate.u[k].Uint;
         ni++;
      }
   }
   tgsi_parse_free(&p);
   f->ok = true;
   for (unsigned k = 0; k < TEMPS; k++)
      f->temp[k] = -1;
   for (int i = n - 1; i >= 0 && f->ok; i--) {
      const struct tgsi_full_instruction *q = &l[i];
      const struct tgsi_dst_register *d = &q->Dst[0].Register;
      if (!q->Instruction.NumDstRegs)
         continue;
      uint8_t *const w = d->File == TGSI_FILE_OUTPUT && (int)d->Index == pos ? &out
                         : d->File == TGSI_FILE_TEMPORARY && d->Index < TEMPS ? &need[d->Index]
                                                                              : NULL;
      if (q->Instruction.NumDstRegs > 1 || d->Indirect ||
          (!w && d->File == TGSI_FILE_TEMPORARY))
         f->ok = false;
      if (!w || !(*w & d->WriteMask))
         continue;
      *w &= ~d->WriteMask;
      live[i] = 1;
      for (int k = 0; k < q->Instruction.NumSrcRegs; k++) {
         const struct tgsi_src_register *r = &q->Src[k].Register;
         if (r->Indirect || (r->Dimension && (q->Src[k].Dimension.Indirect || q->Src[k].Dimension.Index)))
            f->ok = false;
         else if (r->File == TGSI_FILE_TEMPORARY && r->Index < TEMPS)
            need[r->Index] |= tgsi_util_get_inst_usage_mask(q, k);
         else if (r->File != TGSI_FILE_INPUT && r->File != TGSI_FILE_CONSTANT &&
                  r->File != TGSI_FILE_IMMEDIATE)
            f->ok = false;
      }
   }
   f->ok &= !out;
   v->place_consts = v->place_inputs = 0;
   memset(v->place_reads, 0, sizeof v->place_reads);
   for (unsigned i = 0; i < n && f->ok; i++) {
      if (!live[i])
         continue;
      const struct tgsi_full_instruction *q = &l[i];
      const struct tgsi_dst_register *d = &q->Dst[0].Register;
      /* the sources before the result, which may be the same register */
      put(f, q->Instruction.Opcode | q->Instruction.Saturate << 8 | q->Instruction.Precise << 9 |
                q->Instruction.NumSrcRegs << 10 | q->Instruction.Texture << 14);
      for (int k = 0; k < q->Instruction.NumSrcRegs; k++) {
         const struct tgsi_src_register *r = &q->Src[k].Register;
         const unsigned reads = tgsi_util_get_inst_usage_mask(q, k);
         unsigned at = 0;
         if (r->File == TGSI_FILE_TEMPORARY)
            at = temp(f, r->Index);
         else if (r->File == TGSI_FILE_INPUT)
            at = number(v->place_input, &v->place_inputs, INPUTS, r->Index, &f->ok);
         else if (r->File == TGSI_FILE_CONSTANT) {
            at = number(v->place_const, &v->place_consts, CONSTS, r->Index, &f->ok);
            v->place_reads[at] |= reads;
         }
         else if (r->Index < 0 || (unsigned)r->Index >= ni)
            f->ok = false;
         put(f, r->File | at << 4 | r->SwizzleX << 16 | r->SwizzleY << 18 | r->SwizzleZ << 20 |
                   r->SwizzleW << 22 | r->Absolute << 24 | r->Negate << 25);
         for (unsigned x = 0; f->ok && r->File == TGSI_FILE_IMMEDIATE && x < 4; x++)
            put(f, reads >> x & 1 ? imm[r->Index][x] : 0);
      }
      put(f, d->File == TGSI_FILE_OUTPUT ? d->WriteMask : 16 | d->WriteMask | temp(f, d->Index) << 8);
   }
   if (f->ok) {
      simple_mtx_lock(&lock);
      struct mf_place *e = places;
      while (e && (e->n != f->n || memcmp(e->w, f->w, f->n * 4)))
         e = e->next;
      if (!e && (e = MALLOC(sizeof *e + f->n * 4))) {
         e->n = f->n;
         memcpy(e->w, f->w, f->n * 4);
         e->next = places;
         places = e;
      }
      simple_mtx_unlock(&lock);
      v->place = e;
   }
end:
   FREE(l);
   FREE(f);
   FREE(imm);
   FREE(live);
}

/* ---- the draws ---- */
struct key { /* without gaps: compared as bytes */
   const struct mf_place *place;
   const uint8_t *elts;
   struct {
      const uint8_t *p;
      uint32_t stride, f, gen, pad;
   } at[INPUTS];
   uint32_t elts_gen, count, size, bias, mode, state;
   float consts[CONSTS][4], scale[4], translate[4], ucp[2][4];
};
struct kept {
   struct key key;
   bool there, clipped;
   unsigned n, tris;
   uint32_t lowest, highest;
   unsigned vroom, troom;
   uint32_t *use;
   float *win; /* of four vertices the batch's first 16 floats */
   int32_t (*xy)[2];
   uint8_t *mask;
   uint16_t *t;
   bool coarse;
   struct mf_ready ready;
};
struct mf_again {
   struct kept kept[KEPT];
   uint32_t tag[KEPT]; /* tag_of() their keys: most are not looked at further */
   unsigned next;
   struct {
      const struct mf_store *p;
      uint64_t seq, born;
      bool coarse; /* in this picture the positions from it are rounded */
   } want[WANTED];
   uint64_t off, off_to; /* frames: no rounded ones between them */
   struct key key; /* the draw's, if keep */
   bool keep;
   uint16_t *number;
   unsigned number_room;
};

static uint32_t
tag_of(const struct key *k)
{
   return (uint32_t)(uintptr_t)k->elts * 31 + k->count;
}
/* The buffer of the first attribute that the position takes, or NULL: nothing for this */
static const struct mf_store *
key_of(const struct mf_context *c, const struct pipe_draw_info *info,
       const struct pipe_draw_start_count_bias *d, struct key *k)
{
   const struct mf_store *first = NULL;
   const struct mf_vs *const v = c->vs;
   const struct pipe_rasterizer_state *const r = &c->rast->draw;
   if (!v->place || !v->place_inputs || !info->index_size || info->has_user_indices || c->split)
      return NULL;
   memset(k, 0, sizeof *k);
   const struct mf_resource *const m = mf_resource(info->index.resource);
   if (!m || !m->data || !m->store || m->store->persistent)
      return NULL;
   k->place = v->place;
   k->elts = m->data + (size_t)d->start * info->index_size;
   k->elts_gen = p_atomic_read(&m->store->gen);
   k->count = d->count;
   k->size = info->index_size;
   k->bias = d->index_bias;
   k->mode = info->mode;
   for (unsigned i = 0; i < v->place_inputs; i++) {
      if (v->place_input[i] >= c->velems->count)
         return NULL;
      const struct pipe_vertex_element *e = &c->velems->v[v->place_input[i]];
      if (e->vertex_buffer_index >= c->vbs || e->instance_divisor)
         return NULL;
      const struct pipe_vertex_buffer *b = &c->vb[e->vertex_buffer_index];
      const struct mf_resource *q =
         b->is_user_buffer || !b->buffer.resource ? NULL : mf_resource(b->buffer.resource);
      if (!q || !q->data || !q->store || q->store->persistent)
         return NULL;
      k->at[i].p = q->data + b->buffer_offset + e->src_offset;
      k->at[i].stride = b->stride;
      k->at[i].f = e->src_format;
      k->at[i].gen = p_atomic_read(&q->store->gen);
      first = i ? first : q->store;
   }
   for (unsigned i = 0; i < v->place_consts; i++) {
      if ((v->place_const[i] + 1) * 16 > c->cb[0].size)
         return NULL;
      for (unsigned x = 0; x < 4; x++)
         if (v->place_reads[i] >> x & 1)
            k->consts[i][x] = ((const float *)c->cb[0].data)[4 * v->place_const[i] + x];
   }
   memcpy(k->scale, c->viewport.scale, 12);
   memcpy(k->translate, c->viewport.translate, 12);
   for (unsigned i = 0; i < 2; i++)
      if (r->clip_plane_enable >> i & 1)
         memcpy(k->ucp[i], c->clip.ucp[i], 16);
   k->state = c->rast->gl.cull_face | c->rast->gl.front_ccw << 2 | r->clip_halfz << 3 |
              c->guard << 4 | r->clip_plane_enable << 8;
   return first;
}

static void
give(struct kept *e, struct mf_kept *o)
{
   *o = (struct mf_kept){e->n, e->tris, e->lowest, e->highest, e->clipped, e->use,
                         e->win, e->xy, e->mask, e->t, e->coarse ? &e->ready : NULL};
}
/* The GPU's numbers have 17 bits, so x and y that the ARM finds for passes that the GPU
 * may draw are rounded in the same way (the depth is exact: positions()), and every draw with a depth test that reads
 * these vertices has the same ones, whoever shades it. This holds from one frame to the
 * next only: a pass before has full ones. A draw that cannot have them ends it */
/* The entry of the buffer that a draw's positions come from, or WANTED. Without the
 * position's instructions it is that of any of its attributes */
static const struct mf_store *
vertex_store(const struct mf_context *c, unsigned attr)
{
   const unsigned b = attr < c->velems->count ? c->velems->v[attr].vertex_buffer_index : ~0u;
   if (b >= c->vbs || c->vb[b].is_user_buffer || !c->vb[b].buffer.resource)
      return NULL;
   const struct mf_store *const p = mf_resource(c->vb[b].buffer.resource)->store;
   return p && !p->persistent ? p : NULL;
}
static unsigned
wanted(const struct mf_context *c, const struct mf_again *a)
{
   const struct mf_vs *const v = c->vs;
   const unsigned n = v->place ? MIN2(v->place_inputs, 1) : c->velems->count;
   for (unsigned i = 0; i < n; i++) {
      const struct mf_store *const p = vertex_store(c, v->place ? v->place_input[0] : i);
      for (unsigned w = 0; p && w < WANTED && a->want[w].p; w++)
         if (a->want[w].p == p && a->want[w].seq + LONG > c->seq)
            return w;
   }
   return WANTED;
}
void
mf_again_off(struct mf_context *c)
{
   struct mf_again *const a = c->again_;
   if (a && c->screen->passes && c->seq >= a->off_to && c->zsa && c->zsa->depth_enabled &&
       wanted(c, a) < WANTED) {
      a->off = c->seq;
      a->off_to = c->seq + LONG;
   }
}

/* PND_ES2_DIRECT=3: why a GL_EQUAL draw takes no earlier one's positions, a line for
 * every 2,000 such draws. By the corners: up to 1,000, more. It looks through all that
 * is kept, 50 us and more, which "pinedra steps" has in the search */
static void
refused(const struct mf_context *c, const struct mf_again *a, const struct key *k, const char *why)
{
   static struct {
      const char *why;
      unsigned long long draws[2], corners[2];
   } t[16];
   static unsigned all;
   const struct kept *e = NULL;
   if (c->screen->direct != 3)
      return;
   for (unsigned i = 0; !why && i < KEPT; i++)
      if (a->kept[i].there && a->kept[i].key.elts == k->elts && a->kept[i].key.count == k->count &&
          (!e || (int32_t)(a->kept[i].key.elts_gen - e->key.elts_gen) >= 0))
         e = &a->kept[i];
   if (!why)
      why = !e                                              ? "no such list"
            : e->key.elts_gen != k->elts_gen                ? "indices changed"
            : e->key.place != k->place                      ? "other instructions"
            : e->key.at[0].p != k->at[0].p                  ? "another place"
            : e->key.at[0].gen != k->at[0].gen              ? "vertices changed"
            : memcmp(e->key.at, k->at, sizeof k->at)        ? "attributes"
            : memcmp(e->key.consts, k->consts, sizeof k->consts) ? "constants"
            : memcmp(e->key.scale, k->scale, 24)            ? "viewport"
            : e->key.state != k->state                      ? "state"
            : e->key.bias != k->bias || e->key.mode != k->mode || e->key.size != k->size ? "mode"
            : e->coarse != c->batch.coarse                  ? "rounding"
                                                            : "else";
   unsigned i = 0;
   while (i < 15 && t[i].why && t[i].why != why)
      i++;
   t[i].why = why;
   t[i].draws[k->count > 1000]++;
   t[i].corners[k->count > 1000] += k->count;
   if (++all % 2000)
      return;
   fprintf(stderr, "pinedra not taken again:");
   for (i = 0; i < 16 && t[i].why; i++)
      fprintf(stderr, "%s %s %llu draws (%llu corners), large %llu (%llu)", i ? ";" : "", t[i].why,
              t[i].draws[0], t[i].corners[0], t[i].draws[1], t[i].corners[1]);
   fprintf(stderr, "\n");
   memset(t, 0, sizeof t);
}

/* a draw begins: what the one before it was to keep is not kept, if it left the
 * direct path before mf_again_keep() */
void
mf_again_begin(struct mf_context *c)
{
   if (c->again_)
      c->again_->keep = false;
}

/* Is there something for this draw? If not, but a later one could want what it finds,
 * mf_again_keep() will take it */
const struct mf_kept *
mf_again_find(struct mf_context *c, const struct pipe_draw_info *info,
              const struct pipe_draw_start_count_bias *d, struct mf_kept *o)
{
   const struct pipe_depth_stencil_alpha_state *const z = c->zsa;
   struct mf_again *a = c->again_;
   c->batch.coarse = false;
   c->batch.kept.ready = NULL;
   if (a)
      a->keep = false;
   if (!c->screen->again || !z || !z->depth_enabled)
      return NULL;
   const bool equal = z->depth_func == PIPE_FUNC_EQUAL;
   if (!equal && (!a || !(z->depth_writemask || c->screen->passes)))
      return NULL;
   if (!a && !(a = c->again_ = CALLOC_STRUCT(mf_again)))
      return NULL;
   struct key *const k = &a->key;
   const struct mf_store *const keyed = key_of(c, info, d, k),
                         *const p = keyed || !c->screen->passes || !c->vs->place ||
                                          !c->vs->place_inputs
                                       ? keyed
                                       : vertex_store(c, c->vs->place_input[0]);
   /* also where nothing can be kept or taken, as the indices are the program's own
      memory: what counts for the depth is the vertices */
   const unsigned has = a && c->screen->passes ? wanted(c, a) : WANTED;
   if (has < WANTED && !equal)
      a->want[has].coarse = a->want[has].born < c->seq && !(a->off < c->seq && c->seq < a->off_to);
   if (has < WANTED)
      c->batch.coarse = a->want[has].coarse;
   if (!p)
      return NULL;
   unsigned w = 0, old = 0;
   for (; w < WANTED && a->want[w].p != p; w++)
      if (a->want[w].seq < a->want[old].seq)
         old = w;
   if (!equal) {
      a->keep = keyed && w < WANTED && a->want[w].seq + LONG > c->seq && z->depth_writemask;
      return NULL;
   }
   if (w == WANTED || a->want[w].seq + LONG <= c->seq) {
      w = w < WANTED ? w : old;
      a->want[w].born = c->seq;
      a->want[w].coarse = false;
   }
   c->batch.coarse = a->want[w].coarse;
   a->want[w].p = p;
   a->want[w].seq = c->seq;
   if (!keyed) {
      k->count = d->count;
      refused(c, a, k, "not kept at all");
      return NULL;
   }
   const uint32_t tag = tag_of(k);
   for (unsigned i = 0; i < KEPT; i++) {
      const unsigned at = (a->next + KEPT - 1 - i) % KEPT;
      if (a->tag[at] != tag)
         continue;
      struct kept *const e = &a->kept[at];
      if (e->there && e->coarse == c->batch.coarse && e->key.elts == k->elts &&
          !memcmp(&e->key, k, sizeof *k)) {
         give(e, o);
         c->agains++;
         return o;
      }
   }
   refused(c, a, k, NULL);
   return NULL;
}

/* What mf_direct_shade() and mf_direct_triangles() found, t being the triangles, whose
 * vis is 0 or 1 after this. t NULL: no triangle is seen */
void
mf_again_keep(struct mf_context *c, const uint16_t *t, unsigned cull)
{
   struct mf_again *const a = c->again_;
   struct mf_batch *const b = &c->batch;
   if (!a || !a->keep)
      return;
   a->keep = false;
   struct kept *const e = &a->kept[a->next];
   e->there = false;
   unsigned n = 0, tris = 0;
   if (t) {
      if (a->number_room < b->n) {
         FREE(a->number);
         a->number_room = b->n + b->n / 2;
         if (!(a->number = MALLOC(a->number_room * 2))) {
            a->number_room = 0;
            return;
         }
      }
      memset(a->number, 0, b->n * 2);
      for (unsigned k = 0; k < b->tris; k++) {
         const uint16_t *const i = t + 3 * k;
         const uint8_t m0 = b->mask[i[0]], m1 = b->mask[i[1]], m2 = b->mask[i[2]];
         if (b->clipped && m0 & m1 & m2)
            continue;
         if (!(b->clipped && (m0 | m1 | m2)) && !(b->vis[k] = mf_direct_kept(b, t, k, cull)))
            continue;
         a->number[i[0]] = a->number[i[1]] = a->number[i[2]] = 1;
         tris++;
      }
      for (unsigned v = 0; v < b->n; v++)
         n += a->number[v];
   }
   if (e->vroom < n) {
      FREE(e->use);
      align_free(e->win);
      FREE(e->xy);
      FREE(e->mask);
      e->vroom = align(n + n / 4, 4);
      e->use = MALLOC(e->vroom * 4);
      e->win = align_malloc(e->vroom * 16, 64);
      e->xy = MALLOC(e->vroom * sizeof *e->xy);
      e->mask = MALLOC(e->vroom);
   }
   if (e->troom < tris) {
      FREE(e->t);
      e->troom = tris + tris / 4;
      e->t = MALLOC(e->troom * 6);
   }
   if ((n && (!e->use || !e->win || !e->xy || !e->mask)) || (tris && !e->t)) {
      e->vroom = e->use && e->win && e->xy && e->mask ? e->vroom : 0;
      e->troom = e->t ? e->troom : 0;
      return;
   }
   /* copies of the pointers: the compiler would read them again for each vertex */
   unsigned m = 0;
   const unsigned all = n ? b->n : 0, step = b->step, base = b->first;
   uint16_t *const restrict number = a->number;
   const uint32_t *const restrict soa = (const uint32_t *)b->soa;
   uint32_t *const restrict win = (uint32_t *)e->win;
   const int32_t (*const restrict xy)[2] = (const int32_t (*)[2])b->xy;
   int32_t (*const restrict to_xy)[2] = e->xy;
   const uint8_t *const restrict mask = b->mask;
   uint8_t *const restrict to_mask = e->mask;
   const uint32_t *const restrict use = b->listed ? b->use : NULL;
   uint32_t *const restrict to_use = e->use;
   for (unsigned v = 0; v < all; v++) {
      if (!number[v])
         continue;
      const uint32_t *const from = soa + v / 4 * step + v % 4;
      uint32_t *const to = win + m / 4 * 16 + m % 4;
      const uint32_t x = from[0], y = from[4], z = from[8], w = from[12];
      to[0] = x, to[4] = y, to[8] = z, to[12] = w;
      const int32_t px = xy[v][0], py = xy[v][1];
      to_xy[m][0] = px, to_xy[m][1] = py;
      to_mask[m] = mask[v];
      to_use[m] = use ? use[v] : base + v;
      number[v] = m++;
   }
   uint16_t *o = e->t;
   for (unsigned k = 0; tris && k < b->tris; k++) {
      const uint16_t *const i = t + 3 * k;
      const uint8_t m0 = b->mask[i[0]], m1 = b->mask[i[1]], m2 = b->mask[i[2]];
      if (b->clipped && m0 & m1 & m2)
         continue;
      if (!(b->clipped && (m0 | m1 | m2)) && !b->vis[k])
         continue;
      for (int x = 0; x < 3; x++)
         *o++ = a->number[i[x]];
   }
   e->key = a->key;
   e->n = n;
   e->tris = tris;
   e->lowest = b->lowest;
   e->highest = b->highest;
   e->clipped = b->clipped;
   e->coarse = b->coarse;
   e->ready.made = false;
   e->ready.ia_seq = 0;
   e->there = true;
   give(e, &b->kept);
   a->tag[a->next] = tag_of(&e->key);
   a->next = (a->next + 1) % KEPT;
}
void
mf_again_free(struct mf_context *c)
{
   for (unsigned k = 0; c->again_ && k < KEPT; k++) {
      struct kept *const e = &c->again_->kept[k];
      FREE(e->use);
      align_free(e->win);
      FREE(e->xy);
      FREE(e->mask);
      FREE(e->t);
      FREE(e->ready.pos);
   }
   if (c->again_)
      FREE(c->again_->number);
   FREE(c->again_);
   c->again_ = NULL;
}
