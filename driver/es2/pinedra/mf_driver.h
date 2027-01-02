/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* Gallium driver for Pinedra's ES2 profile (doc/SPEC_ES2.md). The GPU is the core in the FPGA
 * (mf_hw.c) or the C model: mf_run() is the only place that knows. */
#ifndef MF_DRIVER_H
#define MF_DRIVER_H
#include "c11/threads.h"
#include "draw/draw_context.h"
#include "draw/draw_vbuf.h"
#include "draw/draw_vertex.h"
#include "pipe/p_context.h"
#include "pipe/p_screen.h"
#include "pipe/p_state.h"
#include "util/format/u_format.h"
#include "util/simple_mtx.h"
#include "util/u_idalloc.h"
#include "util/u_threaded_context.h"
#include "util/vma.h"
#include "mf_compile.h"
#include "mf_hw.h"
#include <float.h>

/* a depth in 24 bits: 0 up to 0 (and for not a number or a denormal, which
 * NEON flushes to 0), 0xFFFFFF from 1 on, else z * 16777215 + 0.5 in float,
 * each step rounded, truncated. mf_direct_shade() computes the same in NEON */
static inline int32_t
mf_depth24(float z)
{
   if (!(z >= FLT_MIN))
      return 0;
   if (!(z < 1))
      return 0xFFFFFF;
#ifdef __arm__
   const float m = z * 16777215.0f; /* VFPv3: no fused multiply-add */
#else
   volatile float m = z * 16777215.0f;
#endif
   return (int32_t)(uint32_t)(m + .5f);
}

/* the GPU's numbers: 7 bits of exponent, 16 of mantissa */
static inline uint32_t
mf_f24(float x)
{
   uint32_t u;
   memcpy(&u, &x, 4);
   const uint32_t s = u >> 8 & 0x800000;
   int e = (int)(u >> 23 & 255) - 127 + 63;
   uint32_t m = (u & 0x7FFFFF) + 0x40; /* to nearest: 23 to 16 bits */
   if (!(u << 1))
      return 0;
   if (m >> 23) {
      m = 0;
      e++;
   }
   return e <= 0 ? 0 : e > 127 ? s | 0x7FFFFF : s | e << 16 | m >> 7;
}

enum {
   MF_UNITS = 8,
   MF_MAX_SIZE = 4096,
   MF_LEVELS = 13,
   MF_MAX_SIDE = 2048,
   MF_MAX_TILES = 2048,
   MF_LARGE = 1024 * 768, /* a picture whose pixels take the GPU the whole frame */
   MF_LARGE_SKINNED = 640 * 480, /* a target where they do so beside skinned models */
   MF_MAX_STATES = 2048,
   MF_ARENAS = 3
}; /* the last two: of one target (SPEC 7). mf_flush() draws larger ones in
      pieces */
enum {
   FMT_8888,
   FMT_565,
   FMT_5551,
   FMT_4444,
   FMT_L8,
   FMT_A8,
   FMT_LA88,
   FMT_ROWS = 8
};

/* The clear map of a target (SPEC_ES2 §7, SET_CLEAR_MAP): a bit for each tile,
 * in 256 bytes of the GPU's memory that the GPU reads and writes at each frame.
 * A tile whose bit is set holds the map's colour in memory, and the GPU does
 * not write it again if it ends in that colour. The target is fb .. fb + bytes,
 * of size (width | height << 16) and stride. gen counts what made the bits
 * wrong (a write by the CPU, a frame without the map); sent: the gen and colour
 * of the last frame given with the map. Until gen == sent, the next frame
 * forgets the bits */
enum { MF_CMAPS = 8 };
struct mf_cmap {
   uint32_t fb, bytes, size, stride, map;
   uint32_t gen, sent, color;
   uint64_t used;
};
struct mf_screen {
   struct pipe_screen base;
   struct mf_context *partial;
   const struct mf_resource *scaled; /* the texture that was the last picture
                                        (PND_ES2_SCALER), only to compare */
   struct { /* its frame's last words, not sent yet: the frame is s->last */
      bool on;
      uint32_t at, w[6];
   } held;
   struct sw_winsys *winsys;
   uint8_t *mem;
   uint32_t size;
   struct util_vma_heap heap;
   mtx_t lock;
   struct pnd_es2 *gpu;
   struct mf_hw *hw;
   bool debug, stats, sync, overflow, dot, early, narrow, grey, pack, link, astc, minmax;
   int verts; /* PND_ES2_VERTS: vertex programs on the GPU (level 11). 2: for tests,
                 of every draw, and from the first picture on */
   bool again; /* PND_ES2_AGAIN, mf_again.c */
   bool passes; /* PND_ES2_PASSES: the GPU shades such passes, placed() */
   bool verts_ask, large; /* it is not set, so pictures of MF_LARGE pixels and
                             more leave it out; the last one shown was so */
   int parts, trace, less, direct, plain, dump, scaler, dedup, help;
   bool sprites;
   bool clip; /* PND_ES2_CLIP=0: Mesa's clipper in place of mf_direct_clip()'s own */
   int ahead;      /* PND_ES2_AHEAD: pictures the program may be ahead of the GPU by
                      without vertical sync, 1 or 2: screen() */
   int grab;       /* PND_ES2_GRAB=n: every nth picture to PND_ES2_GRAB_DIR */
   unsigned grabs; /* pictures counted for it */
   uint32_t gens; /* the last of the buffers' generations (mf_store.gen) */
   /* PND_ES2_SPARE: the memory of Mesa's upload buffers, which are of MF_SPARE
    * bytes and new again and again: the C library returns so large a block to the
    * system, and each page of the next costs a fault and its clearing, together
    * more than the copies into it */
   bool spare;
   simple_mtx_t spare_lock;
   void *spares[4];
   unsigned long long spared; /* buffers that took one */
   bool cmaps; /* PND_ES2_CMAP: targets have clear maps (cores of level 5) */
   bool sigs;  /* PND_ES2_SIGS: the maps have the tiles' signatures (level 6) */
   struct mf_cmap cmap[MF_CMAPS];
   uint64_t cmap_use;
   int area;                  /* the CRT's visible area, percent (pinedra_area.h) */
   bool half, wide, portrait; /* PND_240P, PND_WIDE, PND_PORTRAIT: mf_frame() */
   uint64_t seq, runs, ns, shown, last_show;
   struct {
      uint64_t sum;
      uint32_t most, n, frames;
   } clocks; /* the core's, with sync and stats: since the last picture */
   bool threaded;
   int thread_tid;    /* PND_ES2_THREAD: the driver's thread (its CPU time: mf_overlay.c) */
   uint64_t waited_ns; /* the program's thread waiting for the GPU, the screen or
                          the driver's thread: the overlay's late frames */
   volatile int interval; /* refreshes a picture waits for since the one before:
                             0 none (pnd_es2_swap_interval) */
   struct slab_parent_pool transfers;
   struct util_idalloc_mt
      buffer_ids; /* PND_ES2_THREAD: Mesa's threaded context in front of ours */
   uint32_t last, picture, earlier;
   struct mf_freed {
      uint32_t addr, bytes, number;
   } *freed;
   unsigned nfreed,
      freed_room; /* the last submission, the one that showed the last picture;
                     memory the GPU may still read */
};
/* Where a texture clamped at its edges is one colour: beyond box[l], as s0, t0,
 * s1, t1, with all levels up to l and linear filters. comps: the components for
 * which that holds, ones: those that are 1 there, not 0 */
struct mf_plain {
   bool asked;
   uint8_t comps, ones, levels;
   unsigned draws;
   float box[MF_LEVELS][4];
};
struct mf_resource {
   union {
      struct pipe_resource base;
      struct threaded_resource tc;
   };
   uint8_t *data;
   struct mf_store *store; /* buffers live in ordinary memory, at data, which is
                              part of store */
   uint32_t addr, bytes, pitch;
   bool rows;
   uint8_t fmt,
      cpp; /* textures in the GPU's. rows: as a render target, else in blocks.
              pitch: 0, or rows are at least so many bytes apart */
   uint64_t used, written;
   uint32_t busy, drawn; /* the batches that last read and drew it, and their
                            submissions once they are on their way */
   struct sw_displaytarget *dt;
   unsigned dt_stride;
   uint32_t frame_off;
   uint16_t frame_w, frame_h; /* a window in a framebuffer of its own (frame_w 0:
                                 the window is the framebuffer), frame_off bytes
                                 from its start: mf_frame() */
   uint32_t other[2];
   bool blank; /* the screen: two more places, taken in turn; blank: what is in
                  it does not matter */
   bool lost,    /* depth and stencil: what is in it does not matter, the next
                    frame need not load it */
      stencil;   /* depth and stencil: its stencil was used */
   bool shown; /* a texture that is the picture on the screen, see scaled(): the
                  next one is drawn elsewhere if it begins with a clear */
   struct mf_plain plain;
   uint8_t *packed; /* S3TC: the blocks as GL gave them, since the GPU's memory
                       holds them decoded */
};
void mf_plain(struct mf_screen *, struct mf_resource *);
static inline uint32_t
mf_frame_start(const struct mf_resource *r, uint32_t a)
{
   return a ? a - r->frame_off : 0;
} /* the memory's start of one of a window's places (addr, other) */
/* A buffer's bytes, 64 behind this. Two buffers can have one, for good:
 * Mesa's threaded context maps the one that mf_replace_storage() took them from.
 * So what says that they changed is here: gen, new from the screen's count at
 * each change (a map for writing); base, the same when they were new; page, at
 * the change of each MF_PAGE bytes, for buffers of more than one. persistent:
 * mapped for writing at any time, so all that says nothing */
struct mf_store {
   struct pipe_reference ref;
   uint32_t gen, base, pages, *page;
   bool persistent, spare; /* spare: of MF_SPARE bytes, kept for the next one */
};
enum { MF_PAGE = 4096, MF_SPARE = 1 << 20 };
struct mf_variant {
   struct mf_variant *next;
   struct mf_key key;
   struct mf_prog p;
   uint32_t addr;
   bool ok;
   /* the uniforms last given to the GPU, at uni_addr in the frame uni_seq: the
      same values again keep the address, which the GPU still has in its banks */
   uint32_t *uni, uni_addr, uni_seq;
   /* found for the vertex shader of this number (mf_vs.id), 0 none: which of its
    * outputs the inputs are, and its program on the GPU */
   uint32_t src_vs, prog_vs, placed_vs;
   int8_t src[8];
   struct mf_vprog *prog, *placed; /* placed: for positions that are given */
};
struct mf_fs {
   struct tgsi_token *tokens;
   struct draw_fragment_shader *draw;
   struct mf_variant *variants;
   unsigned samplers, flags;
   bool face; /* reads gl_FrontFacing */
   bool smooth; /* all its varyings are divided by w, none is flat */
   uint16_t flag[MF_FLAGS];
   uint8_t factors, limits; /* as mf_flags() gives them */
   struct mf_coord coord[8];
   struct mf_link in[8]; /* its varyings, in the order of mf_prog.all */
   unsigned nin;
};
/* vertex programs on the GPU, mf_verts.c */
enum {
   MF_DEPS = 8, /* components of attributes a position may depend on */
   MF_BOX = 256 /* triangles in a box */
};
enum { MF_OUT, MF_IN, MF_ACROSS };
struct mf_vdep {
   uint8_t attr, comp, word;
};
struct mf_vprog {
   struct mf_vkey key;
   struct mf_prog p;
   uint32_t addr;
   bool ok;
   unsigned deps, words; /* a vertex's in the GPU's memory, before padding */
   struct mf_vdep dep[MF_DEPS];
   struct mf_vprog *next;
};
struct mf_box {
   float lo[MF_DEPS], hi[MF_DEPS];
   uint16_t first, last; /* vertices its triangles have */
   uint32_t begin, end;  /* its triangles in the draw's own list, which also has
                            those with a corner twice: from, up to without */
};
/* the vertices of a skinned model that have the same addresses (mf_prog.addr),
   and the least and the most of what their position takes */
struct mf_group {
   uint16_t first, n, at[MF_ADDRS];
   float raw[MF_ADDRS]; /* attributes that give these addresses */
   float lo[MF_DEPS], hi[MF_DEPS];
};
/* a draw with the same buffers, unchanged, and the same inputs of its program */
struct mf_still_key {
   struct {
      const uint8_t *p;
      uint32_t stride, f;
   } at[16];
   const uint8_t *elts;
   uint64_t on;
   uint32_t start, count, mode, size, bias;
   float scale[MF_ADDRS]; /* mf_addr's scale * mul now */
   float add[MF_ADDRS];
   uint32_t bit[MF_ADDRS]; /* and its add and bit: the groups depend on them */
   uint8_t comps[8], from[8][4];
};
struct mf_still {
   struct mf_still *next;
   struct mf_still_key key;
   uint64_t since, picture, seq; /* first and last seen; the frame that reads it */
   bool no;                      /* not to be had */
   bool ranged, kept;            /* kept: a GL_EQUAL draw reads its vertices */
   uint32_t from, to;            /* ranged: the buffers' first and last vertex */
   uint32_t born, gen[2];        /* the screen's gens when it was first seen; the
                                    newest change of its indices and, once ranged,
                                    of its vertices */
   unsigned marks;               /* mf_equal.version when kept was found */
   uint32_t va, ia, vbytes, ibytes;
   unsigned n, tris, boxes;
   struct mf_box *box;
   unsigned groups; /* 0: no addresses. Else there is one box, for all */
   struct mf_group *group;
   float mid[MF_DEPS], half[MF_DEPS];
   float lo[32], hi[32]; /* of each word of its vertices */
};
/* what a draw's varyings can be at its vertices: of each component of
   mf_prog.all, or from less to more than anything */
struct mf_reach {
   float lo[8][4], hi[8][4];
};
struct mf_stills;
/* Draws that have to agree in depth, mf_verts.c. A draw with GL_EQUAL is the
   CPU's, and so is every draw that reads vertices a GL_EQUAL draw has read: the
   GPU's positions are not the CPU's to the last bit */
struct mf_span {
   const uint8_t *lo, *hi; /* bytes of vertex buffers: from lo up to hi */
   uint64_t picture;       /* the last that read them so */
};
struct mf_equal {
   struct mf_span *mark, *wrote; /* read with GL_EQUAL; by draws that wrote
                                    depth in this picture */
   unsigned marks, wrotes, wrote_room, version;
   unsigned hint; /* of wrote: the last that a GL_EQUAL draw met */
   uint64_t picture; /* of wrote */
};
struct mf_vs_code; /* a vertex shader as ARM code, mf_vs.c */
struct mf_vs {
   uint32_t id; /* from 1 on, never the same again */
   int pos;     /* the output that is the position, or -1 */
   struct tgsi_token *tokens;
   struct draw_vertex_shader *draw;
   struct mf_vs_code *code, *lean;
   struct mf_link link[PIPE_MAX_SHADER_OUTPUTS];
   unsigned links;
   struct mf_vprog *progs;
   /* the instructions of the position, or NULL, and which inputs and constants
    * they read, in the order in which they come: mf_again.c */
   const struct mf_place *place;
   unsigned place_input[4], place_const[16], place_inputs, place_consts;
   uint8_t place_reads[16]; /* the constants' components */
}; /* lean: gives the position only. NULL if that saves little */
bool mf_vs_ready(struct mf_vs *, unsigned const_bytes);
float *mf_vs_places(struct mf_vs *, bool lean,
                    unsigned who); /* where the inputs go. who: 0 or 1, as two
                                      threads can run a shader (mf_share()) */
unsigned mf_vs_written(const struct mf_vs *,
                       unsigned output); /* the components the whole shader
                                            stores at mf_vs_four(): the others
                                            are 0 */
void mf_vs_four(struct mf_vs *, bool lean, unsigned who, const float *constants,
                unsigned bytes, float *out); /* out: each output as
                                                [component][vertex] */
bool mf_vs_lean(
   struct mf_vs *,
   uint32_t *inputs); /* is there a lean one, and which inputs does it read */
void mf_vs_hook(struct mf_vs *v, bool debug);
void mf_vs_unhook(struct mf_vs *v);
void mf_vs_free(struct mf_vs_code *v);
struct mf_rast {
   struct pipe_rasterizer_state gl, draw;
}; /* draw: without what the GPU does itself */
struct mf_velems {
   unsigned count;
   struct pipe_vertex_element v[PIPE_MAX_ATTRIBS];
};

/* a draw without the draw module, mf_direct.c. soa: for every four vertices the
 * window position (x, y as 24.8, z, 1/w), then the shader's outputs, each
 * [component][vertex]; step floats in all */
struct mf_attr {
   const uint8_t *p;
   unsigned stride;
   enum pipe_format f;
   util_format_fetch_rgba_func_ptr fetch;
}; /* an attribute of the program's vertices */
/* the vertices of a non-indexed triangle list, each once (mf_direct.c,
   dedup()): what the batch takes for a draw with the same buffers, unchanged */
enum { MF_DEDUP_ATTR = 16, MF_DEDUP_ENTRIES = 8 };
struct mf_dedup {
   const uint8_t *p[MF_DEDUP_ATTR];
   uint32_t gen[MF_DEDUP_ATTR], stride[MF_DEDUP_ATTR], fmt[MF_DEDUP_ATTR];
   unsigned na, first, count;
   unsigned n;       /* different vertices; 0: not to be done for this draw */
   unsigned changes; /* tables made again since the first */
   uint64_t age;
   uint16_t *elts;
   uint32_t *list;
   uint8_t *copy[MF_DEDUP_ATTR]; /* an attribute without a generation: the
                                    different vertices' bytes, one after the
                                    other */
   float *flat; /* the vertices in the shader's layout, see dedup_flat() */
};
/* A depth pass whose vertices a GL_EQUAL draw reads, mf_again.c: the vertices of the
 * triangles that are seen, and what the GPU needs of them. ready: only of positions
 * that are rounded as the GPU has them */
enum { /* why a pass over a level is the CPU's */
   MF_LEFT_FEW,  /* few vertices are to be seen */
   MF_LEFT_DEEP, /* too far apart in depth */
   MF_LEFT_DATA, /* attributes that changed, or are the program's own memory */
   MF_LEFT_LIST, /* a GL_EQUAL pass with a list of triangles that no pass before had */
   MF_LEFT_REST,
   MF_LEFT_WAYS
};
struct mf_ready {
   uint32_t (*pos)[4]; /* the positions as an input of a vertex program */
   unsigned room, in;  /* in: triangles that are not clipped */
   bool made, deep;    /* deep: their depths are too far apart for 17 bits */
   int32_t near;       /* what is taken off their depths, the draw's polygon offset */
   uint32_t ia;        /* their indices, in the frame ia_seq */
   uint64_t ia_seq;
};
struct mf_kept {
   unsigned n, tris;
   uint32_t lowest, highest;
   bool clipped;
   const uint32_t *use;
   const float *win;
   const int32_t (*xy)[2];
   const uint8_t *mask;
   const uint16_t *t;
   struct mf_ready *ready;
};
struct mf_batch {
   struct mf_kept kept; /* this draw's, if ready is not NULL */
   bool coarse; /* x and y rounded to the GPU's 17 bits, which changes them from 512
                   pixels on: other passes over these vertices may be the GPU's */
   const float *flat; /* this draw's, or NULL */
   float *soa;
   uint8_t *mask;
   uint16_t *elts;
   uint32_t *list, *map;
   int32_t (*xy)[2];
   uint16_t *tri, *renamed;
   uint8_t *bare;
   uint8_t *cross; /* a draw with clipping: the kept triangles that cross a plane */
   uint8_t *vis;   /* of each triangle, mf_direct_visible() */
   uint8_t *used;  /* a draw with clipping: the vertices that the others use */
   unsigned tri_room, soa_room, mask_room, elts_room, map_room,
      turn; /* mask: the clip planes a vertex is beyond */
   unsigned n, tris, nout, pos, step, mode, from_size, base;
   bool ranged; /* lowest, highest: the draw's vertices in the buffers */
   uint32_t lowest, highest;
   uint8_t written[PIPE_MAX_SHADER_OUTPUTS]; /* mf_vs_written(), each output */
   const void *from;
   const uint32_t *use; /* listed: the buffers' vertices, in the shader's order */
   bool clipped;
   int edge[4]; /* the viewport's pixels: from x, y, up to x, y without those */
   bool late, listed, paired;
   const uint16_t *again; /* the triangles of an earlier pass, which are seen */
   uint8_t *need;
   unsigned first, nin;
   struct mf_attr at[16];
   struct mf_dedup dedup[MF_DEDUP_ENTRIES];
   uint32_t *dtab; /* dedup()'s table */
   unsigned dtab_room;
   uint64_t dedup_age;
   unsigned long long deduped, dedup_built; /* draws so taken; tables made */
   unsigned long long
      lit; /* late: the outputs besides the position are there only for groups
              of four whose need is 2, see mf_direct_light() */
   unsigned long long seen, away, tiny, missed, had, sent,
      bared; /* triangles: all, facing away or without area, without a pixel's
                centre in their box, beside the only one in it. vertices: all,
                written for the GPU. bared: pixels of triangles drawn without a
                texture that is one colour there */
};

struct mf_context {
   struct pipe_context base;
   /* PND_ES2_DIRECT=3: why mf_direct_shade() left the last draw to Mesa
    * (NULL: it did not), and the triangles Mesa's clipper took */
   const char *why;
   unsigned long long clip_tris, clip_plane[8], clip_sides;
   struct mf_frames *frames;
   struct mf_help *help;
   struct mf_screen *screen;
   struct draw_context *draw;
   struct vbuf_render render;
   struct blitter_context *blitter;
   struct mf_overlay *overlay; /* mf_overlay.c, while it shows */
   /* state */
   struct mf_fs *fs;
   struct mf_vs *vs;
   struct mf_velems *velems;
   struct pipe_blend_state *blend;
   struct mf_rast *rast;
   struct pipe_depth_stencil_alpha_state *zsa;
   struct pipe_blend_color blend_color;
   struct pipe_stencil_ref ref;
   struct pipe_scissor_state scissor;
   struct pipe_viewport_state viewport;
   struct pipe_clip_state clip;
   struct pipe_framebuffer_state fb;
   struct pipe_sampler_view *view[PIPE_MAX_SHADER_SAMPLER_VIEWS];
   struct pipe_sampler_state *samp[PIPE_MAX_SAMPLERS];
   unsigned views, samps;
   struct pipe_vertex_buffer vb[PIPE_MAX_ATTRIBS];
   unsigned vbs;
   struct {
      const float *data; /* own, or held's: the uploader does not write there again */
      float *own;
      struct pipe_resource *held;
      unsigned size, room;
   } cb[2]; /* vertex, fragment */
   /* vertices from the draw module */
   struct vertex_info vinfo;
   uint8_t *verts;
   unsigned verts_room, vsize, nverts;
   uint32_t vaddr;
   enum pipe_prim_type prim;
   enum pipe_prim_type mode; /* of the draw, as variant() sees it */
   bool lines;
   struct mf_variant *var, *vaddr_of;
   char note[32768]; /* PND_ES2_TRACE: a frame's draws, some hundred */
   unsigned noted;
   struct mf_batch batch;
   struct mf_stills *stills;
   struct mf_again *again_;
   struct mf_tables *tables;
   unsigned long long agains; /* draws that took an earlier one's positions */
   const struct mf_reach *reach; /* of a draw whose vertices the GPU makes */
   /* vertices on the GPU. exact: a draw wanted the same depth as another and it
    * is not known which one, so all are the CPU's until exact_wait pictures after
    * the last such draw, exact_at. split: in a part of a draw that is left to the
    * CPU */
   bool exact, split;
   uint64_t exact_at;
   unsigned exact_wait;
   struct mf_equal equal;
   uint8_t *way;
   unsigned way_room;
   struct {
      unsigned long long draws, tris, out, across, verts, built;
      /* corners of triangles, for PND_ES2_STATS: of the GPU's draws; of the
         CPU's that the path is for, which have GL_EQUAL or vertices that such a
         draw reads; whose program the core cannot run, for its indexed
         constants or something else; and the rest: buffers that are new or
         changed, few corners and so on */
      unsigned long long corners, equal, indexed, program, rest;
      /* of these, passes over a level that placed() left to the CPU: draws, corners */
      unsigned long long left[MF_LEFT_WAYS], left_corners[MF_LEFT_WAYS];
   } gv, gv_said;
   unsigned long long *counted; /* which of these has the draw's corners, or NULL */
   unsigned long long placed;   /* draws */
   int32_t z_near; /* the depth that state() adds to the draw's (struct mf_ready) */
   /* the frame, or part of one, being collected */
   uint32_t *cmd;
   unsigned ncmd, cmd_room;
   uint64_t seq;
   /* band: no edge of the viewport cuts a pixel, and what reaches as far beyond
    * it as it is wide and high has coordinates the GPU can take. guard: so it is
    * for this draw: such triangles are not clipped at the sides, the scissor
    * cuts them (the draw module's guard band, and mf_direct.c the same) */
   bool band, guard;
   bool depth_dead; /* the frame's depth and stencil need not be stored: the
                       picture was shown, or the program said so */
   bool open, show, full_color, full_depth, wipe, deep, drawn, changed,
      arena_next;
   uint32_t depth_at;
   unsigned states;
   unsigned given, fresh;
   bool parts, cut, again;
   uint32_t ending[6]; /* commands that the GPU has already, triangles since
                          then; may it be given parts; another context's frame
                          came between the parts; the state must be repeated.
                          ending: what ends the frame as it is: SET_CLEAR_MAP,
                          SET_DEPTH, FRAME_END, or 0s in place of the first two */
   unsigned cmap; /* the target's clear map: its index + 1, or 0 */
   uint32_t cmap_fb, cmap_gen, cmap_color, cmap_sent_color;
   bool cmap_full; /* a clear of the whole target gave cmap_color */
   bool parts_ok; /* the GPU takes the target whole, not in pieces */
   struct pipe_resource **refs;
   unsigned nrefs, refs_room;
   struct mf_verts {
      uint32_t addr, n, bytes;
   } *runs;
   unsigned nruns, runs_room; /* vertices in the arena */
   uint32_t arenas[MF_ARENAS], arena_busy[MF_ARENAS];
   unsigned turn;
   uint32_t arena, arena_size, arena_used, regs[0x28];
   uint64_t known;
   uint32_t tex[MF_UNITS][8];
   bool tex_known[MF_UNITS];
   struct {
      unsigned mask;     /* as in P_CLEAR, 0: none */
      uint32_t min, max; /* the scissor */
   } held;               /* a clear that is not in the commands yet, put_clear() */
   uint32_t uni_addr;
   bool uni_ok;
   struct mf_resource *no_color, *no_tex;
   struct mf_resource *whole; /* the texture that is all there is in the frame,
                                 see scaled() */
   unsigned draws;
   bool black, far; /* what the frame was cleared to */
};
static inline struct mf_screen *
mf_screen(struct pipe_screen *s)
{
   return (struct mf_screen *)s;
}
static inline struct mf_resource *
mf_resource(struct pipe_resource *r)
{
   return (struct mf_resource *)r;
}
static inline struct mf_context *
mf_context(struct pipe_context *c)
{
   return (struct mf_context *)c;
}

enum {
   MF_DISCARD = 1,
   MF_OFFSCREEN = 2,
   MF_KEEP_DEPTH = 4,
   MF_LOAD_DEPTH = 8
}; /* FRAME_END, field A */
static inline void
mf_split(uint32_t w[6])
{
   w[5] &= ~(MF_DISCARD << 16);
   if (w[3])
      w[5] |= MF_LOAD_DEPTH << 16;
} /* the end of a frame whose beginning was cut off: it goes on with that one's
     picture */

/* mf_screen.c */
uint32_t mf_alloc(struct mf_screen *, uint32_t bytes); /* 0: no room */
void mf_free(struct mf_screen *, uint32_t addr, uint32_t bytes);
/* clear maps: the one of a target (its index + 1, 0 for none); the bytes from
   addr changed without the GPU's frames; the context's ending was given */
unsigned mf_cmap_take(struct mf_screen *, uint32_t fb, unsigned w, unsigned h,
                      uint32_t stride);
void mf_cmap_forget(struct mf_screen *, uint32_t addr, uint32_t bytes);
void mf_cmap_sent(struct mf_context *);
uint32_t mf_give(struct mf_context *,
                 bool last); /* the frame's commands so far. last: and its end;
                                then as mf_run() */
uint32_t mf_run(struct mf_screen *, const uint32_t *words,
                unsigned n); /* the submission's number. The GPU works on it
                                from now on, after those before it */
void mf_wait(struct mf_screen *,
             uint32_t number); /* until it is done: before the CPU reads what it
                                  draws, or changes what it reads */
/* mf_resource.c */
void mf_replace_storage(struct pipe_context *, struct pipe_resource *to,
                        struct pipe_resource *from, unsigned rebinds,
                        uint32_t mask, uint32_t id);
void mf_init_screen_resources(struct pipe_screen *);
void mf_init_context_resources(struct pipe_context *);
bool mf_gpu_format(enum pipe_format, uint8_t *fmt, uint8_t *cpp);
uint32_t mf_level(const struct mf_resource *, unsigned level, unsigned layer,
                  unsigned *stride);
static inline bool
mf_is_depth(enum pipe_format f)
{
   return f == PIPE_FORMAT_Z24_UNORM_S8_UINT || f == PIPE_FORMAT_Z24X8_UNORM;
}
#define MF_PIECE                                                               \
   65532 /* vertices of a draw at most, as a list of 16-bit numbers allows;    \
            whole triangles and quads */
/* How many triangles n vertices are, 0 for points and lines. Desktop OpenGL has
 * quads, strips of them and polygons, which are fans */
static inline unsigned
mf_triangles(enum pipe_prim_type m, unsigned n)
{
   return m == PIPE_PRIM_TRIANGLES ? n / 3
          : m == PIPE_PRIM_TRIANGLE_STRIP || m == PIPE_PRIM_TRIANGLE_FAN ||
                m == PIPE_PRIM_POLYGON
             ? MAX2(n, 2) - 2
          : m == PIPE_PRIM_QUADS      ? n / 4 * 2
          : m == PIPE_PRIM_QUAD_STRIP ? MAX2(n / 2, 1) * 2 - 2
                                      : 0;
}
/* Their vertices, E(k) being the number of the k-th. A quad's last vertex is in
 * both of its triangles, as in softpipe */
#define MF_TRIANGLES(o, m, tris, E)                                            \
   switch (m) {                                                                \
   case PIPE_PRIM_TRIANGLES:                                                   \
      for (unsigned k_ = 0; k_ < 3 * (tris); k_++)                             \
         *o++ = E(k_);                                                         \
      break;                                                                   \
   case PIPE_PRIM_TRIANGLE_FAN:                                                \
   case PIPE_PRIM_POLYGON:                                                     \
      for (unsigned t_ = 0; t_ < (tris); t_++) {                               \
         *o++ = E(0);                                                          \
         *o++ = E(t_ + 1);                                                     \
         *o++ = E(t_ + 2);                                                     \
      }                                                                        \
      break;                                                                   \
   case PIPE_PRIM_QUADS:                                                       \
      for (unsigned q_ = 0; q_ < 2 * (tris); q_ += 4) {                        \
         *o++ = E(q_);                                                         \
         *o++ = E(q_ + 1);                                                     \
         *o++ = E(q_ + 3);                                                     \
         *o++ = E(q_ + 1);                                                     \
         *o++ = E(q_ + 2);                                                     \
         *o++ = E(q_ + 3);                                                     \
      }                                                                        \
      break;                                                                   \
   case PIPE_PRIM_QUAD_STRIP:                                                  \
      for (unsigned q_ = 0; q_ < (tris); q_ += 2) {                            \
         *o++ = E(q_);                                                         \
         *o++ = E(q_ + 1);                                                     \
         *o++ = E(q_ + 3);                                                     \
         *o++ = E(q_ + 2);                                                     \
         *o++ = E(q_);                                                         \
         *o++ = E(q_ + 3);                                                     \
      }                                                                        \
      break;                                                                   \
   default:                                                                    \
      for (unsigned t_ = 0; t_ < (tris); t_++) {                               \
         *o++ = E(t_ + (t_ & 1));                                              \
         *o++ = E(t_ + !(t_ & 1));                                             \
         *o++ = E(t_ + 2);                                                     \
      }                                                                        \
   }
static inline bool
mf_no_alpha(enum pipe_format f)
{
   return f == PIPE_FORMAT_B8G8R8X8_UNORM || f == PIPE_FORMAT_B8G8R8X8_SRGB ||
          f == PIPE_FORMAT_B5G6R5_UNORM;
}
/* the format's fourth byte is X: see mf_alpha_255() */
static inline bool
mf_x8(enum pipe_format f)
{
   return f == PIPE_FORMAT_B8G8R8X8_UNORM || f == PIPE_FORMAT_B8G8R8X8_SRGB;
}
/* the GPU reads alpha 255 from every texel: tex_decode.sv for RGB565 and L8;
   X8, and RGB565 in rows (drawn to), whose fourth byte the driver keeps 255
   (copy(), and draws and clears to them: opaque_target()); DXT1 without alpha,
   kept decoded */
static inline bool
mf_alpha_255(const struct mf_resource *r)
{
   return r->fmt == FMT_565 || r->fmt == FMT_L8 || mf_x8(r->base.format) ||
          r->base.format == PIPE_FORMAT_DXT1_RGB;
}
void mf_layout(struct mf_context *, struct mf_resource *, bool rows,
               unsigned pitch, uint64_t lost);
/* mf_context.c */
struct pipe_context *mf_create_context(struct pipe_screen *, void *priv,
                                       unsigned flags);
void mf_flush(struct mf_context *);
void mf_forget(struct mf_context *); /* the open frame is not drawn */
void mf_turn(struct mf_resource *);
/* mf_verts.c */
struct mf_vprog *mf_vprog(struct mf_context *, const struct mf_prog *, bool placed);
uint32_t mf_changed(const struct mf_store *, const uint8_t *, size_t bytes);
void mf_vprogs_free(struct mf_context *, struct mf_vs *);
struct mf_still *mf_still(struct mf_context *, const struct mf_vprog *,
                          const struct pipe_draw_info *,
                          const struct pipe_draw_start_count_bias *,
                          bool *kept);
void mf_still_reach(struct mf_context *, const struct mf_still *,
                    const struct mf_vprog *, const struct mf_prog *,
                    struct mf_reach *);
unsigned mf_still_ways(struct mf_context *, const struct mf_still *,
                       const struct mf_vprog *, uint8_t *way);
void mf_stills_free(struct mf_context *);
void mf_equal_note(struct mf_context *, const struct mf_still *,
                   const struct pipe_draw_info *,
                   const struct pipe_draw_start_count_bias *); /* a draw that
                                      was made; the still: by the GPU */
/* mf_again.c */
struct mf_place;
void mf_vs_place(struct mf_vs *);
const struct mf_kept *mf_again_find(struct mf_context *, const struct pipe_draw_info *,
                                    const struct pipe_draw_start_count_bias *,
                                    struct mf_kept *);
void mf_again_begin(struct mf_context *);
void mf_again_keep(struct mf_context *, const uint16_t *t, unsigned cull);
void mf_again_free(struct mf_context *);
void mf_again_off(struct mf_context *); /* this draw has full positions: if it
                                           reads such vertices, no rounded ones for a while */
/* mf_rows.c */
enum { MF_ROWS = 64 };
struct mf_rows {
   unsigned words; /* of a vertex, without the position's four */
   uint32_t **chunk; /* of 64 vertices each, NULL: not made yet */
};
struct mf_rows *mf_rows(struct mf_context *, const struct mf_vprog *,
                        uint32_t lowest, uint32_t highest);
bool mf_rows_make(struct mf_context *, struct mf_rows *, unsigned chunk);
void mf_rows_drop(struct mf_context *, const struct mf_vprog *); /* NULL: all */
/* mf_direct.c */
/* why a draw is none for mf_direct_shade(), NULL if it is */
const char *mf_direct_plain(const struct mf_context *,
                            const struct pipe_draw_info *);
float mf_direct_guard(const struct mf_context *, int axis);
/* PND_ES2_DIRECT=3: when mf_direct_shade() was through with the checks and buffers,
   the search for an earlier pass, the indices, the setting up, the shader */
enum { MF_STAGES = 5 };
extern uint64_t mf_stage[MF_STAGES];
void mf_direct_taken(struct mf_batch *);
bool mf_direct_shade(struct mf_context *, const struct pipe_draw_info *,
                     const struct pipe_draw_start_count_bias *);
void mf_direct_triangles(struct mf_context *, uint16_t *t, unsigned cull,
                         bool count);
void mf_direct_corner(const struct mf_batch *, unsigned v, int output,
                      float o[8]);
void mf_direct_light(struct mf_context *, const uint16_t *t, unsigned tris);
bool mf_direct_seen(struct mf_batch *, const uint16_t *t, unsigned cull);
static inline bool
mf_direct_kept(struct mf_batch *b, const uint16_t *t, unsigned k,
               unsigned cull)
{
   return b->vis[k] == 1 ||
          (b->vis[k] == 2 && mf_direct_seen(b, t + 3 * k, cull));
} /* as mf_direct_seen() for the k-th of mf_direct_triangles()'s */
unsigned mf_direct_used(struct mf_batch *, uint16_t *t, unsigned n);
unsigned mf_direct_used_some(struct mf_batch *, const uint16_t *t,
                             const uint8_t *cross, unsigned n);
void mf_direct_renamed(const struct mf_batch *, const uint16_t *t, uint16_t *o,
                       unsigned n);
void mf_direct_vertices(struct mf_context *, const struct mf_prog *,
                        const int *src, uint8_t *, unsigned bytes,
                        const uint8_t *used);
#if defined(__ARM_NEON)
bool mf_direct_ones(const struct mf_batch *, int output);
#endif
bool mf_direct_within(const struct mf_batch *, int output, unsigned comp,
                      float lo, float hi);
void mf_direct_clip(struct mf_context *, const uint16_t *tri, unsigned n);
/* mf_context.c, for it: room for vertices as the draw module writes them, and the
 * triangles among them, which are drawn */
float *mf_clipped_room(struct mf_context *, unsigned inputs, unsigned n);
void mf_clipped(struct mf_context *, const uint16_t *idx, unsigned n, unsigned verts);
void mf_direct_free(struct mf_batch *);
/* mf_help.c: fn for the parts of 0 to n, step long, some of them in a second
 * thread (who 1); back when all are done */
typedef void (*mf_piece)(void *data, unsigned from, unsigned to, unsigned who);
void mf_share(struct mf_context *, unsigned n, unsigned step, mf_piece fn,
              void *data);
void mf_help_free(struct mf_help *);
/* mf_thread.c */
struct pipe_context *mf_thread(
   struct mf_context *); /* the context that records for ours, whose calls then
                            run in a thread on the second core; or ours */
bool mf_thread_later(
   struct pipe_context *, struct pipe_resource *,
   void (*show)(
      struct mf_screen *, struct mf_context *,
      struct pipe_resource *)); /* false: not threaded, call it yourself */
void mf_frames_free(struct mf_frames *);
struct mf_context *mf_unwrap(struct pipe_context *); /* ours behind a context
                                                        from mf_thread() */
/* mf_overlay.c */
void mf_overlay_init(struct pipe_screen *);
void mf_overlay_free(struct mf_context *);
#endif
