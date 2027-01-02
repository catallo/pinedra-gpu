/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* TGSI fragment shaders to the core's programs (doc/SPEC_ES2.md 3). Follows
 * model/compile.py. */
#ifndef MF_COMPILE_H
#define MF_COMPILE_H
#include <stdbool.h>
#include <stdint.h>
struct tgsi_token;

/* Per sampler: swz 0..3 a texel's component, 4 zero, 5 one. wrap 1: s repeats,
   2: t, 4: s mirrored, 8: t mirrored, for textures that are not a power of two:
   the GPU can only clamp those. Linear filters do not see across the seam then.
 */
/* depth: the texture is a depth buffer, read as a colour: red has the high
 * byte, blue the low one. */
/* flag: uniform scalars with the value 0 or 1 in this draw, which choose
 * between two results: index * 4 + component + 1, and the value. The choice is
 * made here and not at each pixel. Or up to 32, the number of a loop's rounds,
 * which is then written out. */
#define MF_FLAGS 4
#define MF_VERSIONS                                                            \
   4 /* programs made for the values of flags, at most, for one shader */
/* q1: bit per sampler, the coordinates' q is 1 all over the draw: nothing to
 * divide by. */
/* ones: bit per varying, in the order of mf_prog.all: every component the
 * shader has of it is 1 all over the draw, as the colour of a plain sprite is. */
/* link: what the vertex shader makes of each varying, in the order of
 * mf_prog.all, three bits a component: 0 a value of its own; 1 to 3 the same as
 * component 0 to 2; 4 always 0, 5 always 1 (mf_links()) */
struct mf_key {
   uint16_t link[8];
   uint8_t swz[8][4], wrap[8], depth[8], q1, ones;
   int8_t face; /* gl_FrontFacing for the whole draw: culling leaves one side */
   bool dot, early, narrow; /* what the core has: a dot product; texels fetched
                               before the program; the fraction, and one clock a
                               quad for an instruction that writes one component
                               or two */
   bool pack; /* varyings share registers, one with a texel's coordinates too */
   bool grey; /* one clock too for the END of a colour whose r, g and b are one */
   bool no_alpha; /* nothing uses the colour's alpha: the target has none and the
                     blending does not read it */
   uint8_t full;  /* bit per sampler: the alpha of each of its texels is 1, whatever
                     swz makes of it */
   struct {
      uint16_t at, one;
   } flag[MF_FLAGS];
};
struct mf_scalar {
   bool imm;
   uint8_t comp;
   uint16_t index;
   float value;
}; /* a literal, or a component of CONST[0][index] times value */
struct mf_varying {
   uint8_t name, index, comps, from[4], sel[4];
}; /* TGSI semantic. comps are sent, each component sel of all[from] */
/* a vertex program's address register: floor(component bit of the attributes, as
 * in mf_prog.on, * the uniform scalar `scale` (~0: 1) * mul + add) */
enum { MF_ADDRS = 2 };
struct mf_addr {
   uint8_t bit;
   uint16_t scale;
   float mul, add;
};
struct mf_prog {
   uint32_t (*code)[4];
   struct mf_scalar (*slot)[4]; /* free() both */
   unsigned n, slots, regs, varyings;
   struct mf_varying var[8];
   uint16_t early; /* VARYING_SIZE's upper bits: registers that get a texel at
                     their varying's coordinates before the program, and in
                     bit 7 of each byte that the varying stays */
   bool kill, coord, face; /* var: those that are read */
   bool narrow; /* the first instruction takes one clock a quad */
   bool copies; /* the colour is what sampler 0 gives, unchanged */
   unsigned cost; /* 16 for each of the core's clocks a quad, loops as if passed
                     once, and 1 for each component sent */
   unsigned inputs;
   struct mf_varying
      all[8]; /* the shader's, the same for every key */
   /* vertex programs: var are the vertices' inputs, all's index the attribute.
    * affine: the clip position is a matrix times attributes, plus a constant;
    * on: the attributes' components it takes, bit 4 * index + component */
   bool affine;
   bool guard; /* affine where w is not 0; there it is a point behind the eye, with
                  0 for x and y (OpenCE's programs end so) */
   uint64_t from[8][4]; /* and the same of each varying's components, ~0: no matrix */
   uint64_t on;
   /* Uniforms that addresses pick (skinned models): index MF_BONE + 1024 * the
    * address + what is added to it. Vertices whose addresses are the same are run
    * together, with the uniforms these give. Then affine: the position is of
    * degree 1 in each component of `on`, and a matrix times them while those of
    * `weigh` stay the same */
   unsigned addrs;
   struct mf_addr addr[MF_ADDRS];
   uint64_t weigh;
   char error[96];
};
bool mf_compile(const struct tgsi_token *tokens, const struct mf_key *key,
                struct mf_prog *p);
/* A vertex shader as a program of the core's (SPEC_ES2 4.1): what it writes are
 * the varyings of one fragment program. varyings: how many, with comps
 * components, of which each is an output of the shader * 4 + component; pos: the
 * output that is the position. The program divides by w and applies the viewport,
 * whose scale and translation are the uniforms MF_VIEW and MF_VIEW + 1 */
#define MF_VIEW 0xFFF0
#define MF_BONE 0xE000
/* placed: the position in the window (x, y, z up to 0xFFFFFF, 1/w) is given, as
 * input 0, whose index is MF_PLACED: only the varyings are left to do */
#define MF_PLACED 0xFF
struct mf_vkey {
   uint8_t varyings, pos, comps[8], from[8][4], placed;
};
bool mf_compile_vertex(const struct tgsi_token *tokens,
                       const struct mf_key *key, const struct mf_vkey *vkey,
                       struct mf_prog *p);
/* A vertex shader's outputs: link as in mf_key, of up to n of them. Gives their
 * number, 0 if it has branches */
struct mf_link {
   uint8_t name, index;
   uint16_t link;
};
unsigned mf_links(const struct tgsi_token *tokens, struct mf_link *out,
                  unsigned n);
/* The uniform scalars of a shader that may be flags, as in mf_key. factors: bit
 * per flag, a whole product is multiplied by it: only 0 is worth a program.
 * limits: compared with something in a loop, any number of rounds is */
unsigned mf_flags(const struct tgsi_token *tokens, uint16_t at[MF_FLAGS],
                  uint8_t *factors, uint8_t *limits);
/* Where a sampler's coordinates come from, if every read of it takes them
 * unchanged from one varying: ok, its semantic, and which components are s and
 * t. proj: they are divided by component q. bias: one is added to the level of
 * detail */
struct mf_coord {
   bool ok, proj, bias;
   uint8_t name, index, s, t, q;
};
void mf_coords(const struct tgsi_token *tokens, struct mf_coord coord[8]);
void mf_prog_free(struct mf_prog *p);
#endif
