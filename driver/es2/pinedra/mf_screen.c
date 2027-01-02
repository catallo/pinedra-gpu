/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* What the GPU can do, its memory, and showing a finished picture. */
#include <stdio.h>
#include "compiler/nir/nir.h"
#include "frontend/sw_winsys.h"
#include "nir/nir_to_tgsi.h"
#include "tgsi/tgsi_dump.h"
#include "tgsi/tgsi_parse.h"
#include "tgsi/tgsi_scan.h"
#include "util/format/u_format.h"
#include "util/os_time.h"
#include "util/u_debug.h"
#include "util/u_math.h"
#include "util/u_memory.h"
#include "util/u_screen.h"
#include "mf_compile.h"
#include "mf_driver.h"
#include "mf_public.h"
#include "osd.h"
#include "refresh.h"
#include "swap_rule.h"
#include "mf_rate.h"

static struct mf_screen *the_screen; /* one a program: pnd_es2_swap_interval */

#ifdef PND_ES2_MODEL /* see meson.build. The model is under the GPL 3, so a     \
                       driver built with it is too. The MiSTer's has none of   \
                       it. */
#include "pnd_es2.h"
#else
struct pnd_es2_stats {
   uint64_t triangles, quads, pixels, instructions, kept, same;
};
static struct pnd_es2 *
pnd_es2_new(void *m, size_t n)
{
   return NULL;
}
static void
pnd_es2_free(struct pnd_es2 *g)
{
}
static int
pnd_es2_run(struct pnd_es2 *g, const uint32_t *w, size_t n)
{
   return -1;
}
static const struct pnd_es2_stats *
pnd_es2_get_stats(const struct pnd_es2 *g)
{
   return NULL;
}
#endif

static bool
done(struct mf_screen *s, uint32_t number)
{
   if (number == s->last && __atomic_load_n(&s->held.on, __ATOMIC_ACQUIRE))
      return false;
   return !s->hw || mf_hw_done(s->hw, number);
}
static void end_held(struct mf_screen *, bool show);
static void
unhold(struct mf_screen *s) /* without the lock */
{
   if (!__atomic_load_n(&s->held.on, __ATOMIC_ACQUIRE))
      return;
   mtx_lock(&s->lock);
   end_held(s, false);
   mtx_unlock(&s->lock);
}
void
mf_wait(struct mf_screen *s, uint32_t number)
{
   if (number == s->last)
      unhold(s);
   if (done(s, number))
      return;
   const uint64_t t = os_time_get_nano();
   mf_hw_wait(s->hw, number);
   const uint64_t d = os_time_get_nano() - t;
   if (s->stats)
      s->ns += d;
   if (!s->threaded) /* else the driver's thread waits, not the program's */
      __atomic_fetch_add(&s->waited_ns, d, __ATOMIC_RELAXED);
}

/* Memory that is freed stays as it is until the GPU is done with everything it
 * has so far. */
static void
reclaim(struct mf_screen *s)
{
   unsigned k = 0;
   while (k < s->nfreed && done(s, s->freed[k].number)) {
      util_vma_heap_free(&s->heap, s->freed[k].addr, s->freed[k].bytes);
      k++;
   }
   if (k)
      memmove(s->freed, s->freed + k, (s->nfreed -= k) * sizeof *s->freed);
}
uint32_t
mf_alloc(struct mf_screen *s, uint32_t bytes)
{
   mtx_lock(&s->lock);
   reclaim(s);
   uint32_t a = util_vma_heap_alloc(&s->heap, align(bytes, 64), 64);
   if (!a && s->nfreed) {
      end_held(s, false);
      mf_wait(s, s->last);
      reclaim(s);
      a = util_vma_heap_alloc(&s->heap, align(bytes, 64), 64);
   }
   mtx_unlock(&s->lock);
   return a;
}
void
mf_free(struct mf_screen *s, uint32_t addr, uint32_t bytes)
{
   if (!addr)
      return;
   mtx_lock(&s->lock);
   bytes = align(bytes, 64);
   for (unsigned k = 0; k < MF_CMAPS; k++) {
      struct mf_cmap *e = &s->cmap[k];
      if (e->bytes && e->fb < addr + bytes && addr < e->fb + e->bytes)
         e->fb = e->bytes = 0; /* the memory is someone else's from now on */
   }
   reclaim(s);
   if (done(s, s->last))
      util_vma_heap_free(&s->heap, addr, bytes);
   else {
      if (s->nfreed == s->freed_room) {
         s->freed_room = s->freed_room ? 2 * s->freed_room : 256;
         s->freed = realloc(s->freed, s->freed_room * sizeof *s->freed);
      }
      s->freed[s->nfreed++] = (struct mf_freed){addr, bytes, s->last};
   }
   mtx_unlock(&s->lock);
}
static void
send(struct mf_screen *s, const uint32_t *w, unsigned n,
     bool last) /* with the lock */
{
   end_held(s, false);
   if (s->hw) {
      if (last)
         s->last = mf_hw_submit(s->hw, w, n);
      else
         mf_hw_part(s->hw, w, n);
      return;
   }
   const uint64_t t = s->stats ? os_time_get_nano() : 0;
   const int e = pnd_es2_run(s->gpu, w, n);
   if (e)
      fprintf(stderr, "pinedra: the GPU stopped with error %d\n", e);
   if (s->stats)
      s->ns += os_time_get_nano() - t;
   s->last += last;
}
/* The scaler's picture (PND_ES2_SCALER) is a texture, and that it is one shows only
 * at the swap, behind its frame's end. A second, empty frame would show it, but
 * the core prepares one frame while it draws another, so the empty one keeps the
 * next picture's vertices and triangles waiting until this one is drawn. So the
 * end of the frame waits, if its texture was the last picture: for the swap, which
 * sends it as the picture, or for anything else, which sends it as it was */
static void
end_held(struct mf_screen *s, bool show) /* with the lock */
{
   uint32_t w[6];
   if (!s->held.on)
      return;
   memcpy(w, s->held.w, sizeof w);
   if (show)
      w[5] &= ~((uint32_t)MF_OFFSCREEN << 16);
   __atomic_store_n(&s->held.on, false, __ATOMIC_RELEASE);
   s->last--; /* send() counts it */
   send(s, w, 6, true);
}
static bool
hold(struct mf_context *c, const uint32_t w[6]) /* with the lock */
{
   struct mf_screen *s = c->screen;
   const struct pipe_surface *p = c->fb.nr_cbufs ? c->fb.cbufs[0] : NULL;
   const struct mf_resource *r = p ? mf_resource(p->texture) : NULL;
   unsigned stride;
   if (!s->scaler || !r || r->dt || (r != s->scaled && s->scaler < 3) ||
       p->u.tex.level || p->u.tex.first_layer || c->fb.width != r->base.width0 ||
       c->fb.height != r->base.height0 || s->sync || s->trace)
      return false;
   s->held.at = mf_level(r, 0, 0, &stride);
   memcpy(s->held.w, w, sizeof s->held.w);
   s->last++;
   __atomic_store_n(&s->held.on, true, __ATOMIC_RELEASE);
   return true;
}
/* ---- clear maps (mf_driver.h, struct mf_cmap) ---- */
static void
cmap_forget(struct mf_screen *s, uint32_t a, uint32_t n,
            const struct mf_cmap *keep)
{
   for (unsigned k = 0; k < MF_CMAPS; k++) {
      struct mf_cmap *e = &s->cmap[k];
      if (e != keep && e->bytes && e->fb < a + n && a < e->fb + e->bytes)
         e->gen++;
   }
}
void
mf_cmap_forget(struct mf_screen *s, uint32_t a, uint32_t n)
{
   if (!s->cmaps || !n)
      return;
   mtx_lock(&s->lock);
   cmap_forget(s, a, n, NULL);
   mtx_unlock(&s->lock);
}
unsigned
mf_cmap_take(struct mf_screen *s, uint32_t fb, unsigned w, unsigned h,
             uint32_t stride)
{
   const uint32_t size = w | h << 16, n = stride * h;
   struct mf_cmap *e = NULL, *old = NULL;
   if (!s->cmaps)
      return 0;
   mtx_lock(&s->lock);
   for (unsigned k = 0; k < MF_CMAPS && !e; k++) {
      struct mf_cmap *q = &s->cmap[k];
      if (q->bytes && q->fb == fb && q->size == size && q->stride == stride)
         e = q;
      else if (q->map && (!old || q->used < old->used))
         old = q;
   }
   cmap_forget(s, fb, n, e); /* another target in the same memory */
   if (!e && (e = old)) {
      e->fb = fb;
      e->bytes = n;
      e->size = size;
      e->stride = stride;
      e->gen = e->sent + 1;
   }
   if (e)
      e->used = ++s->cmap_use;
   mtx_unlock(&s->lock);
   return e ? e - s->cmap + 1 : 0;
}
/* with the lock */
void
mf_cmap_sent(struct mf_context *c)
{
   struct mf_screen *s = c->screen;
   struct mf_cmap *e = c->cmap ? &s->cmap[c->cmap - 1] : NULL;
   if (e && c->ending[0] && e->fb == c->cmap_fb) {
      e->sent = c->cmap_gen;
      e->color = c->cmap_sent_color;
   }
}

/* The GPU has part of a context's frame, and another context comes with
 * commands. So that part becomes a frame by itself, and the rest one that
 * begins with its picture */
static void
cut(struct mf_screen *s)
{
   struct mf_context *c = s->partial;
   uint32_t w[6];
   if (!c)
      return;
   memcpy(w, c->ending, sizeof w);
   w[5] |= MF_OFFSCREEN << 16;
   if (c->cut)
      mf_split(w);
   send(s, w, 6, true);
   mf_cmap_sent(c);
   c->cut = c->again = true;
   s->partial = NULL;
}
/* PND_ES2_SYNC=1: waits for the frame, and adds up the core's clocks, of which it keeps
 * only the last frame's */
static void
wait_alone(struct mf_screen *s, uint32_t k)
{
   mf_wait(s, k);
   if (!s->hw || !s->stats)
      return;
   uint32_t frames, cycles;
   const uint64_t end = os_time_get_nano() + 2000000;
   do
      mf_hw_status(s->hw, &frames, &cycles);
   while (frames == s->clocks.frames && os_time_get_nano() < end);
   if (frames != s->clocks.frames) {
      s->clocks.sum += cycles;
      s->clocks.most = MAX2(s->clocks.most, cycles);
      s->clocks.n++;
   }
   s->clocks.frames = frames;
}
uint32_t
mf_run(struct mf_screen *s, const uint32_t *w, unsigned n)
{
   mtx_lock(&s->lock);
   s->runs++;
   cut(s);
   send(s, w, n, true);
   const uint32_t k = s->last;
   mtx_unlock(&s->lock);
   if (s->sync)
      wait_alone(s, k);
   return k;
}
static void
spoil(struct mf_screen
         *s) /* for the test: what another context may leave behind. Not 0x44,
                the offset of the window: all leave that at 0 */
{
   uint32_t w[9] = {0};
   for (unsigned r = 0; r < 0x48; r++)
      if (r != 0x44 && (r < 0x20 || r >= 0x40)) {
         w[0] = 1u << 24 | r;
         w[1] = 0x00010001;
         send(s, w, 2, false);
      }
   for (unsigned t = 0; t < 8; t++) {
      memset(w, 0, sizeof w);
      w[0] = 6u << 24 | t << 16;
      send(s, w, 9, false);
   }
}
uint32_t
mf_give(struct mf_context *c, bool last)
{
   static const uint8_t len[11] = {1, 2, 4, 1, 1, 3, 9, 4, 2, 3, 7};
   struct mf_screen *s = c->screen;
   mtx_lock(&s->lock);
   if (s->partial != c)
      cut(s);
   if (c->again) { /* the other context has changed the GPU's state: all that
                      was set so far, but not drawn again */
      for (unsigned i = 0, n; i < c->given; i += n) {
         const unsigned op = c->cmd[i] >> 24;
         n = len[op];
         if (op == 1 || op == 6 || op == 7)
            send(s, c->cmd + i, n, false);
      } /* SET_REG, BIND_TEXTURE, SET_FB */
      c->again = false;
   }
   if (last) {
      uint32_t w[6];
      memcpy(w, c->ending, sizeof w);
      if (c->cut)
         mf_split(w);
      s->runs++;
      send(s, c->cmd + c->given, c->ncmd - c->given, false);
      if (!hold(c, w))
         send(s, w, 6, true);
      mf_cmap_sent(c);
      s->partial = NULL;
   } else {
      send(s, c->cmd + c->given, c->ncmd - c->given, false);
      s->partial = c;
      if (s->parts < 0) {
         cut(s);
         spoil(s);
      }
   }
   c->given = c->ncmd;
   c->fresh = 0;
   const uint32_t k = s->last;
   mtx_unlock(&s->lock);
   if (last && s->sync)
      wait_alone(s, k);
   return k;
}

static const char *
name(struct pipe_screen *s)
{
   return "Pinedra GPU ES2";
}
static const char *
vendor(struct pipe_screen *s)
{
   return "Pinedra";
}
static const nir_shader_compiler_options options = {
   .fuse_ffma32 = true,
   .lower_bitops = true,
   .lower_fdiv = true,
   .lower_flrp32 = true,
   .force_indirect_unrolling = ~0,
   .lower_extract_byte = true,
   .lower_extract_word = true,
   .lower_insert_byte = true,
   .lower_insert_word = true,
   .lower_fdph = true,
   .lower_flrp64 = true,
   .lower_fmod = true,
   .lower_rotate = true,
   .lower_uniforms_to_ubo = true,
   .lower_vector_cmp = true,
   .use_interpolated_input_intrinsics = true,
};
static const void *
compiler_options(struct pipe_screen *s, enum pipe_shader_ir ir,
                 enum pipe_shader_type t)
{
   return &options;
}

static int
get_param(struct pipe_screen *s, enum pipe_cap c)
{
   switch (c) {
   case PIPE_CAP_NPOT_TEXTURES:
   case PIPE_CAP_BLEND_EQUATION_SEPARATE:
   case PIPE_CAP_POINT_SPRITE:
   case PIPE_CAP_TEXTURE_SWIZZLE:
   case PIPE_CAP_TGSI_TEXCOORD:
   case PIPE_CAP_TGSI_FS_COORD_ORIGIN_UPPER_LEFT:
   case PIPE_CAP_TGSI_FS_COORD_PIXEL_CENTER_HALF_INTEGER:
   case PIPE_CAP_VERTEX_COLOR_UNCLAMPED:
   case PIPE_CAP_FRAGMENT_COLOR_CLAMPED:
   case PIPE_CAP_GENERATE_MIPMAP:
   case PIPE_CAP_CLEAR_SCISSORED:
   case PIPE_CAP_MAX_RENDER_TARGETS:
   case PIPE_CAP_UMA:
   case PIPE_CAP_ACCELERATED:
   case PIPE_CAP_MAX_VIEWPORTS:
   case PIPE_CAP_OCCLUSION_QUERY:
   case PIPE_CAP_MIXED_FRAMEBUFFER_SIZES:
      return 1;
   case PIPE_CAP_GLSL_FEATURE_LEVEL:
   case PIPE_CAP_GLSL_FEATURE_LEVEL_COMPATIBILITY:
      return 120; /* SPEC 8 */
   case PIPE_CAP_USER_VERTEX_BUFFERS:
      return !mf_screen(s)
                 ->threaded; /* else Mesa copies them when the program calls */
   case PIPE_CAP_BUFFER_MAP_PERSISTENT_COHERENT:
      return mf_screen(s)->threaded;
   case PIPE_CAP_MAX_TEXTURE_2D_SIZE:
      return MF_MAX_SIZE;
   case PIPE_CAP_MAX_TEXTURE_CUBE_LEVELS:
      return MF_LEVELS;
   case PIPE_CAP_MAX_VARYINGS:
      return 8;
   case PIPE_CAP_MAX_VERTEX_ATTRIB_STRIDE:
      return 2048;
   case PIPE_CAP_CONSTANT_BUFFER_OFFSET_ALIGNMENT:
      return 16;
   case PIPE_CAP_MIN_MAP_BUFFER_ALIGNMENT:
      return 64;
   case PIPE_CAP_VENDOR_ID:
   case PIPE_CAP_DEVICE_ID:
      return 0xFFFFFFFF;
   case PIPE_CAP_FRAGMENT_SHADER_DERIVATIVES:
      return 1;
   case PIPE_CAP_VIDEO_MEMORY:
      return mf_screen(s)->size >> 20;
   case PIPE_CAP_PCI_GROUP:
   case PIPE_CAP_PCI_BUS:
   case PIPE_CAP_PCI_DEVICE:
   case PIPE_CAP_PCI_FUNCTION:
   case PIPE_CAP_SHAREABLE_SHADERS:
   case PIPE_CAP_FRAGMENT_SHADER_TEXTURE_LOD:
   case PIPE_CAP_MAX_TEXTURE_3D_LEVELS:
   case PIPE_CAP_PREFER_BLIT_BASED_TEXTURE_TRANSFER:
      return 0;
   default:
      return u_pipe_screen_get_param_defaults(s, c);
   }
}

static int
get_shader_param(struct pipe_screen *s, enum pipe_shader_type t,
                 enum pipe_shader_cap c)
{
   if (t != PIPE_SHADER_VERTEX && t != PIPE_SHADER_FRAGMENT)
      return 0;
   switch (c) {
   case PIPE_SHADER_CAP_PREFERRED_IR:
      return PIPE_SHADER_IR_NIR;
   case PIPE_SHADER_CAP_SUPPORTED_IRS:
      return 1 << PIPE_SHADER_IR_NIR | 1 << PIPE_SHADER_IR_TGSI;
   case PIPE_SHADER_CAP_INTEGERS:
   case PIPE_SHADER_CAP_FP16:
   case PIPE_SHADER_CAP_INT16:
      return 0;
   default:
      break;
   }
   if (t == PIPE_SHADER_VERTEX)
      switch (c) { /* run by the draw module */
      case PIPE_SHADER_CAP_MAX_INPUTS:
         return 16;
      case PIPE_SHADER_CAP_MAX_CONST_BUFFER_SIZE:
         return 256 * 16;
      case PIPE_SHADER_CAP_MAX_CONST_BUFFERS:
         return 1;
      case PIPE_SHADER_CAP_MAX_TEXTURE_SAMPLERS:
      case PIPE_SHADER_CAP_MAX_SAMPLER_VIEWS:
      case PIPE_SHADER_CAP_MAX_SHADER_BUFFERS:
      case PIPE_SHADER_CAP_MAX_SHADER_IMAGES:
         return 0;
      default:
         return draw_get_shader_param_no_llvm(t, c);
      }
   switch (c) {
   case PIPE_SHADER_CAP_MAX_INSTRUCTIONS:
   case PIPE_SHADER_CAP_MAX_ALU_INSTRUCTIONS:
   case PIPE_SHADER_CAP_MAX_TEX_INSTRUCTIONS:
   case PIPE_SHADER_CAP_MAX_TEX_INDIRECTIONS:
      return 1024;
   case PIPE_SHADER_CAP_MAX_INPUTS:
      return 10; /* 8 varyings, gl_FragCoord, gl_FrontFacing */
   case PIPE_SHADER_CAP_MAX_OUTPUTS:
      return 1;
   case PIPE_SHADER_CAP_MAX_CONST_BUFFER_SIZE:
      return 64 * 16;
   case PIPE_SHADER_CAP_MAX_CONST_BUFFERS:
      return 1;
   case PIPE_SHADER_CAP_MAX_TEMPS:
      return 256; /* before registers are assigned */
   case PIPE_SHADER_CAP_MAX_TEXTURE_SAMPLERS:
   case PIPE_SHADER_CAP_MAX_SAMPLER_VIEWS:
      return MF_UNITS;
   case PIPE_SHADER_CAP_MAX_UNROLL_ITERATIONS_HINT:
      return 64;
   default:
      return 0;
   }
}

static float
get_paramf(struct pipe_screen *s, enum pipe_capf c)
{
   switch (c) {
   case PIPE_CAPF_MAX_LINE_WIDTH:
   case PIPE_CAPF_MAX_LINE_WIDTH_AA:
   case PIPE_CAPF_MAX_POINT_WIDTH:
   case PIPE_CAPF_MAX_POINT_WIDTH_AA:
      return 255;
   case PIPE_CAPF_MAX_TEXTURE_LOD_BIAS:
      return 16;
   default:
      return 0;
   }
}

static bool
format_check(struct pipe_screen *s, enum pipe_format f,
             enum pipe_texture_target t, unsigned samples, unsigned storage,
             unsigned bind)
{
   uint8_t fmt, cpp;
   const struct util_format_description *d = util_format_description(f);
   if (samples > 1 || storage > 1 || !d)
      return false;
   if (t == PIPE_BUFFER)
      return d->layout == UTIL_FORMAT_LAYOUT_PLAIN &&
             !(bind & (PIPE_BIND_RENDER_TARGET | PIPE_BIND_SAMPLER_VIEW));
   if (t != PIPE_TEXTURE_2D && t != PIPE_TEXTURE_CUBE && t != PIPE_TEXTURE_RECT)
      return false;
   if (bind &
       (PIPE_BIND_VERTEX_BUFFER | PIPE_BIND_INDEX_BUFFER | PIPE_BIND_LINEAR))
      return false;
   if (mf_is_depth(f))
      return !(bind & (PIPE_BIND_RENDER_TARGET | PIPE_BIND_DISPLAY_TARGET)) &&
             t != PIPE_TEXTURE_CUBE;
   if (bind & PIPE_BIND_DEPTH_STENCIL || !mf_gpu_format(f, &fmt, &cpp))
      return false;
   if (f == PIPE_FORMAT_R8G8B8A8_SRGB && !mf_screen(s)->astc)
      return false;
   if (util_format_is_compressed(f))
      return !(bind & (PIPE_BIND_RENDER_TARGET | PIPE_BIND_DISPLAY_TARGET |
                       PIPE_BIND_SCANOUT | PIPE_BIND_BLENDABLE));
   if (bind & (PIPE_BIND_DISPLAY_TARGET | PIPE_BIND_SCANOUT) &&
       (cpp != 4 || f == PIPE_FORMAT_R8G8B8A8_UNORM ||
        f == PIPE_FORMAT_R8G8B8A8_SRGB))
      return false; /* the screen reads BGRA */
   return (fmt <= FMT_4444 && !util_format_is_srgb(f)) ||
          !(bind & (PIPE_BIND_RENDER_TARGET |
                    PIPE_BIND_BLENDABLE)); /* Mesa draws to sRGB textures as to
                                              plain ones */
}

static bool
format_ok(struct pipe_screen *s, enum pipe_format f, enum pipe_texture_target t,
          unsigned samples, unsigned storage, unsigned bind)
{
   bool ok = format_check(s, f, t, samples, storage, bind);
   if (!ok && mf_screen(s)->debug &&
       bind & (PIPE_BIND_RENDER_TARGET | PIPE_BIND_DEPTH_STENCIL))
      fprintf(stderr, "pinedra: refused %s, target %d, %u samples, use %x\n",
              util_format_short_name(f), t, samples, bind);
   return ok;
}

/* The core shows a picture where it lies: that of a frame that is not
   OFFSCREEN. This is the picture's last frame (sent), or else one that draws
   nothing. Such a one costs time: its end waits for the frame before, and only
   then the core begins with the next picture's triangles. The next picture is
   drawn elsewhere, since the screen goes on reading this one. A window in a
   framebuffer of its own (mf_frame() in mf_resource.c) always gets such a
   frame: it names the whole framebuffer, and with PND_240P every second line
   of 640 x 480. */
static void
screen(struct mf_screen *s, struct mf_resource *t, uint32_t sent)
{
   unsigned stride, width = t->base.width0, height = t->base.height0;
   uint32_t a = mf_level(t, 0, 0, &stride);
   if (t->frame_w) {
      a = mf_frame_start(t, a), width = t->frame_w, height = t->frame_h;
      if (s->half && width == 640 && height == 480)
         height /= 2, stride *= 2;
   }
   const uint32_t w[5] = {7u << 24, a, width | height << 16, stride, 4u << 24};
   const uint32_t before = s->picture;
   s->picture = sent ? sent : mf_run(s, w, 5);
   refresh_frame_sent(a, s->picture);
   const int n = s->interval;
   /* The GPU is one picture behind the program, and without vertical sync two:
      it sets up a picture's triangles while it draws the one before, so with
      only one behind it has nothing to set up while the program prepares the
      next (PND_ES2_AHEAD) */
   mf_wait(s, n == 0 && s->ahead > 1 ? s->earlier : before);
   s->earlier = before;
   /* not in order for a program that places its pictures itself with
      pnd_es2_wait_before_refresh: one picture finished ahead of its refresh
      would keep each one after it back by a refresh. The newest finished is
      shown then, whole as before: the pictures still take turns */
   mf_hw_in_order(s->hw, n > 0 && !refresh_paced());
   if (n > 0) {
      const uint64_t t = os_time_get_nano();
      mf_hw_vsync(s->hw, n);
      if (!s->threaded)
         __atomic_fetch_add(&s->waited_ns, os_time_get_nano() - t,
                            __ATOMIC_RELAXED);
   }
   mf_rate_tick();
   mf_hw_shown(s->hw, width, height,
               stride);
   if (!s->overflow && mf_hw_overflow(s->hw)) {
      s->overflow = true;
      fprintf(stderr,
              "pinedra: the bin heap was too small, triangles are missing\n");
   }
   t->shown = !t->dt;
   if (n == 0) { /* no vertical sync: no other places, so the next frame draws
                    into this one while the screens show it. The core does not
                    hold back a frame for its framebuffer's being on the screen
                    when it is the one shown (core_top.sv, fb_hold), so frames
                    come as fast as they are drawn, and the screen shows tiles
                    of two of them (tearing). In turn they waited until neither
                    screen showed the next one: about 120 a second at most */
      if (!t->shown)
         t->blank = true;
      return;
   }
   for (int k = 0; k < 2; k++)
      if (!t->other[k]) {
         const uint32_t m = mf_alloc(s, t->bytes);
         if (!m)
            return;
         if (t->frame_w) /* the borders black */
            memset(s->mem + m, 0, t->bytes);
         t->other[k] = m + t->frame_off;
      }
   if (t->shown)
      return; /* the program may read it again: it moves in begin() */
   mf_turn(t);
   t->blank = true;
   /* the next picture draws into the framebuffer of the one before last: in
      a framebuffer of its own (frame_w) the core does not hold it while a
      screen shows it (mf_hw_leave), so here it waits for the screen to take a
      later one. With the frames in order that is the next refresh at most.
      HDMI while the vertical sync follows the analog screen is not followed */
   if (t->frame_w) {
      const uint64_t t0 = os_time_get_nano();
      if (mf_hw_leave(s->hw, mf_frame_start(t, t->addr))) {
         const uint64_t d = os_time_get_nano() - t0;
         if (!s->threaded)
            __atomic_fetch_add(&s->waited_ns, d, __ATOMIC_RELAXED);
         if (s->stats)
            fprintf(stderr,
                    "pinedra picture %llu: %.2f ms for its framebuffer to "
                    "leave the screen\n",
                    (unsigned long long)s->shown, d / 1e6);
      }
   }
}

/* is the open frame, the window's, only a texture that the scaler can show: that,
   and the frame is not drawn; or the window */
static struct mf_resource *
instead(struct mf_screen *s, struct mf_context *c, struct mf_resource *t)
{
   if (!s->scaler || t->frame_w || !c || !c->open || t->used != c->seq ||
       !c->whole ||
       c->draws != 1 || c->given || !c->full_color || !c->fb.nr_cbufs ||
       !c->fb.cbufs[0] || c->fb.cbufs[0]->texture != &t->base)
      return t;
   struct mf_resource *r = c->whole;
   mf_forget(c);
   t->blank = true;
   return r;
}

/* PND_ES2_GRAB=n: every nth picture of 32-bit pixels, once drawn, to
   PND_ES2_GRAB_DIR (default /tmp/pnd_grab) as NNNNN.argb: width and height
   (32 bits each), then its rows of 0xAARRGGBB, for measuring how well pictures
   compress */
static void
grab(struct mf_screen *s, struct mf_resource *t)
{
   unsigned st;
   const unsigned w = t->base.width0, h = t->base.height0;
   const uint32_t a = mf_level(t, 0, 0, &st);
   char name[512];
   mf_wait(s, t->busy);
   snprintf(name, sizeof name, "%s/%05u.argb",
            debug_get_option("PND_ES2_GRAB_DIR", "/tmp/pnd_grab"), s->grabs);
   FILE *f = fopen(name, "wb");
   if (!f)
      return;
   const uint32_t size[2] = {w, h};
   fwrite(size, 4, 2, f);
   for (unsigned y = 0; y < h; y++)
      fwrite(s->mem + a + y * st, 4, w, f);
   fclose(f);
}

static struct mf_resource *
finish_picture(struct mf_screen *s, struct mf_context *c,
               struct pipe_resource *r, bool shown)
{
   struct mf_resource *t = mf_resource(r);
   if (shown)
      t = instead(s, c, t);
   uint32_t sent = 0;
   if (c && c->open && t->used == c->seq) {
      const unsigned w = r->width0, h = r->height0;
      c->show = s->hw && shown && !s->trace && !t->frame_w && c->fb.nr_cbufs &&
                c->fb.cbufs[0] && c->fb.cbufs[0]->texture == r &&
                c->fb.width == w && c->fb.height == h && w <= MF_MAX_SIDE &&
                h <= MF_MAX_SIDE &&
                DIV_ROUND_UP(w, 32) * DIV_ROUND_UP(h, 32) <=
                   MF_MAX_TILES; /* not one that mf_flush() draws in pieces */
      if (shown && c->fb.zsbuf && c->fb.nr_cbufs && c->fb.cbufs[0] &&
          c->fb.cbufs[0]->texture == r)
         c->depth_dead = true; /* EGL: after the swap depth and stencil are
                                  undefined */
      mf_flush(c);
      if (c->show)
         sent = c->arena_busy[c->turn];
      c->show = false;
   }
   if (shown) {
      unsigned stride;
      const bool scaled = !t->dt;
      mtx_lock(&s->lock);
      if (s->held.on) {
         const bool it = scaled && s->held.at == mf_level(t, 0, 0, &stride);
         end_held(s, it);
         if (it)
            sent = s->last;
      }
      s->scaled = scaled ? t : NULL;
      mtx_unlock(&s->lock);
   }
   if (s->grab > 0 && shown && t->cpp == 4 && ++s->grabs % s->grab == 0)
      grab(s, t);
   if (shown) { /* mf_verts.c goes by them, with and without PND_ES2_STATS */
      s->shown++;
      s->large = s->verts_ask && r->width0 * r->height0 >= MF_LARGE;
   }
   if (s->stats && shown) { /* one line a picture: what it cost */
      static struct pnd_es2_stats o, none;
      const struct pnd_es2_stats *g = s->hw ? &none : pnd_es2_get_stats(s->gpu);
      uint64_t now = os_time_get_nano();
      fprintf(stderr,
              "pinedra picture %llu: %.1f ms, waited %.1f ms, %llu parts, %llu "
              "triangles, %llu quads, %llu pixels, %llu instructions, %llu "
              "tiles kept, %llu found by their signature\n",
              (unsigned long long)s->shown, (now - s->last_show) / 1e6,
              s->ns / 1e6, (unsigned long long)s->runs,
              (unsigned long long)(g->triangles - o.triangles),
              (unsigned long long)(g->quads - o.quads),
              (unsigned long long)(g->pixels - o.pixels),
              (unsigned long long)(g->instructions - o.instructions),
              (unsigned long long)(g->kept - o.kept),
              (unsigned long long)(g->same - o.same));
      o = *g;
      if (s->hw) { /* the core counts its own clocks: those of the last frame
                      it finished, and how many it finished since the line
                      before */
         static uint32_t frames0;
         uint32_t frames, cycles;
         mf_hw_status(s->hw, &frames, &cycles);
         fprintf(stderr,
                 "pinedra gpu %llu: %u frames finished, the last in %.2f ms\n",
                 (unsigned long long)s->shown, frames - frames0, cycles / 1e5);
         frames0 = frames;
         if (s->clocks.n) {
            fprintf(stderr,
                    "pinedra gpu %llu, one part at a time: %u parts in %.2f ms, the "
                    "longest %.2f ms\n",
                    (unsigned long long)s->shown, s->clocks.n, s->clocks.sum / 1e5,
                    s->clocks.most / 1e5);
            s->clocks.sum = s->clocks.most = s->clocks.n = 0;
         }
      }
      if (c && s->verts) {
#define SINCE(X) (c->gv.X - c->gv_said.X)
         fprintf(stderr,
                 "pinedra vertices %llu: %llu draws by the GPU, %llu corners; "
                 "by the CPU %llu for GL_EQUAL%s, %llu indexed constants, %llu "
                 "other programs, %llu new, changed or few\n",
                 (unsigned long long)s->shown, SINCE(draws), SINCE(corners),
                 SINCE(equal), c->exact ? " (all)" : "", SINCE(indexed),
                 SINCE(program), SINCE(rest));
         if (s->passes && c->again_)
            fprintf(stderr,
                    "pinedra passes %llu: left to the CPU, draws (corners): few vertices "
                    "%llu (%llu), too deep %llu (%llu), attributes %llu (%llu), a list "
                    "of their own %llu (%llu), else %llu (%llu)\n",
                    (unsigned long long)s->shown, SINCE(left[0]), SINCE(left_corners[0]),
                    SINCE(left[1]), SINCE(left_corners[1]), SINCE(left[2]),
                    SINCE(left_corners[2]), SINCE(left[3]), SINCE(left_corners[3]),
                    SINCE(left[4]), SINCE(left_corners[4]));
#undef SINCE
         c->gv_said = c->gv;
      }
      s->last_show = now;
      s->ns = s->runs = 0;
   }
   if (s->hw && shown)
      screen(s, t, sent);
   return t;
}
static void
on_screen(struct mf_screen *s, struct mf_context *c, struct pipe_resource *r)
{
   finish_picture(s, c, r, true);
}

static void
show(struct pipe_screen *ps, struct pipe_context *pipe, struct pipe_resource *r,
     unsigned level, unsigned layer, void *drawable, struct pipe_box *box)
{
   struct mf_screen *s = mf_screen(ps);
   struct mf_resource *t = mf_resource(r);
   unsigned stride;
   if (!t->dt)
      return;
   if (s->hw && box) /* the program's swap, in its own thread */
      refresh_swap_called();
   if (s->hw && box && mf_thread_later(pipe, r, on_screen))
      return;
   if (s->hw && !box && pipe && s->threaded) {
      pipe->flush(pipe, NULL, 0);
      return;
   } /* comes before each swap: nothing to wait for */
   if (pipe && s->threaded)
      pipe = threaded_context_unwrap_sync(pipe);
   t = finish_picture(s, pipe ? mf_context(pipe) : NULL, r, box || !s->hw);
   if (s->hw)
      return; /* without a box it is only a glFlush */
   const uint8_t *a = s->mem + mf_level(t, 0, 0, &stride);
   const unsigned k = r->width0 / t->base.width0; /* above 1: the scaler's part */
   t = mf_resource(r);
   uint8_t *d = s->winsys->displaytarget_map(s->winsys, t->dt, PIPE_MAP_WRITE);
   for (unsigned y = 0; d && y < r->height0; y++)
      if (k == 1)
         memcpy(d + y * t->dt_stride, a + y * stride, r->width0 * 4);
      else
         for (unsigned x = 0; x < r->width0; x++)
            memcpy(d + y * t->dt_stride + 4 * x,
                   a + y / k * stride + x / k * 4, 4);
   if (d)
      s->winsys->displaytarget_unmap(s->winsys, t->dt);
   s->winsys->displaytarget_display(s->winsys, t->dt, drawable, box);
}

/* a fence is the number of a submission */
static void
fence_ref(struct pipe_screen *s, struct pipe_fence_handle **p,
          struct pipe_fence_handle *f)
{
   *p = f;
}
static bool
fence_finish(struct pipe_screen *s, struct pipe_context *c,
             struct pipe_fence_handle *f, uint64_t t)
{
   const uint32_t k = (uintptr_t)f;
   unhold(mf_screen(s));
   if (t)
      mf_wait(mf_screen(s), k);
   return done(mf_screen(s), k);
}
static uint64_t
timestamp(struct pipe_screen *s)
{
   return os_time_get_nano();
}

static void
destroy(struct pipe_screen *ps)
{
   struct mf_screen *s = mf_screen(ps);
   mf_wait(s, s->last);
   reclaim(s);
   free(s->freed);
   util_vma_heap_finish(&s->heap);
   mtx_destroy(&s->lock);
   slab_destroy_parent(&s->transfers);
   util_idalloc_mt_fini(&s->buffer_ids);
   if (s->stats)
      fprintf(stderr, "pinedra: %llu upload buffers took the memory of an earlier one\n", s->spared);
   for (unsigned k = 0; k < ARRAY_SIZE(s->spares); k++)
      align_free(s->spares[k]);
   simple_mtx_destroy(&s->spare_lock);
   if (s->hw) {
      if (!s->overflow && mf_hw_overflow(s->hw))
         fprintf(stderr,
                 "pinedra: the bin heap was too small, triangles are missing\n");
      mf_hw_close(s->hw);
   } else {
      pnd_es2_free(s->gpu);
      os_free_aligned(s->mem);
   }
   if (s->winsys->destroy)
      s->winsys->destroy(s->winsys);
   if (the_screen == s)
      the_screen = NULL;
   FREE(s);
}

/* A shader that does not fit fails to link, so that the program can use
 * another. (Texture formats that need extra instructions are only known when it
 * draws.) */
static char *
finalize(struct pipe_screen *s, void *nir)
{
   if (((struct nir_shader *)nir)->info.stage != MESA_SHADER_FRAGMENT)
      return NULL;
   const struct tgsi_token *t = nir_to_tgsi(nir_shader_clone(NULL, nir), s);
   struct mf_key key;
   struct mf_prog p;
   char *error = NULL;
   memset(&key, 0, sizeof key);
   for (int i = 0; i < 8; i++)
      for (int k = 0; k < 4; k++)
         key.swz[i][k] = k;
   if (mf_compile(t, &key, &p))
      mf_prog_free(&p);
   else if (asprintf(&error, "pinedra cannot run this fragment shader: %s\n",
                     p.error) < 0)
      error = NULL;
   if (error && mf_screen(s)->debug) {
      fputs(error, stderr);
      tgsi_dump(t, 0);
   }
   tgsi_free_tokens(t);
   return error;
}

#ifndef PND_ES2_MODEL
#define HOME "hw"
#else
#define HOME "model"
#endif
/* The vertical sync, as the GL core's driver has it (driver/src/glue.c,
   pnd_gl_swap_interval): Pinedra Collection's PND_VSYNC over the program's
   interval, and a fixed frame rate's (PND_HZ, mf_rate.c) over both unless
   PND_VSYNC=0 (swap_rule.h); below 0, adaptive, is 1; at most 4 */
static int
interval(int asked)
{
   const int n = pnd_swap_rule(asked, getenv("PND_VSYNC"), mf_rate_hz());
   return n < 0 ? 1 : n > 4 ? 4 : n;
}
/* For SDL's "pinedra" video driver (SDL_GL_SetSwapInterval), found with
   dlsym once EGL has loaded this driver (Mesa loads it RTLD_GLOBAL): the
   refreshes a picture waits for from the next one on, in the driver's thread
   where it goes to the screen. PND_ES2_VSYNC gives it until then */
PUBLIC void
pnd_es2_swap_interval(int asked)
{
   if (the_screen)
      the_screen->interval = interval(asked);
}
/* Whether the core is gone and the program was asked to end, as the GL core's
   driver says with pnd_gl_core_gone: SDL's audio driver asks (SDL_mraudio.c)
   and then stops writing into the ring that the next core plays. A name of its
   own: a program can have libGL.so.1 loaded as well, which never opened the
   device on this core and so never says so */
PUBLIC int
pnd_es2_core_gone(void)
{
   return mf_hw_gone();
}
/* A game's own lines in MiSTer's OSD: the table of them and the two calls are
   the GL core's driver's (driver/src/osd.c), which reads the core's words
   through this. Without a core (the C model) it has the choices of the game's
   start */
int
pnd_osd_word(int which, uint64_t *w)
{
   if (!the_screen || !the_screen->hw)
      return 0;
   return mf_hw_osd(the_screen->hw, which, w);
}
PUBLIC int
pnd_es2_osd_value(const char *name)
{
   return pnd_gl_osd_value(name);
}
PUBLIC int
pnd_es2_osd_pressed(const char *name)
{
   return pnd_gl_osd_pressed(name);
}
/* When the screen refreshes, and when a picture was swapped, finished and
   shown (its number: the program's swaps, from 1): the GL core's driver's code
   (driver/src/refresh.c, pinedra.h says what the calls give), which knows the
   core's counts from the device layer the two drivers share. Its thread runs
   only once one of them was called. Without a core (the C model) they give 0 */
PUBLIC int
pnd_es2_refresh_info(uint64_t *last_ns, uint32_t *period_ns, uint64_t *count)
{
   return pnd_gl_refresh_info(last_ns, period_ns, count);
}
PUBLIC int
pnd_es2_frame_info(uint32_t frame, void *times)
{
   return pnd_gl_frame_info(frame, times);
}
PUBLIC int
pnd_es2_wait_before_refresh(uint32_t usec)
{
   return pnd_gl_wait_before_refresh(usec);
}

struct pipe_screen *
mf_create_screen(struct sw_winsys *w)
{
   struct mf_screen *s = CALLOC_STRUCT(mf_screen);
   if (!s)
      return NULL;
   s->size = debug_get_num_option("PND_ES2_MB", 256) << 20;
   s->debug = debug_get_bool_option("PND_ES2_DEBUG", false);
   s->stats = debug_get_bool_option("PND_ES2_STATS", false);
   s->interval = interval(debug_get_num_option("PND_ES2_VSYNC", 1));
   s->sync = debug_get_bool_option("PND_ES2_SYNC", false);
   s->ahead = debug_get_num_option("PND_ES2_AHEAD", 2);
   s->trace = debug_get_num_option("PND_ES2_TRACE", 0);
   s->dump = debug_get_num_option("PND_ES2_DUMP", -1);
   s->grab = debug_get_num_option("PND_ES2_GRAB", 0);
   s->plain = debug_get_num_option("PND_ES2_PLAIN", 1);
   s->direct = strcmp(debug_get_option("PND_ES2_VS", ""), "check")
                  ? debug_get_num_option("PND_ES2_DIRECT", 1)
                  : 0;
   s->less = debug_get_num_option("PND_ES2_LESS", 0);
   s->help = debug_get_num_option("PND_ES2_HELP", 1);
   s->sprites = debug_get_bool_option("PND_ES2_SPRITES", false);
   s->clip = debug_get_bool_option("PND_ES2_CLIP", true);
   s->dedup = debug_get_num_option("PND_ES2_DEDUP", 2);
   s->winsys = w;
   /* PND_ES2_GPU: hw, the core in the FPGA or nothing; model, the C model. Else
    * the core on a MiSTer, and the model elsewhere */
   const char *which = debug_get_option("PND_ES2_GPU", HOME), *why = "";
   uint32_t base = 4096;
   struct mf_hw_info i;
   if (strcmp(which, "model")) {
      s->hw = mf_hw_open(&i, &why);
      if (!s->hw) {
         fprintf(stderr, "pinedra: no GPU: %s\n", why);
         FREE(s);
         return NULL;
      }
      s->mem = i.mem;
      s->size = i.size;
      base = i.base;
   } else {
      s->mem = os_malloc_aligned(s->size, 4096);
      if (s->mem)
         memset(s->mem, 0, s->size);
      s->gpu = s->mem ? pnd_es2_new(s->mem, s->size) : NULL;
      if (!s->gpu) {
         os_free_aligned(s->mem);
         FREE(s);
         return NULL;
      }
   }
   s->astc = debug_get_bool_option(
      "PND_ES2_ASTC",
      true); /* Mesa offers ASTC once R8G8B8A8_SRGB is there, and decodes it on
                the CPU: 0.6 to 0.9 s for 1024 x 1024 on the Cortex-A9 */
   s->minmax =
      !s->hw ||
      i.level >=
         4; /* GL_MIN and GL_MAX blending: equation 3, from level 4 on */
   s->dot = debug_get_bool_option("PND_ES2_DOT", true) &&
            (!s->hw || i.level >= 3); /* use the core's dot product */
   s->early = debug_get_bool_option("PND_ES2_EARLY", true) &&
              (!s->hw || i.level >= 7); /* texels before the program */
   s->link = debug_get_bool_option(
      "PND_ES2_LINK", true); /* varyings without the components that are equal */
   s->pack = debug_get_bool_option("PND_ES2_PACK", true) &&
             (!s->hw || i.level >= 9); /* varyings that share registers */
   s->narrow = debug_get_bool_option("PND_ES2_NARROW", true) &&
               (!s->hw || i.level >= 8); /* one clock a quad for an instruction
                                            that writes one component or two */
   s->grey = s->narrow && (!s->hw || i.level >= 10); /* and for a grey END */
   s->verts = !s->hw || i.level >= 11
                 ? debug_get_num_option("PND_ES2_VERTS", 1)
                 : 0; /* vertex programs on the GPU */
   s->again = debug_get_bool_option("PND_ES2_AGAIN", true); /* GL_EQUAL passes take the first one's positions */
   s->passes = s->again && s->verts && debug_get_bool_option("PND_ES2_PASSES", true);
   s->verts_ask = s->verts && !debug_get_option("PND_ES2_VERTS", NULL);
   s->parts = debug_get_num_option(
      "PND_ES2_PARTS",
      !s->hw || i.level >= 3
         ? 200
         : 0); /* give the GPU a frame in parts of at least so many triangles.
                  0: whole frames; below 0, a test: cut the frame at every part.
                  Cores of level 2 may write status words over a state in the
                  middle of a frame */
   s->threaded = debug_get_bool_option("PND_ES2_THREAD", false);
   s->scaler = debug_get_num_option("PND_ES2_SCALER", 0);
   s->area = debug_get_num_option("PND_SAFE", s->hw ? mf_hw_area(s->hw) : 0);
   s->half = debug_get_num_option("PND_240P", 0) > 0;
   s->wide = debug_get_bool_option("PND_WIDE", true);
   s->portrait = debug_get_bool_option("PND_PORTRAIT", true);
   slab_create_parent(&s->transfers, sizeof(struct threaded_transfer), 16);
   util_idalloc_mt_init_tc(&s->buffer_ids);
   s->spare = debug_get_bool_option("PND_ES2_SPARE", true);
   simple_mtx_init(&s->spare_lock, mtx_plain);
   mtx_init(&s->lock, mtx_plain);
   util_vma_heap_init(&s->heap, base, s->hw ? s->size : s->size - 4096);
   s->heap.alloc_high = false;
   /* the GPU skips tiles that hold the clear's colour already (level 5) */
   s->cmaps = debug_get_bool_option("PND_ES2_CMAP", true) &&
              (!s->hw || i.level >= 5);
   /* and tiles that memory holds already, by a signature of each (level 6):
      2,048 of 32 bits after the map's bits */
   s->sigs = s->cmaps && debug_get_bool_option("PND_ES2_SIGS", true) &&
             (!s->hw || i.level >= 6);
   for (unsigned k = 0; k < MF_CMAPS && s->cmaps; k++)
      s->cmap[k].map = mf_alloc(s, s->sigs ? 256 + 8192 : 256);
   struct pipe_screen *b = &s->base;
   b->destroy = destroy;
   b->get_name = name;
   b->get_vendor = vendor;
   b->get_device_vendor = vendor;
   b->get_param = get_param;
   b->get_shader_param = get_shader_param;
   b->get_paramf = get_paramf;
   b->is_format_supported = format_ok;
   b->get_compiler_options = compiler_options;
   b->finalize_nir = finalize;
   b->context_create = mf_create_context;
   b->flush_frontbuffer = show;
   b->fence_reference = fence_ref;
   b->fence_finish = fence_finish;
   b->get_timestamp = timestamp;
   mf_init_screen_resources(b);
   mf_overlay_init(b);
   the_screen = s;
   return b;
}
