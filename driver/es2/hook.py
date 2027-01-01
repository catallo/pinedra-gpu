#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-3.0-only
# Copyright (C) 2026 Grant McNaught. Part of the ES2 profile's Mesa driver (driver/es2).
"""Adds the driver to a Mesa 21.3.9 tree, next to softpipe (meson option gallium-drivers=pinedra; at run time
GALLIUM_DRIVER=pinedra), with the changes it needs in Mesa itself. hook.py MESA_DIR. Each change is made once."""

import sys

R = sys.argv[1] + "/"


def put(f, after, text):
    s = open(R + f).read()
    if text in s:
        return
    assert s.count(after) == 1, (f, after)
    open(R + f, "w").write(s.replace(after, after + text))


put("meson_options.txt", "'lima', 'zink', 'd3d12', 'asahi', 'crocus'", ", 'pinedra'")
put(
    "meson.build",
    "with_gallium_softpipe = gallium_drivers.contains('swrast')\n",
    "with_gallium_pinedra = gallium_drivers.contains('pinedra')\n",
)
put(
    "src/gallium/meson.build",
    "else\n  driver_swrast = declare_dependency()\nendif\n",
    "if with_gallium_pinedra\n  subdir('drivers/pinedra')\nelse\n  driver_pinedra = declare_dependency()\nendif\n",
)
put("src/gallium/targets/dri/meson.build", "    driver_swrast, driver_r300,", " driver_pinedra,")
# the vertical sync's interval for SDL's "pinedra" video driver and the core's
# going for its audio driver (mf_screen.c), found by name once EGL loaded us
put("src/gallium/targets/dri/dri.sym", "\t\t__driDriverGetExtensions*;\n", "\t\tpnd_es2_swap_interval;\n\t\tpnd_es2_core_gone;\n")
# a game's own lines in MiSTer's OSD, for the game itself (mf_screen.c)
put("src/gallium/targets/dri/dri.sym", "\t\tpnd_es2_core_gone;\n", "\t\tpnd_es2_osd_value;\n\t\tpnd_es2_osd_pressed;\n")
# and the screen's refreshes (pnd_es2_refresh_info and the two beside it)
put("src/gallium/targets/dri/dri.sym", "\t\tpnd_es2_osd_pressed;\n", "\t\tpnd_es2_refresh_info;\n\t\tpnd_es2_frame_info;\n\t\tpnd_es2_wait_before_refresh;\n")
H = "src/gallium/auxiliary/target-helpers/sw_helper.h"
put(
    H,
    '#ifdef GALLIUM_SOFTPIPE\n#include "softpipe/sp_public.h"\n#endif\n',
    '\n#ifdef GALLIUM_PINEDRA\n#include "pinedra/mf_public.h"\n#endif\n',
)
put(
    H,
    "screen = softpipe_create_screen(winsys);\n#endif\n",
    '\n#if defined(GALLIUM_PINEDRA)\n   if (screen == NULL && strcmp(driver, "pinedra") == 0)\n      screen = mf_create_screen(winsys);\n#endif\n',
)

# Array indices on drivers without integers. Mesa 21.3.9 turns integer constants into floats before it takes array
# indices from them, so a[1] became a[0] when the shader also used 1 as a number; and it then computes indices of
# variable elements with integer additions of floats. First each index gets a constant of its own; afterwards the index
# arithmetic becomes float.
F = "src/gallium/auxiliary/nir/nir_to_tgsi.c"
put(
    F,
    '#include "util/debug.h"\n',
    r"""
static void
mf_own_index_constants(nir_shader *s)
{
   nir_foreach_function(f, s) {
      if (!f->impl) continue;
      nir_builder b; nir_builder_init(&b, f->impl);
      nir_foreach_block(block, f->impl) nir_foreach_instr_safe(instr, block) {
         nir_deref_instr *d = instr->type == nir_instr_type_deref ? nir_instr_as_deref(instr) : NULL;
         if (!d || d->deref_type != nir_deref_type_array || !nir_src_is_const(d->arr.index)) continue;
         b.cursor = nir_before_instr(instr);
         nir_instr_rewrite_src(instr, &d->arr.index, nir_src_for_ssa(nir_imm_int(&b, nir_src_as_int(d->arr.index))));
      }
   }
}

static void
mf_float_indices(nir_shader *s)
{
   nir_foreach_function(f, s) {
      if (!f->impl) continue;
      nir_builder b; nir_builder_init(&b, f->impl);
      nir_foreach_block(block, f->impl) nir_foreach_instr_safe(instr, block) {
         nir_alu_instr *a = instr->type == nir_instr_type_alu ? nir_instr_as_alu(instr) : NULL;
         if (!a || (a->op != nir_op_iadd && a->op != nir_op_imul && a->op != nir_op_ishl)) continue;
         b.cursor = nir_before_instr(instr);
         for (unsigned i = 0; i < 2; i++) if (nir_src_is_const(a->src[i].src)) {
            int v = nir_src_comp_as_int(a->src[i].src, a->src[i].swizzle[0]);
            nir_instr_rewrite_src(instr, &a->src[i].src, nir_src_for_ssa(nir_imm_float(&b, a->op == nir_op_ishl && i ? (float)(1 << v) : (float)v))); a->src[i].swizzle[0] = 0;
         }
         a->op = a->op == nir_op_iadd ? nir_op_fadd : nir_op_fmul;
      }
   }
}
""",
)
s = s0 = open(R + F).read()
for a, b in (
    (
        "   } else {\n      NIR_PASS_V(s, nir_lower_int_to_float);\n",
        "   } else {\n      mf_own_index_constants(s);\n      NIR_PASS_V(s, nir_lower_int_to_float);\n",
    ),
    (
        "   NIR_PASS_V(s, nir_lower_locals_to_regs);\n   NIR_PASS_V(s, nir_opt_dce);\n\n   if (debug)",
        "   NIR_PASS_V(s, nir_lower_locals_to_regs);\n   if (!native_integers) mf_float_indices(s);\n   NIR_PASS_V(s, nir_opt_dce);\n\n   if (debug)",
    ),
):
    if b not in s:
        assert s.count(a) == 1, (F, a)
        s = s.replace(a, b)
if s != s0:
    open(R + F, "w").write(s)


def change(f, a, b):
    s = open(R + f).read()
    if b in s:
        return
    assert s.count(a) == 1, (f, a)
    open(R + f, "w").write(s.replace(a, b))


# A MiSTer has no window system. There a pbuffer of the platforms surfaceless and device is the screen: eglSwapBuffers,
# which does nothing for pbuffers, gives it to the driver. flush_frontbuffer gets a box then, and none after a glFlush.
# The driver tells a finished picture from one in the making by that.
# Before the frame is flushed, a screen's pnd_overlay (Pinedra's performance overlay, below) draws over it.
change(
    "src/egl/main/eglapi.c",
    "   if (surf->Type != EGL_WINDOW_BIT)\n      RETURN_EGL_EVAL(disp, EGL_TRUE);\n\n   /* From the EGL 1.5 spec:\n    *\n    *    If eglSwapBuffers is called",
    "   if (surf->Type != EGL_WINDOW_BIT && !(surf->Type == EGL_PBUFFER_BIT && (disp->Platform == _EGL_PLATFORM_SURFACELESS || disp->Platform == _EGL_PLATFORM_DEVICE)))\n      RETURN_EGL_EVAL(disp, EGL_TRUE);\n\n   /* From the EGL 1.5 spec:\n    *\n    *    If eglSwapBuffers is called",
)
for p in "surfaceless", "device":
    VT = "static const struct dri2_egl_display_vtbl dri2_%s_display_vtbl = {\n" % p
    change(
        "src/egl/drivers/dri2/platform_%s.c" % p,
        VT,
        "static EGLBoolean\n"
        + p
        + "_swap_buffers(_EGLDisplay *disp, _EGLSurface *surf)\n{\n   struct dri2_egl_display *dri2_dpy = dri2_egl_display(disp);\n\n   if (dri2_dpy->swrast)\n"
        "      dri2_dpy->core->swapBuffers(dri2_egl_surface(surf)->dri_drawable);\n   return EGL_TRUE;\n}\n\n"
        + VT
        + "   .swap_buffers = "
        + p
        + "_swap_buffers,\n",
    )
change(
    "src/gallium/frontends/dri/drisw.c",
    "   ptex = drawable->textures[ST_ATTACHMENT_BACK_LEFT];\n\n   if (ptex) {\n      if (ctx->pp)\n",
    "   ptex = drawable->textures[ST_ATTACHMENT_BACK_LEFT];\n\n   if (!ptex && drawable->textures[ST_ATTACHMENT_FRONT_LEFT]) {       /* a pbuffer as the screen */\n      struct pipe_box all;\n      u_box_2d(0, 0, dPriv->w, dPriv->h, &all);\n"
    "      if (ctx->st->pipe->screen->pnd_overlay)\n"
    "         ctx->st->pipe->screen->pnd_overlay(ctx->st->pipe->screen, ctx->st, ctx->st->cso_context,\n"
    "                                            drawable->textures[ST_ATTACHMENT_FRONT_LEFT],\n"
    "                                            drawable->textures[ST_ATTACHMENT_DEPTH_STENCIL]);\n"
    "      ctx->st->flush(ctx->st, ST_FLUSH_FRONT, NULL, NULL, NULL);\n      drisw_present_texture(ctx->st->pipe, dPriv, drawable->textures[ST_ATTACHMENT_FRONT_LEFT], &all);\n      return;\n   }\n\n   if (ptex) {\n      if (ctx->pp)\n",
)

# Pinedra's performance overlay (mf_overlay.c) over the picture at eglSwapBuffers, as Mesa's own HUD is drawn for a
# window: a screen's pnd_overlay, which the driver sets, gets the frontend's cso context (the state it sets is saved and
# put back through it) and the pbuffer's colour and depth before the frame is flushed (the pbuffer's swap, above).
change(
    "src/gallium/include/pipe/p_screen.h",
    "struct pipe_screen {\n",
    "struct st_context_iface;\nstruct cso_context;\n\nstruct pipe_screen {\n"
    "   /** Pinedra's overlay at eglSwapBuffers, before the frame is flushed; NULL for other drivers */\n"
    "   void (*pnd_overlay)(struct pipe_screen *, struct st_context_iface *, struct cso_context *,\n"
    "                       struct pipe_resource *color, struct pipe_resource *depth);\n\n",
)

# On a PC the pbuffer of the platforms surfaceless and device has no loader that takes the picture (putImage, putImage2
# are NULL), and a swap there ended the program; it now goes on (the checks swap: tests/overlay.c).
change(
    "src/gallium/frontends/dri/drisw.c",
    "   loader->putImage(dPriv, __DRI_SWRAST_IMAGE_OP_SWAP,",
    "   if (loader->putImage) /* none for a pbuffer of surfaceless and device: nowhere to go */\n"
    "   loader->putImage(dPriv, __DRI_SWRAST_IMAGE_OP_SWAP,",
)
change(
    "src/gallium/frontends/dri/drisw.c",
    "   loader->putImage2(dPriv, __DRI_SWRAST_IMAGE_OP_SWAP,",
    "   if (loader->putImage2)\n"
    "   loader->putImage2(dPriv, __DRI_SWRAST_IMAGE_OP_SWAP,",
)

# OpenGL 2.1 wants occlusion queries and sRGB textures. The GPU does not count pixels: GL then reports 0 bits, and ES
# 2.0 programs, which cannot ask for the bits, get no queries. Textures are decoded when they are loaded, so a sampler
# cannot leave that out.
change(
    "src/mesa/main/queryobj.c",
    "   ctx->Const.QueryCounterBits.SamplesPassed = 64;",
    "   ctx->Const.QueryCounterBits.SamplesPassed = 0;",
)
change(
    "src/mesa/state_tracker/st_extensions.c",
    "      { o(ARB_occlusion_query2),             PIPE_CAP_OCCLUSION_QUERY                  },\n",
    "      /* pinedra: no ARB_occlusion_query2 */\n",
)
change(
    "src/mesa/state_tracker/st_extensions.c",
    "      { { o(EXT_texture_sRGB),\n          o(EXT_texture_sRGB_decode) },\n",
    "      { { o(EXT_texture_sRGB) },\n",
)

# Extensions that Mesa names whatever the driver can do, or that it takes for granted: the core writes no depth of a
# program's own, has no 3D textures, and clamps to a texture's edge where a border colour is asked for. Without their
# names a program takes its other way, instead of a shader that does not link or a wrong picture; in a shader the
# name's macro is gone too. The capabilities behind them stay: OpenGL 2.1 is not offered without the border.
F = "src/mesa/main/extensions_table.h"
s = s0 = open(R + F).read()
for name in (
    "ARB_texture_border_clamp",
    "EXT_frag_depth",
    "EXT_texture3D",
    "EXT_texture_border_clamp",
    "KHR_texture_compression_astc_sliced_3d",
    "OES_texture_3D",
    "OES_texture_border_clamp",
    "SGIS_texture_border_clamp",
):
    i = s.index("EXT(" + name + " ")
    j = s.index("\n", i)
    part = s[i:j].split(",")  # name, capability, the version of GLL, GLC, ES1 and ES2 it needs (x: never), year
    assert len(part) == 7, (F, name)
    s = s[:i] + ",".join(part[:2] + ["  x "] * 4 + part[6:]) + s[j:]
if s != s0:
    open(R + F, "w").write(s)

# The draw module's guard band, which leaves triangles that cross the viewport's sides to the GPU's scissor, works with
# GL's depth from -1 to 1 too; Mesa switches it off there as "not currently tested". The scenes test it.
change(
    "src/gallium/auxiliary/draw/draw_pt_post_vs.c",
    "   /* This combination not currently tested/in use:\n    */\n   if (!clip_halfz)\n      guard_band = FALSE;\n",
    "   /* pinedra: the guard band also with the full depth range */\n",
)

# Vertex data, copied one attribute at a time for all vertices. The generic code goes through two function pointers for
# each attribute of each vertex, and only x86 has anything faster.
F = "src/gallium/auxiliary/translate/translate_generic.c"
put(
    F,
    '#include "translate.h"\n',
    r"""
#if defined(__ARM_NEON) && defined(__arm__)
#include <arm_neon.h>
#define MF_COPY16(d, s) vst1q_u8((uint8_t *)(d), vld1q_u8((const uint8_t *)(s)))
#define MF_COPY8(d, s) vst1_u8((uint8_t *)(d), vld1_u8((const uint8_t *)(s)))
#else
#define MF_COPY16(d, s) memcpy(d, s, 16)
#define MF_COPY8(d, s) memcpy(d, s, 8)
#endif
""",
)
put(
    F,
    "/**\n * Fetch vertex attributes for 'count' vertices.\n */\n",
    r"""static ALWAYS_INLINE unsigned
mf_index(const void *elts, unsigned size, unsigned start, unsigned i, unsigned max)
{
   unsigned e = size == 4 ? ((const unsigned *)elts)[i] : size == 2 ? ((const uint16_t *)elts)[i] : start + i;
   return MIN2(e, max);
}

/* false: something here that is left to generic_run_one. size: bytes of an element, 0 without elements */
static ALWAYS_INLINE bool
mf_columns(struct translate_generic *tg, const void *elts, unsigned size, unsigned start, unsigned count, char *out)
{
   const unsigned os = tg->translate.key.output_stride;

   for (unsigned a = 0; a < tg->nr_attrib; a++) {
      const int n = tg->attrib[a].copy_size;
      if (tg->attrib[a].type != TRANSLATE_ELEMENT_NORMAL || tg->attrib[a].instance_divisor) return false;
      if (n == 4 || n == 8 || n == 12 || n == 16) continue;
      if (n >= 0 || tg->translate.key.element[a].output_format != PIPE_FORMAT_R32G32B32A32_FLOAT) return false;
   }
   for (unsigned a = 0; a < tg->nr_attrib; a++) {
      const uint8_t *in = tg->attrib[a].input_ptr, *s; char *d = out + tg->attrib[a].output_offset;
      const ptrdiff_t is = tg->attrib[a].input_stride; const unsigned max = tg->attrib[a].max_index; const float one = 1;
      const enum pipe_format f = tg->translate.key.element[a].input_format;
      #define EACH_VERTEX(x) for (unsigned i = 0; i < count; i++, d += os) { s = in + is * mf_index(elts, size, start, i, max); x }
      switch (tg->attrib[a].copy_size) {
      case 16: EACH_VERTEX(MF_COPY16(d, s);) break;
      case 12: EACH_VERTEX(MF_COPY8(d, s); memcpy(d + 8, s + 8, 4);) break;
      case 8: EACH_VERTEX(MF_COPY8(d, s);) break;
      case 4: EACH_VERTEX(memcpy(d, s, 4);) break;
      default:
         if (f == PIPE_FORMAT_R32G32B32_FLOAT) EACH_VERTEX(MF_COPY8(d, s); memcpy(d + 8, s + 8, 4); memcpy(d + 12, &one, 4);)
         else if (f == PIPE_FORMAT_R32G32_FLOAT) EACH_VERTEX(MF_COPY8(d, s); memset(d + 8, 0, 4); memcpy(d + 12, &one, 4);)
         else EACH_VERTEX(tg->attrib[a].fetch(d, s, 1);)
      }
      #undef EACH_VERTEX
   }
   return true;
}

""",
)
for name, size, elts in (
    ("generic_run_elts(", 4, "elts"),
    ("generic_run_elts16(", 2, "elts"),
    ("generic_run(", 0, "NULL"),
):
    s = open(R + F).read()
    i = s.index(name + "struct translate *translate,")
    j = s.index("   unsigned i;\n", i) + len("   unsigned i;\n")
    line = "\n   if (mf_columns(tg, %s, %d, %s, count, vert)) return;\n" % (elts, size, "start" if not size else "0")
    if not s[j:].startswith(line):
        open(R + F, "w").write(s[:j] + line + s[j:])

# Reference counts. Mesa puts a full barrier before and after every one, which is two dmb on ARMv7, about 12,000 in a picture
# of 250 draws. Counting up needs none (whoever counts has a reference already); counting down has to be seen after what was
# done with the object (release), and only the one who gets to 0 has to see all that (acquire), as in C++'s shared_ptr.
# Every p_atomic_inc and p_atomic_dec_zero in what we build is a reference count, a statistic or a stamp of one thread.
F = "src/util/u_atomic.h"
change(
    F,
    "#define p_atomic_dec_zero(v) (__atomic_sub_fetch((v), 1, __ATOMIC_ACQ_REL) == 0)\n"
    "#define p_atomic_inc(v) (void) __atomic_add_fetch((v), 1, __ATOMIC_ACQ_REL)\n",
    "#define p_atomic_dec_zero(v) __extension__({ \\\n"
    "   const int mf_zero = __atomic_sub_fetch((v), 1, __ATOMIC_RELEASE) == 0; \\\n"
    "   if (mf_zero) \\\n"
    "      __atomic_thread_fence(__ATOMIC_ACQUIRE); \\\n"
    "   mf_zero; \\\n"
    "})\n"
    "#define p_atomic_inc(v) (void) __atomic_add_fetch((v), 1, __ATOMIC_RELAXED) /* pinedra: hook.py */\n",
)
F = "src/gallium/auxiliary/util/u_inlines.h"
change(
    F,
    "         ASSERTED int count = p_atomic_inc_return(&src->count);\n         assert(count != 1); /* src had to be referenced */\n         debug_reference(src, get_desc, 1);",
    "         p_atomic_inc(&src->count); /* pinedra: without barriers, u_atomic.h */\n         debug_reference(src, get_desc, 1);",
)
change(
    F,
    "         int count = p_atomic_dec_return(&dst->count);\n         assert(count != -1); /* dst had to be referenced */\n         debug_reference(dst, get_desc, -1);\n         if (!count)\n",
    "         const bool last = p_atomic_dec_zero(&dst->count);\n         debug_reference(dst, get_desc, -1);\n         if (last)\n",
)
# and Mesa's small mutex: a barrier after taking it and one before giving it back
F = "src/util/simple_mtx.h"
change(
    F,
    "   uint32_t c;\n\n   c = __sync_val_compare_and_swap(&mtx->val, 0, 1);\n",
    "   uint32_t c = 0;\n\n   __atomic_compare_exchange_n(&mtx->val, &c, 1, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED);\n",
)
change(
    F,
    "   c = __sync_fetch_and_sub(&mtx->val, 1);\n",
    "   c = __atomic_fetch_sub(&mtx->val, 1, __ATOMIC_RELEASE);\n",
)
change(
    F,
    "      mtx->val = 0;\n      futex_wake(&mtx->val, 1);",
    "      __atomic_store_n(&mtx->val, 0, __ATOMIC_RELEASE);\n      futex_wake(&mtx->val, 1);",
)

# The cache of state objects (sampler, rasterizer, vertex layout ...) is asked some 850 times in such a picture. Its table had
# a prime number of buckets, and the Cortex-A9 divides in software: a power of two and a multiplication instead. And the states
# are compared here, word by word (they are 40 to 200 bytes, all of words, cso_construct_key), not by a call of memcmp.
F = "src/gallium/auxiliary/cso_cache/cso_hash.h"
change(
    F,
    "void cso_hash_init(struct cso_hash *hash);",
    "/* pinedra: the bucket of a key, without a division (hook.py) */\n"
    "#define MF_BUCKET(hash, key) (((key) * 0x9E3779B1u) >> (32 - (hash)->numBits))\n\n"
    "void cso_hash_init(struct cso_hash *hash);",
)
change(F, "&hash->buckets[akey % hash->numBuckets]", "&hash->buckets[MF_BUCKET(hash, akey)]")
F = "src/gallium/auxiliary/cso_cache/cso_hash.c"
change(F, "   return (1 << numBits) + prime_deltas[numBits];", "   return 1 << numBits; /* pinedra: hook.py */")
change(F, "&hash->buckets[h % hash->numBuckets]", "&hash->buckets[MF_BUCKET(hash, h)]")
change(F, "(node->key % a.d->numBuckets) + 1", "MF_BUCKET(a.d, node->key) + 1")
change(F, "&hash->buckets[node->key % hash->numBuckets]", "&hash->buckets[MF_BUCKET(hash, node->key)]")
F = "src/gallium/auxiliary/cso_cache/cso_cache.h"
change(
    F,
    "static inline unsigned\ncso_construct_key(",
    "/* pinedra: as cso_construct_key, the size is one of whole words (hook.py) */\n"
    "static inline bool\nmf_same_state(const void *a, const void *b, unsigned size)\n{\n"
    "   typedef unsigned __attribute__((may_alias, aligned(1))) word; /* glUniform's values may lie anywhere */\n"
    "   const word *x = (const word *)a, *y = (const word *)b;\n\n"
    "   for (unsigned i = 0; i < size / 4; i++)\n      if (x[i] != y[i])\n         return false;\n   return true;\n}\n\n"
    "static inline unsigned\ncso_construct_key(",
)
change(
    "src/gallium/auxiliary/cso_cache/cso_cache.c",
    "      if (!memcmp(iter_data, templ, size))\n",
    "      if (mf_same_state(iter_data, templ, size))\n",
)
change(
    "src/gallium/auxiliary/cso_cache/cso_context.c",
    "          !memcmp(templates[i], templates[last],\n                  sizeof(struct pipe_sampler_state))) {",
    "          mf_same_state(templates[i], templates[last],\n                        sizeof(struct pipe_sampler_state))) {",
)

# A program change made Mesa set the rasterizer state and the vertex arrays again, a tenth of the time of such a picture.
# In OpenGL ES 2.0 the first depends on the programs only by whether the vertex shader writes gl_PointSize and the
# fragment shader reads gl_PointCoord, the second only by which attributes the vertex shader reads. tests/states.c
F = "src/mesa/state_tracker/st_context.h"
put(F, "   unsigned last_num_vbuffers;\n", "   unsigned mf_raster_key, mf_array_key; /* pinedra: what the programs need of both (st_atom.c) */\n")
F = "src/mesa/state_tracker/st_context.c"
change(F, "      if (new_state & _NEW_PROGRAM)\n", "      if (new_state & _NEW_PROGRAM && ctx->API != API_OPENGLES2) /* pinedra: check_program_state() */\n")
F = "src/mesa/state_tracker/st_atom.c"
change(
    F,
    "      dirty |= ST_NEW_VIEWPORT;\n\n      if (ctx->Scissor.EnableFlags & u_bit_consecutive(0, num_viewports))\n         dirty |= ST_NEW_SCISSOR;\n   }\n",
    """      dirty |= ST_NEW_VIEWPORT;

      if (ctx->Scissor.EnableFlags & u_bit_consecutive(0, num_viewports))
         dirty |= ST_NEW_SCISSOR;
   }

   /* pinedra (hook.py): the rasterizer and the arrays only if the programs need others than the last ones */
   if (ctx->API == API_OPENGLES2 && !new_gp && !new_tep) {
      const unsigned raster = 1 | (new_fp && new_fp->info.inputs_read & VARYING_BIT_PNTC ? 2 : 0) |
                              (new_vp && new_vp->info.outputs_written & VARYING_BIT_PSIZ ? 4 : 0);
      const unsigned arrays = new_vp ? ((struct st_vertex_program *)new_vp)->vert_attrib_mask : 0;

      dirty &= ~(ST_NEW_RASTERIZER | ST_NEW_VERTEX_ARRAYS);
      if (st->mf_raster_key != raster)
         dirty |= ST_NEW_RASTERIZER;
      if (st->mf_array_key != arrays)
         dirty |= ST_NEW_VERTEX_ARRAYS;
      st->mf_raster_key = raster;
      st->mf_array_key = arrays;
   } else {
      dirty |= ST_NEW_RASTERIZER;
      st->mf_raster_key = 0, st->mf_array_key = ~0u;
   }
""",
)

# Each change of a texture made Mesa convert, look up and bind the sampler states of all units of the program, though most
# textures of a unit are filtered alike. mf_raw is what the sampler bound to each unit of the fragment shader was made from;
# the units whose texture has that need nothing. Not for the cases in which st_convert_sampler() uses more than that:
# integer and rectangle textures, a border colour, shadow comparison, a LOD bias of the unit, external textures, and
# OpenGL's seamless cube maps.
F = "src/mesa/state_tracker/st_context.h"
put(
    F,
    "   unsigned mf_raster_key, mf_array_key; /* pinedra: what the programs need of both (st_atom.c) */\n",
    "   struct pipe_sampler_state mf_raw[32]; /* pinedra: st_atom_sampler.c */\n   GLbitfield mf_raw_valid;\n",
)
F = "src/mesa/state_tracker/st_atom_sampler.c"
change(
    F,
    """/**
 * Update the gallium driver's sampler state for fragment, vertex or
 * geometry shader stage.
 */
""",
    """/* pinedra (hook.py): the units of the fragment shader whose sampler has to be bound, since what it is made from is not
 * what the bound one was made from; notes that. */
static GLbitfield
mf_samplers_changed(struct st_context *st, const struct gl_program *prog)
{
   const struct gl_context *ctx = st->ctx;
   GLbitfield mask = prog->SamplersUsed, changed = 0;

   if (ctx->Texture.CubeMapSeamless || prog->ExternalSamplersUsed) {
      st->mf_raw_valid = 0;
      return mask;
   }
   while (mask) {
      const int k = u_bit_scan(&mask);
      const struct gl_texture_unit *unit = &ctx->Texture.Unit[prog->SamplerUnits[k]];
      const struct gl_texture_object *tex = unit->_Current;
      const struct gl_sampler_object *samp = unit->Sampler ? unit->Sampler : &tex->Sampler;

      if (tex->_IsIntegerFormat || tex->Target == GL_TEXTURE_RECTANGLE_ARB || tex->Target == GL_TEXTURE_BUFFER ||
          samp->Attrib.IsBorderColorNonZero || samp->Attrib.CompareMode == GL_COMPARE_R_TO_TEXTURE ||
          unit->LodBiasQuantized != 0) {
         st->mf_raw_valid &= ~(1u << k);
         changed |= 1u << k;
      } else if (!(st->mf_raw_valid & 1u << k) ||
                 !mf_same_state(&st->mf_raw[k], &samp->Attrib.state, sizeof(st->mf_raw[k]))) {
         st->mf_raw[k] = samp->Attrib.state;
         st->mf_raw_valid |= 1u << k;
         changed |= 1u << k;
      }
   }
   return changed;
}

/**
 * Update the gallium driver's sampler state for fragment, vertex or
 * geometry shader stage.
 */
""",
)
change(
    F,
    "      return;\n   }\n\n   if (!samplers)\n      samplers = local_samplers;\n\n   num_samplers = util_last_bit(samplers_used);\n",
    """      return;
   }

   if (!samplers)
      samplers = local_samplers;

   num_samplers = util_last_bit(samplers_used);

   if (shader_stage == PIPE_SHADER_FRAGMENT) {
      /* pinedra: a unit left out here is NULL in states and keeps its sampler */
      samplers_used = mf_samplers_changed(st, prog);
      if (!samplers_used) {
         if (out_num_samplers)
            *out_num_samplers = num_samplers;
         return;
      }
      all_samplers = num_samplers;
      num_samplers = util_last_bit(samplers_used);
   }
""",
)
# the count of all units, which glBitmap and glDrawPixels use, not that of the changed ones
change(F, "   unsigned unit, num_samplers;\n   struct pipe_sampler_state local_samplers", "   unsigned unit, num_samplers, all_samplers = 0;\n   struct pipe_sampler_state local_samplers")
change(
    F,
    "num_samplers, states);\n\n   if (out_num_samplers)\n      *out_num_samplers = num_samplers;\n",
    "num_samplers, states);\n\n   if (out_num_samplers)\n      *out_num_samplers = MAX2(num_samplers, all_samplers);\n",
)

# The same comparison by words, without a call, where a glVertexAttribPointer, a glUniform or a change of program asks
# whether something is the same: a few words, for which memcmp took some 90 instructions.
F = "src/mesa/main/varray.c"
put(F, '#include "macros.h"\n', '#include "cso_cache/cso_cache.h" /* pinedra: mf_same_state() */\n')
change(
    F,
    "       !memcmp(&new_format, &array->Format, sizeof(new_format)))",
    "       mf_same_state(&new_format, &array->Format, sizeof(new_format)))",
)
F = "src/mesa/main/uniform_query.cpp"
put(F, '#include "util/bitscan.h"\n', '#include "cso_cache/cso_cache.h" /* pinedra: mf_same_state() */\n')
change(
    F,
    "      unsigned size = sizeof(storage[0]) * components * count * size_mul;\n\n      if (!memcmp(storage, values, size))\n"
    "         return false;\n\n      if (flush)\n",
    "      unsigned size = sizeof(storage[0]) * components * count * size_mul;\n\n      if (mf_same_state(storage, values, size))\n"
    "         return false;\n\n      if (flush)\n",
)
F = "src/mesa/state_tracker/st_program.c"
put(F, '#include "cso_cache/cso_context.h"\n', '#include "cso_cache/cso_cache.h" /* pinedra: mf_same_state() */\n')
for v in "v", "fpv":
    change(
        F,
        "      if (memcmp(&%s->key, key, sizeof(*key)) == 0) {" % v,
        "      if (mf_same_state(&%s->key, key, sizeof(*key))) {" % v,
    )
# glUseProgram asked after each of the program's shaders whether draws are valid now; once after all of them is enough
F = "src/mesa/main/shaderapi.c"
change(
    F,
    "void\n_mesa_use_program(struct gl_context *ctx, gl_shader_stage stage,\n",
    "/* pinedra (hook.py): true if the caller has to update what depends on it */\n"
    "static bool\nmf_use_program(struct gl_context *ctx, gl_shader_stage stage,\n",
)
change(
    F,
    "      _mesa_reference_program(ctx, target, prog);\n      _mesa_update_allow_draw_out_of_order(ctx);\n"
    "      _mesa_update_valid_to_render_state(ctx);\n      if (stage == MESA_SHADER_VERTEX)\n"
    "         _mesa_update_vertex_processing_mode(ctx);\n      return;\n   }\n\n}\n",
    "      _mesa_reference_program(ctx, target, prog);\n      if (stage == MESA_SHADER_VERTEX)\n"
    "         _mesa_update_vertex_processing_mode(ctx);\n      return true;\n   }\n   return false;\n}\n\n"
    "void\n_mesa_use_program(struct gl_context *ctx, gl_shader_stage stage,\n"
    "                  struct gl_shader_program *shProg, struct gl_program *prog,\n"
    "                  struct gl_pipeline_object *shTarget)\n{\n"
    "   if (mf_use_program(ctx, stage, shProg, prog, shTarget)) {\n      _mesa_update_allow_draw_out_of_order(ctx);\n"
    "      _mesa_update_valid_to_render_state(ctx);\n   }\n}\n",
)
change(
    F,
    "   for (int i = 0; i < MESA_SHADER_STAGES; i++) {\n      struct gl_program *new_prog = NULL;\n",
    "   bool changed = false; /* pinedra: hook.py */\n\n"
    "   for (int i = 0; i < MESA_SHADER_STAGES; i++) {\n      struct gl_program *new_prog = NULL;\n",
)
change(
    F,
    "      _mesa_use_program(ctx, i, shProg, new_prog, &ctx->Shader);\n   }\n",
    "      changed |= mf_use_program(ctx, i, shProg, new_prog, &ctx->Shader);\n   }\n   if (changed) {\n"
    "      _mesa_update_allow_draw_out_of_order(ctx);\n      _mesa_update_valid_to_render_state(ctx);\n   }\n",
)
change(
    F,
    "void\n_mesa_use_shader_program(struct gl_context *ctx,",
    "static bool\nmf_use_program(struct gl_context *ctx, gl_shader_stage stage, struct gl_shader_program *shProg,\n"
    "               struct gl_program *prog, struct gl_pipeline_object *shTarget);\n\n"
    "void\n_mesa_use_shader_program(struct gl_context *ctx,",
)

# OpenGL's fixed functions. Each change of a texture made Mesa derive the texture environment again, build the keys of the
# fragment and the vertex program and look both up, for the program it had in three draws of four (Quake 3). The fragment
# program depends on a texture by its target and format only (and by shadow comparison: never left out); what else it and
# the vertex program depend on Mesa marks in NewState (_NEW_FF_FRAG_PROGRAM, _NEW_FF_VERT_PROGRAM). mf_env_changed stays
# until a fragment program was looked up.
F = "src/mesa/main/mtypes.h"
change(
    F,
    "   struct gl_tex_env_combine_state *_CurrentCombine;\n};\n",
    "   struct gl_tex_env_combine_state *_CurrentCombine;\n\n"
    "   GLenum16 mf_mode, mf_format; /* pinedra (hook.py): what _EnvMode was derived from; mode 0: another combiner */\n"
    "   GLushort mf_target;\n};\n",
)
change(
    F,
    "   GLboolean CubeMapSeamless;\n\n   struct gl_texture_unit Unit[",
    "   GLboolean CubeMapSeamless;\n\n"
    "   GLboolean mf_env_changed; /* pinedra (hook.py): for the fixed functions' fragment program */\n\n"
    "   struct gl_texture_unit Unit[",
)
F = "src/mesa/main/texstate.c"
change(
    F,
    "   if (texUnit->_Current->Target == GL_TEXTURE_BUFFER)\n      return;\n",
    """   if (texUnit->_Current->Target == GL_TEXTURE_BUFFER)
      return;

   /* pinedra (hook.py): nothing to do for a texture of the last one's target and format */
   const struct gl_texture_object *tex = texUnit->_Current;
   const struct gl_sampler_object *samp = texUnit->Sampler ? texUnit->Sampler : &tex->Sampler;
   const GLenum mode = fftexUnit->EnvMode;
   if (mode != GL_COMBINE && mode != GL_COMBINE4_NV && samp->Attrib.CompareMode != GL_COMPARE_R_TO_TEXTURE) {
      GLenum base = tex->Image[0][tex->Attrib.BaseLevel]->_BaseFormat;
      if (base == GL_DEPTH_COMPONENT || base == GL_DEPTH_STENCIL_EXT)
         base = tex->Attrib.DepthMode;
      if (fftexUnit->mf_mode == mode && fftexUnit->mf_format == base && fftexUnit->mf_target == tex->TargetIndex &&
          fftexUnit->_CurrentCombine == &fftexUnit->_EnvMode)
         return;
      fftexUnit->mf_mode = mode;
      fftexUnit->mf_format = base;
      fftexUnit->mf_target = tex->TargetIndex;
   } else
      fftexUnit->mf_mode = 0;
   ctx->Texture.mf_env_changed = GL_TRUE;
""",
)
F = "src/mesa/main/state.c"
change(F, "static GLbitfield\nupdate_program(struct gl_context *ctx)\n{\n", "static GLbitfield\nupdate_program(struct gl_context *ctx, GLbitfield new_state)\n{\n")
change(F, "         new_prog_state |= update_program(ctx);\n", "         new_prog_state |= update_program(ctx, new_state);\n")
change(F, "      if (new_state & _NEW_PROGRAM)\n         update_program(ctx);\n", "      if (new_state & _NEW_PROGRAM)\n         update_program(ctx, new_state);\n")
change(
    F,
    "   const struct gl_program *prevCP = ctx->ComputeProgram._Current;\n",
    """   const struct gl_program *prevCP = ctx->ComputeProgram._Current;
   /* pinedra (hook.py): the fixed functions' programs that stay */
   const bool keepFP = prevFP && prevFP == ctx->FragmentProgram._TexEnvProgram && !ctx->Texture.mf_env_changed &&
                       !(new_state & (_NEW_PROGRAM | _NEW_BUFFERS | _NEW_FF_FRAG_PROGRAM));
   const bool keepVP = prevVP && prevVP == ctx->VertexProgram._TnlProgram &&
                       !(new_state & (_NEW_PROGRAM | _NEW_FF_VERT_PROGRAM));
   const uint64_t prevInputs = prevFP ? prevFP->info.inputs_read : 0;
""",
)
change(
    F,
    "   else if (ctx->FragmentProgram._MaintainTexEnvProgram) {\n",
    "   else if (ctx->FragmentProgram._MaintainTexEnvProgram && keepFP) {\n      /* pinedra: as it is */\n   }\n"
    "   else if (ctx->FragmentProgram._MaintainTexEnvProgram) {\n      ctx->Texture.mf_env_changed = GL_FALSE;\n",
)
change(
    F,
    "   else if (ctx->VertexProgram._MaintainTnlProgram) {\n",
    "   else if (ctx->VertexProgram._MaintainTnlProgram && keepVP && ctx->FragmentProgram._Current &&\n"
    "            ctx->FragmentProgram._Current->info.inputs_read == prevInputs) {\n      /* pinedra: as it is */\n   }\n"
    "   else if (ctx->VertexProgram._MaintainTnlProgram) {\n",
)

# The last state given to the cache of state objects: the same again is bound already, without a search (the rasterizer and
# the vertex layout, here and where a program's own vertex arrays are handled, u_vbuf).
F = "src/gallium/auxiliary/cso_cache/cso_context.c"
put(
    F,
    "   struct pipe_stencil_ref stencil_ref, stencil_ref_saved;\n",
    "\n   void *mf_raster, *mf_layout; /* pinedra (hook.py): made from the two below, the last ones asked for */\n"
    "   struct pipe_rasterizer_state mf_raster_of;\n   struct cso_velems_state mf_layout_of;\n",
)
change(
    F,
    "                                   const struct pipe_rasterizer_state *templ)\n{\n"
    "   unsigned key_size = sizeof(struct pipe_rasterizer_state);\n",
    "                                   const struct pipe_rasterizer_state *templ)\n{\n"
    "   if (ctx->rasterizer && ctx->rasterizer == ctx->mf_raster &&\n"
    "       mf_same_state(templ, &ctx->mf_raster_of, sizeof(*templ)))\n      return PIPE_OK;\n\n"
    "   unsigned key_size = sizeof(struct pipe_rasterizer_state);\n",
)
change(F, "   if (ctx->rasterizer != handle) {\n", "   ctx->mf_raster = handle;\n   ctx->mf_raster_of = *templ;\n   if (ctx->rasterizer != handle) {\n")
change(
    F,
    "   key_size = sizeof(struct pipe_vertex_element) * velems->count +\n              sizeof(unsigned);\n",
    "   key_size = sizeof(struct pipe_vertex_element) * velems->count +\n              sizeof(unsigned);\n"
    "   if (ctx->velements && ctx->velements == ctx->mf_layout && mf_same_state(velems, &ctx->mf_layout_of, key_size))\n"
    "      return;\n",
)
change(F, "   if (ctx->velements != handle) {\n", "   ctx->mf_layout = handle;\n   memcpy(&ctx->mf_layout_of, velems, key_size);\n   if (ctx->velements != handle) {\n")
F = "src/gallium/auxiliary/util/u_vbuf.c"
put(F, "   struct u_vbuf_elements *ve, *ve_saved;\n", "   struct u_vbuf_elements *mf_ve; /* pinedra (hook.py): made from mf_of, the last one asked for */\n   struct cso_velems_state mf_of;\n")
change(
    F,
    "              sizeof(unsigned);\n   hash_key = cso_construct_key((void*)velems, key_size);\n",
    "              sizeof(unsigned);\n   if (mgr->ve && mgr->ve == mgr->mf_ve && mf_same_state(velems, &mgr->mf_of, key_size))\n"
    "      return mgr->ve;\n   hash_key = cso_construct_key((void*)velems, key_size);\n",
)
change(F, "   assert(ve);\n\n   if (ve != mgr->ve)\n", "   assert(ve);\n   mgr->mf_ve = ve;\n   memcpy(&mgr->mf_of, velems, key_size);\n\n   if (ve != mgr->ve)\n")

# A glBitmap is drawn later, before the next draw, perhaps with other programs than it was called with. Textures that only
# the earlier fragment program has were left unset in the list for the driver, which ended the program.
change(
    "src/mesa/state_tracker/st_cb_bitmap.c",
    "      struct pipe_sampler_view *sampler_views[PIPE_MAX_SAMPLERS];\n",
    "      struct pipe_sampler_view *sampler_views[PIPE_MAX_SAMPLERS] = {NULL}; /* pinedra: hook.py */\n",
)
