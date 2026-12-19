/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* Pinedra's performance overlay (driver/src/hud_core.c, the GL driver's) over
   the program's picture at each swap: the frame rate, the frame's time, the
   CPU's, the driver thread's and the GPU's, a graph of the last frames; PND_HUD
   or Pinedra Collection's Performance overlay (all.cfg's overlay=) for its
   games, Alt + Print Screen to step it. hud_core.c builds the quads and the
   graph's picture; they are drawn here, the way Mesa's own HUD draws
   (hud_context.c): the frontend calls pnd_overlay at eglSwapBuffers with its
   cso context, before the frame is flushed (hook.py, drisw.c), and the state
   the overlay sets is saved and put back through it.

   The framebuffer is the window's colour and depth, as the program's own is at
   the swap: then set_fb (mf_context.c) finds it the same and the quads join the
   frame that is open, without depth or stencil. One draw for the panels and the
   text, with a texture of the font, one for the graph's picture. */
#include <stdio.h>
#include <time.h>
#include <unistd.h>
#include <sys/syscall.h>
#include "cso_cache/cso_context.h"
#include "frontend/api.h"
#include "tgsi/tgsi_ureg.h"
#include "util/u_box.h"
#include "util/u_inlines.h"
#include "util/u_memory.h"
#include "util/u_sampler.h"
#include "util/u_simple_shaders.h"
#include "util/u_upload_mgr.h"
#include "hud_core.h"
#include "mf_driver.h"
#include "mf_hw.h"

struct mf_overlay {
   void *vs, *fs;
   enum pipe_format rgba; /* the textures' format, R8G8B8A8 or B8G8R8A8 */
   struct pipe_resource *font, *graph;
   struct pipe_sampler_view *font_view, *graph_view;
   int graph_w, graph_h;
};

enum { FLOATS = 10 }; /* a vertex: position (4), colour (4), texture (2) */

/* what the overlay is told: hud_in, and the screen it asks */
struct probe {
   hud_in in;
   struct mf_screen *s;
};

static double
clock_us(clockid_t c)
{
   struct timespec t;
   return clock_gettime(c, &t) ? -1 : t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}

/* the program's thread calls eglSwapBuffers: its CPU time is its own clock's.
 * The driver's thread (PND_ES2_THREAD) by its id, as hud.c takes the game's
 * thread's. The waits: for the GPU and the screen in mf_wait() and screen()
 * without the thread, for the thread in mf_thread_later() with it */
static void
sample(hud_in *in)
{
   struct mf_screen *s = ((struct probe *)in)->s;
   const int tid = __atomic_load_n(&s->thread_tid, __ATOMIC_RELAXED);
   in->game_cpu_us = clock_us(CLOCK_THREAD_CPUTIME_ID);
   in->drv_cpu_us =
      s->threaded && tid > 0
         ? clock_us((clockid_t)((~(unsigned)tid << 3) | 6))
         : -1;
   in->wait_us =
      __atomic_load_n(&s->waited_ns, __ATOMIC_RELAXED) / 1e3;
   in->wait_mod32 = 0;
   in->game_tid = (int)syscall(SYS_gettid);
}

static struct pipe_resource *
texture(struct pipe_context *p, enum pipe_format f, int w, int h)
{
   const struct pipe_resource t = {.target = PIPE_TEXTURE_2D,
                                   .format = f,
                                   .width0 = w,
                                   .height0 = h,
                                   .depth0 = 1,
                                   .array_size = 1,
                                   .bind = PIPE_BIND_SAMPLER_VIEW,
                                   .usage = PIPE_USAGE_DEFAULT};
   return p->screen->resource_create(p->screen, &t);
}
static struct pipe_sampler_view *
view(struct pipe_context *p, struct pipe_resource *r)
{
   struct pipe_sampler_view t;
   u_sampler_view_default_template(&t, r, r->format);
   return p->create_sampler_view(p, r, &t);
}
/* RGBA pixels, W x H, into R in its format */
static void
upload(struct pipe_context *p, struct pipe_resource *r, const uint8_t *px,
       int w, int h)
{
   uint8_t *bgra = NULL;
   if (r->format == PIPE_FORMAT_B8G8R8A8_UNORM && (bgra = malloc(w * h * 4))) {
      for (int i = 0; i < w * h; i++) {
         bgra[4 * i] = px[4 * i + 2], bgra[4 * i + 1] = px[4 * i + 1];
         bgra[4 * i + 2] = px[4 * i], bgra[4 * i + 3] = px[4 * i + 3];
      }
      px = bgra;
   }
   struct pipe_box b;
   u_box_2d(0, 0, w, h, &b);
   p->texture_subdata(p, r, 0, PIPE_MAP_WRITE, &b, px, w * 4, 0);
   free(bgra);
}

/* the texel times the vertex's colour (GL's MODULATE, as hud.c draws) */
static void *
fragment(struct pipe_context *p)
{
   struct ureg_program *u = ureg_create(PIPE_SHADER_FRAGMENT);
   if (!u)
      return NULL;
   struct ureg_src col = ureg_DECL_fs_input(u, TGSI_SEMANTIC_GENERIC, 0,
                                            TGSI_INTERPOLATE_PERSPECTIVE),
                   tc = ureg_DECL_fs_input(u, TGSI_SEMANTIC_GENERIC, 1,
                                           TGSI_INTERPOLATE_PERSPECTIVE),
                   smp = ureg_DECL_sampler(u, 0);
   ureg_DECL_sampler_view(u, 0, TGSI_TEXTURE_2D, TGSI_RETURN_TYPE_FLOAT,
                          TGSI_RETURN_TYPE_FLOAT, TGSI_RETURN_TYPE_FLOAT,
                          TGSI_RETURN_TYPE_FLOAT);
   struct ureg_dst out = ureg_DECL_output(u, TGSI_SEMANTIC_COLOR, 0),
                   t = ureg_DECL_temporary(u);
   ureg_TEX(u, t, TGSI_TEXTURE_2D, tc, smp);
   ureg_MUL(u, out, ureg_src(t), col);
   ureg_END(u);
   return ureg_create_shader_and_destroy(u, p);
}

static struct mf_overlay *
make(struct pipe_context *p)
{
   static const enum tgsi_semantic names[3] = {
      TGSI_SEMANTIC_POSITION, TGSI_SEMANTIC_GENERIC, TGSI_SEMANTIC_GENERIC};
   static const unsigned index[3] = {0, 0, 1};
   struct mf_overlay *o = CALLOC_STRUCT(mf_overlay);
   uint8_t *a = malloc(HUD_TEX_W * HUD_TEX_H),
           *px = malloc(HUD_TEX_W * HUD_TEX_H * 4);
   if (!o || !a || !px)
      goto bad;
   o->rgba = p->screen->is_format_supported(p->screen,
                                            PIPE_FORMAT_R8G8B8A8_UNORM,
                                            PIPE_TEXTURE_2D, 0, 0,
                                            PIPE_BIND_SAMPLER_VIEW)
                ? PIPE_FORMAT_R8G8B8A8_UNORM
                : PIPE_FORMAT_B8G8R8A8_UNORM;
   o->vs = util_make_vertex_passthrough_shader(p, 3, names, index, false);
   o->fs = fragment(p);
   /* the font: white, its alpha the glyphs' (GL_ALPHA in hud.c) */
   hud_font_pixels(a);
   for (int i = 0; i < HUD_TEX_W * HUD_TEX_H; i++)
      px[4 * i] = px[4 * i + 1] = px[4 * i + 2] = 255, px[4 * i + 3] = a[i];
   o->font = texture(p, o->rgba, HUD_TEX_W, HUD_TEX_H);
   if (!o->vs || !o->fs || !o->font)
      goto bad;
   upload(p, o->font, px, HUD_TEX_W, HUD_TEX_H);
   o->font_view = view(p, o->font);
   free(a);
   free(px);
   if (o->font_view)
      return o;
   fprintf(stderr, "pinedra: no overlay (no view of its texture)\n");
   return o; /* kept, so that it is not made again at every swap */
bad:
   fprintf(stderr, "pinedra: no overlay (its shaders or texture)\n");
   free(a);
   free(px);
   return o;
}

/* a sampler view of ours, through whichever context made it */
static void
drop_view(struct pipe_sampler_view **v)
{
   pipe_sampler_view_reference(v, NULL);
}

void
mf_overlay_free(struct mf_context *c)
{
   struct mf_overlay *o = c->overlay;
   if (!o)
      return;
   c->overlay = NULL;
   if (o->fs)
      c->base.delete_fs_state(&c->base, o->fs);
   if (o->vs)
      c->base.delete_vs_state(&c->base, o->vs);
   drop_view(&o->font_view);
   drop_view(&o->graph_view);
   pipe_resource_reference(&o->font, NULL);
   pipe_resource_reference(&o->graph, NULL);
   FREE(o);
}

/* the graph's picture into its texture: made anew when its size changes */
static void
graph(struct pipe_context *p, struct mf_overlay *o)
{
   int w, h, fresh;
   const uint8_t *px = hud_graph(&w, &h, &fresh);
   if (!px)
      return;
   if (w != o->graph_w || h != o->graph_h || !o->graph_view) {
      drop_view(&o->graph_view);
      pipe_resource_reference(&o->graph, NULL);
      o->graph_w = o->graph_h = 0;
      if (!(o->graph = texture(p, o->rgba, w, h)))
         return;
      upload(p, o->graph, px, w, h);
      if (!(o->graph_view = view(p, o->graph)))
         return;
      o->graph_w = w, o->graph_h = h;
   } else if (fresh)
      upload(p, o->graph, px, w, h);
}

static struct pipe_surface *
surface(struct pipe_context *p, struct pipe_resource *r)
{
   struct pipe_surface t = {.format = r->format};
   return p->create_surface(p, r, &t);
}

static void
overlay(struct pipe_screen *ps, struct st_context_iface *st,
        struct cso_context *cso, struct pipe_resource *color,
        struct pipe_resource *depth)
{
   struct mf_screen *s = mf_screen(ps);
   struct probe pr = {.in = {.dev = s->hw ? mf_hw_dev(s->hw) : NULL,
                             .swap_interval = 1,
                             .sample = sample},
                      .s = s};
   hud_keys(pr.in.dev);
   if (!color || !hud_begin(&pr.in))
      return;
   const unsigned w = color->width0, h = color->height0;
   if (!hud_build(w, h))
      return;
   struct pipe_context *p = st->pipe;
   struct mf_context *c = mf_unwrap(p);
   struct mf_overlay *o = c->overlay ? c->overlay : (c->overlay = make(p));
   if (!o || !o->font_view)
      return;
   const hud_vtx *v;
   const uint16_t *ix;
   int font_n, n = hud_quads(&v, &ix, &font_n);
   graph(p, o);
   if (!o->graph_view)
      n = font_n; /* without the graph's picture, the rest */

   /* the vertices, in clip coordinates: the window's top left at (-1, -1),
    * which the viewport below puts at its first row, the top of the picture */
   struct pipe_resource *vb = NULL;
   unsigned offset = 0;
   float *f = NULL;
   u_upload_alloc(p->stream_uploader, 0, n * FLOATS * 4, 16, &offset, &vb,
                  (void **)&f);
   if (!vb)
      return;
   for (int i = 0; i < n; i++, f += FLOATS) {
      const hud_vtx *q = &v[ix[i]];
      f[0] = q->x * 2 / w - 1, f[1] = q->y * 2 / h - 1, f[2] = 0, f[3] = 1;
      for (int k = 0; k < 4; k++)
         f[4 + k] = q->c[k] / 255.0f;
      f[8] = q->u, f[9] = q->v;
   }
   u_upload_unmap(p->stream_uploader);

   cso_save_state(cso, CSO_BIT_FRAMEBUFFER | CSO_BIT_SAMPLE_MASK |
                          CSO_BIT_MIN_SAMPLES | CSO_BIT_BLEND |
                          CSO_BIT_DEPTH_STENCIL_ALPHA |
                          CSO_BIT_FRAGMENT_SHADER | CSO_BIT_FRAGMENT_SAMPLERS |
                          CSO_BIT_RASTERIZER | CSO_BIT_VIEWPORT |
                          CSO_BIT_STREAM_OUTPUTS | CSO_BIT_GEOMETRY_SHADER |
                          CSO_BIT_TESSCTRL_SHADER | CSO_BIT_TESSEVAL_SHADER |
                          CSO_BIT_VERTEX_SHADER | CSO_BIT_VERTEX_ELEMENTS |
                          CSO_BIT_PAUSE_QUERIES | CSO_BIT_RENDER_CONDITION);
   struct pipe_framebuffer_state fb = {.width = w, .height = h, .nr_cbufs = 1};
   fb.cbufs[0] = surface(p, color);
   fb.zsbuf = depth ? surface(p, depth) : NULL;
   const struct pipe_viewport_state vp = {
      .scale = {0.5f * w, 0.5f * h, 0.5f},
      .translate = {0.5f * w, 0.5f * h, 0.5f},
      .swizzle_x = PIPE_VIEWPORT_SWIZZLE_POSITIVE_X,
      .swizzle_y = PIPE_VIEWPORT_SWIZZLE_POSITIVE_Y,
      .swizzle_z = PIPE_VIEWPORT_SWIZZLE_POSITIVE_Z,
      .swizzle_w = PIPE_VIEWPORT_SWIZZLE_POSITIVE_W};
   const struct pipe_rasterizer_state rs = {.half_pixel_center = 1,
                                            .bottom_edge_rule = 1,
                                            .depth_clip_near = 1,
                                            .depth_clip_far = 1,
                                            .cull_face = PIPE_FACE_NONE,
                                            .line_width = 1,
                                            .point_size = 1};
   const struct pipe_depth_stencil_alpha_state dsa = {0};
   struct pipe_blend_state blend = {0};
   blend.rt[0].blend_enable = 1;
   blend.rt[0].rgb_func = blend.rt[0].alpha_func = PIPE_BLEND_ADD;
   blend.rt[0].rgb_src_factor = blend.rt[0].alpha_src_factor =
      PIPE_BLENDFACTOR_SRC_ALPHA;
   blend.rt[0].rgb_dst_factor = blend.rt[0].alpha_dst_factor =
      PIPE_BLENDFACTOR_INV_SRC_ALPHA;
   blend.rt[0].colormask = PIPE_MASK_RGBA;
   struct cso_velems_state ve = {.count = 3};
   ve.velems[0].src_format = ve.velems[1].src_format =
      PIPE_FORMAT_R32G32B32A32_FLOAT;
   ve.velems[1].src_offset = 16;
   ve.velems[2].src_offset = 32;
   ve.velems[2].src_format = PIPE_FORMAT_R32G32_FLOAT;
   const struct pipe_vertex_buffer buf = {.stride = FLOATS * 4,
                                          .buffer_offset = offset,
                                          .buffer.resource = vb};
   struct pipe_sampler_state linear = {
      .wrap_s = PIPE_TEX_WRAP_CLAMP_TO_EDGE,
      .wrap_t = PIPE_TEX_WRAP_CLAMP_TO_EDGE,
      .wrap_r = PIPE_TEX_WRAP_CLAMP_TO_EDGE,
      .min_img_filter = PIPE_TEX_FILTER_LINEAR,
      .mag_img_filter = PIPE_TEX_FILTER_LINEAR,
      .min_mip_filter = PIPE_TEX_MIPFILTER_NONE,
      .normalized_coords = 1};
   struct pipe_sampler_state nearest = linear;
   nearest.min_img_filter = nearest.mag_img_filter = PIPE_TEX_FILTER_NEAREST;
   const struct pipe_sampler_state *font_smp[] = {&linear},
                                   *graph_smp[] = {&nearest};

   cso_set_framebuffer(cso, &fb);
   cso_set_sample_mask(cso, ~0);
   cso_set_min_samples(cso, 1);
   cso_set_depth_stencil_alpha(cso, &dsa);
   cso_set_rasterizer(cso, &rs);
   cso_set_viewport(cso, &vp);
   cso_set_stream_outputs(cso, 0, NULL, NULL);
   cso_set_tessctrl_shader_handle(cso, NULL);
   cso_set_tesseval_shader_handle(cso, NULL);
   cso_set_geometry_shader_handle(cso, NULL);
   cso_set_vertex_shader_handle(cso, o->vs);
   cso_set_fragment_shader_handle(cso, o->fs);
   cso_set_vertex_elements(cso, &ve);
   cso_set_render_condition(cso, NULL, false, 0);
   cso_set_blend(cso, &blend);
   cso_set_vertex_buffers(cso, 0, 1, &buf);
   p->set_sampler_views(p, PIPE_SHADER_FRAGMENT, 0, 1, 0, false,
                        &o->font_view);
   cso_set_samplers(cso, PIPE_SHADER_FRAGMENT, 1, font_smp);
   cso_draw_arrays(cso, PIPE_PRIM_TRIANGLES, 0, font_n);
   if (n > font_n) {
      p->set_sampler_views(p, PIPE_SHADER_FRAGMENT, 0, 1, 0, false,
                           &o->graph_view);
      cso_set_samplers(cso, PIPE_SHADER_FRAGMENT, 1, graph_smp);
      cso_draw_arrays(cso, PIPE_PRIM_TRIANGLES, font_n, n - font_n);
   }
   cso_restore_state(cso, CSO_UNBIND_FS_SAMPLERVIEW0 |
                             CSO_UNBIND_VERTEX_BUFFER0);
   st->invalidate_state(st, ST_INVALIDATE_FS_SAMPLER_VIEWS |
                               ST_INVALIDATE_VERTEX_BUFFERS);
   pipe_surface_reference(&fb.cbufs[0], NULL);
   pipe_surface_reference(&fb.zsbuf, NULL);
   pipe_resource_reference(&vb, NULL);
}

void
mf_overlay_init(struct pipe_screen *ps)
{
   ps->pnd_overlay = overlay;
}
