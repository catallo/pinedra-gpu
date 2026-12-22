/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* Vertex shaders as NEON code, four vertices at a time, in place of the
 * interpreter of the draw module. Float code with branches and loops, one inside
 * another at most in part, and uniforms at an address worked out: a shader with
 * anything else (integers, other relative addresses) stays with the interpreter. PND_ES2_VS=exec: interpreter
 * only. PND_ES2_VS=check: both, and differences are reported. */
#include <math.h>
#include <stdio.h>
#include "draw/draw_private.h"
#include "draw/draw_vs.h"
#include "tgsi/tgsi_exec.h"
#include "tgsi/tgsi_info.h"
#include "tgsi/tgsi_parse.h"
#include "tgsi/tgsi_strings.h"
#include "tgsi/tgsi_util.h"
#include "util/rounding.h"
#include "util/u_math.h"
#include "util/u_memory.h"
#include "mf_driver.h"

#if defined(__arm__) && defined(__ARM_NEON__)
#include <sys/mman.h>
#include "mf_math.h"

enum {
   IN,
   OUT,
   TMP,
   IMM,
   CST,
   REL,
   ROW = REL + 4,
   MASK
}; /* the files; a value is one component of a register: file << 12 | index * 4
      + component. REL to REL + 3: the uniform at ADDR[0].x to .w + index. ROW
      << 12 | index * 4: the whole uniform in q0 to q7, for a multiply by one of
      its components. MASK: which vertices run, of each branch or loop that is
      open, all bits or none */
#define MAX_IN  16
#define MAX_OUT 32
#define MAX_TMP 64
#define MAX_IMM 32
#define CODE    16384
#define DEEP    8
#define ROUNDS  65535

struct mem {
   int32_t addr[4][4];
   float zero[4];
   uint32_t vecs, pad[3];
   float in[MAX_IN][4][4], out[MAX_OUT][4][4], tmp[MAX_TMP][4][4],
      imm[MAX_IMM][4][4];
   struct call {
      float a[4], b[4], r[4];
   } call[4];
   float mask[DEEP][4];
}; /* vecs: how many uniforms there are. out: the outputs of the draw module's
      path (mf_vs_run); mf_direct.c gives each run its own place for them */
struct mf_vs_code {
   struct mem *mem; /* two: the second for another thread */
   void (*run)(struct mem *, const float *constants, float *out);
   size_t size;
   unsigned nin, nout, cbytes;
   uint32_t reads;
   uint8_t outmask[MAX_OUT],
      defined[MAX_OUT]; /* the components the code stores, written or 0 */
};

struct gen {
   uint8_t defined[MAX_OUT];
   uint32_t *c;
   unsigned n;
   const char *bad;
   int ip;
   unsigned tick;
   struct {
      int key, lock;
      bool dirty;
      unsigned age;
   } r[16];
   int last[MAX_TMP * 4];
   unsigned cbytes;
   uint8_t outmask[MAX_OUT];
   int deep, loop; /* open branches and loops; the loop's place among them + 1 */
   unsigned head, exits, exit[16]; /* of the loop: where it starts, and the
                                      jumps out of it */
   int loop_end;                   /* its last instruction */
   bool left; /* some vertices may have left it since the last look */
};

static void
put(struct gen *g, uint32_t w)
{
   if (g->n < CODE)
      g->c[g->n++] = w;
   else
      g->bad = "size";
}
static void
fail(struct gen *g, const char *why)
{
   if (!g->bad)
      g->bad = why;
}
static uint32_t
vd(int q)
{
   return (q >> 3) << 22 | (2 * q & 15) << 12;
}
static void
op3(struct gen *g, uint32_t op, int d, int n, int m)
{
   put(g, op | vd(d) | (2 * n & 15) << 16 | (n >> 3) << 7 | (m >> 3) << 5 |
             (2 * m & 15));
}
static void
op2(struct gen *g, uint32_t op, int d, int m)
{
   put(g, op | vd(d) | (m >> 3) << 5 | (2 * m & 15));
}
#define VADD 0xF2000D40u
#define VSUB 0xF2200D40u
#define VMUL 0xF3000D50u
#define VMLA 0xF2000D50u
#define VCEQ 0xF2000E40u
#define VCGE 0xF3000E40u
#define VCGT 0xF3200E40u
#define VAND 0xF2000150u
#define VBIC 0xF2100150u
#define VORR 0xF2200150u
#define VBSL 0xF3100150u
#define VBIF 0xF3300150u
#define VTST 0xF2200850u
#define VCEI 0xF3200850u
#define VABS 0xF3B90740u
#define VNEG 0xF3B907C0u
#define VLT0 0xF3B90640u

static void
movw(struct gen *g, int r, uint32_t v)
{
   put(g, 0xE3000000 | (v >> 12 & 15) << 16 | r << 12 | (v & 0xFFF));
   if (v >> 16)
      put(g, 0xE3400000 | v >> 28 << 16 | r << 12 | (v >> 16 & 0xFFF));
}
static void
address(struct gen *g, int d, int base, unsigned off)
{
   if (!(off & ~0xFF0))
      put(g, 0xE2800E00 | base << 16 | d << 12 | off >> 4);
   else if (!(off & ~0x3FC))
      put(g, 0xE2800F00 | base << 16 | d << 12 | off >> 2);
   else {
      movw(g, d, off);
      put(g, 0xE0800000 | base << 16 | d << 12 | d);
   }
}
/* r4: struct mem, r5: the uniforms, r6: their number, r7: the outputs, each
 * [component][vertex] */
static unsigned
offset(int key)
{
   static const unsigned at[] = {offsetof(struct mem, in), 0,
                                 offsetof(struct mem, tmp),
                                 offsetof(struct mem, imm)};
   if (key >> 12 == MASK)
      return offsetof(struct mem, mask) + (key & 0xFFF) * 16;
   return at[key >> 12] + (key & 0xFFF) * 16;
}
static int
base(int key)
{
   return key >> 12 == OUT ? 7 : 4;
}
static void
ld(struct gen *g, int q, int b, unsigned off)
{
   address(g, 2, b, off);
   put(g, 0xF4200ACF | 2 << 16 | vd(q));
}
static void
st(struct gen *g, int q, int b, unsigned off)
{
   address(g, 2, b, off);
   put(g, 0xF4000ACF | 2 << 16 | vd(q));
}

static void
evict(struct gen *g, int q)
{
   int k = g->r[q].key;
   if (k >= 0 && g->r[q].dirty &&
       !(k >> 12 == TMP && g->last[k & 0xFFF] < g->ip))
      st(g, q, base(k), offset(k));
   g->r[q].key = -1;
   g->r[q].dirty = false;
}
static int
take_below(struct gen *g, int n) /* a register for a new value, locked */
{
   int b = -1;
   for (int q = 0; q < n; q++) {
      if (g->r[q].lock)
         continue;
      if (g->r[q].key < 0) {
         b = q;
         break;
      }
      if (b < 0 || g->r[q].age < g->r[b].age)
         b = q;
   }
   if (b < 0) {
      fail(g, "registers");
      return 0;
   }
   evict(g, b);
   g->r[b].lock = 1;
   g->r[b].age = ++g->tick;
   return b;
}
static int
take(struct gen *g)
{
   return take_below(g, 16);
}
static void
drop(struct gen *g, int q)
{
   g->r[q].lock--;
}
static void
swap(struct gen *g, int a, int b)
{
   put(g,
       0xF3B20000 | (a >> 4) << 22 | (a & 15) << 12 | (b >> 4) << 5 | (b & 15));
} /* vswp, of two halves */
/* The uniforms at ADDR[0].from + index, each vertex its own; 0 where there is
 * none, as in the interpreter */
static void
relative(struct gen *g, int from, int index)
{
   int q[4];
   for (int l = 0; l < 4; l++)
      q[l] = take(g);
   for (int l = 0; l < 4; l++) {
      put(g, 0xE5943000 | (offsetof(struct mem, addr) + from * 16 +
                           l * 4)); /* ldr r3, [r4, #] */
      if (index > 255) {
         movw(g, 12, index);
         put(g, 0xE083300C);
      } else if (index)
         put(g, 0xE2833000 | index); /* add r3, r3, # */
      put(g, 0xE1530006);
      put(g, 0x30853203);
      put(g, 0x22843000 |
                offsetof(struct mem, zero));   /* cmp r3, r6; addlo r3, r5, r3,
                                                  lsl #4; addhs r3, r4, # */
      put(g, 0xF4200A8F | 3 << 16 | vd(q[l])); /* vld1.32 {q}, [r3] */
   }
   op2(g, 0xF3BA00C0, q[0], q[1]);
   op2(g, 0xF3BA00C0, q[2], q[3]);
   swap(g, 2 * q[0] + 1, 2 * q[2]);
   swap(g, 2 * q[1] + 1, 2 * q[3]); /* vtrn.32: now a component each */
   for (int c = 0; c < 4; c++) {
      g->r[q[c]].key = (REL + from) << 12 | (index * 4 + c);
      drop(g, q[c]);
   }
}
static int
src(struct gen *g, const struct tgsi_full_src_register *s, int chan)
{
   const struct tgsi_src_register *r = &s->Register;
   int c = tgsi_util_get_full_src_register_swizzle(s, chan), f, max;
   switch (r->File) {
   case TGSI_FILE_INPUT:
      f = IN;
      max = MAX_IN;
      break;
   case TGSI_FILE_OUTPUT:
      f = OUT;
      max = MAX_OUT;
      break;
   case TGSI_FILE_TEMPORARY:
      f = TMP;
      max = MAX_TMP;
      break;
   case TGSI_FILE_IMMEDIATE:
      f = IMM;
      max = MAX_IMM;
      break;
   case TGSI_FILE_CONSTANT:
      f = CST;
      max = 1024;
      break;
   default:
      fail(g, "source file");
      return 0;
   }
   const bool rel = r->Indirect && f == CST;
   if (rel && (s->Indirect.File != TGSI_FILE_ADDRESS || s->Indirect.Index)) {
      fail(g, "source address");
      return 0;
   }
   if ((r->Indirect && !rel) || r->Index < 0 || r->Index >= max ||
       (r->Dimension && (s->Dimension.Indirect || s->Dimension.Index))) {
      fail(g, "source address");
      return 0;
   }
   int k = (rel ? REL + s->Indirect.Swizzle : f) << 12 | (r->Index * 4 + c), q;
   for (q = 0; q < 16; q++)
      if (g->r[q].key == k)
         break;
   if (rel && q == 16) {
      relative(g, s->Indirect.Swizzle, r->Index);
      for (q = 0; q < 16; q++)
         if (g->r[q].key == k)
            break;
      if (q == 16) {
         fail(g, "registers");
         return 0;
      }
   }
   if (q < 16) {
      g->r[q].lock++;
      g->r[q].age = ++g->tick;
   } else {
      q = take(g);
      g->r[q].key = k;
      if (f == CST) {
         unsigned o = (k & 0xFFF) * 4;
         g->cbytes = MAX2(g->cbytes, o + 4);
         address(g, 2, 5, o);
         put(g, 0xF4A00CAF | 2 << 16 | vd(q));
      } else
         ld(g, q, base(k), offset(k));
   }
   if (r->Absolute || r->Negate) {
      int d = take(g), m = q;
      if (r->Absolute) {
         op2(g, VABS, d, m);
         m = d;
      }
      if (r->Negate)
         op2(g, VNEG, d, m);
      drop(g, q);
      q = d;
   }
   return q;
}
/* A uniform's component as a scalar: the whole uniform in one of q0 to q7, its
 * d register and lane in *m as a by-scalar operand's M:Vm; -1 if the source is
 * not a plain uniform. A multiply by it is the multiply by its copy in every
 * lane, bit for bit */
static int
row(struct gen *g, const struct tgsi_full_src_register *s, int chan, int *m)
{
   const struct tgsi_src_register *r = &s->Register;
   if (r->File != TGSI_FILE_CONSTANT || r->Indirect || r->Absolute ||
       r->Negate || r->Index < 0 || r->Index >= 1024 ||
       (r->Dimension && (s->Dimension.Indirect || s->Dimension.Index)))
      return -1;
   const int c = tgsi_util_get_full_src_register_swizzle(s, chan),
             k = ROW << 12 | r->Index * 4;
   int q;
   for (q = 0; q < 8; q++)
      if (g->r[q].key == k)
         break;
   if (q < 8) {
      g->r[q].lock++;
      g->r[q].age = ++g->tick;
   } else {
      q = take_below(g, 8);
      g->r[q].key = k;
      const unsigned o = r->Index * 16;
      g->cbytes = MAX2(g->cbytes, o + 16);
      address(g, 2, 5, o);
      put(g, 0xF4200ACF | 2 << 16 | vd(q));
   }
   const int d = 2 * q + (c >> 1);
   *m = (c & 1) << 5 | d;
   return q;
}
#define VMULS 0xF3A00940u
#define VMLAS 0xF3A00140u
static void
by(struct gen *g, uint32_t op, int d, int n, int m)
{
   put(g, op | vd(d) | (2 * n & 15) << 16 | (n >> 3) << 7 | m);
}
static bool
constant(const struct tgsi_full_src_register *s)
{
   return s->Register.File == TGSI_FILE_IMMEDIATE;
}
static int
one(struct gen *g)
{
   int q = take(g);
   put(g, 0xF2870F50 | vd(q));
   return q;
}
static int
zero(struct gen *g)
{
   int q = take(g);
   put(g, 0xF2800050 | vd(q));
   return q;
}

/* the register that has a value of the memory, locked */
static int
held(struct gen *g, int key)
{
   for (int q = 0; q < 16; q++)
      if (g->r[q].key == key) {
         g->r[q].lock++;
         g->r[q].age = ++g->tick;
         return q;
      }
   const int q = take(g);
   g->r[q].key = key;
   ld(g, q, base(key), offset(key));
   return q;
}
static void
give(struct gen *g, int key, int q) /* q, locked, is the value from now on */
{
   for (int i = 0; i < 16; i++)
      if (g->r[i].key == key) {
         g->r[i].key = -1;
         g->r[i].dirty = false;
      }
   g->r[q].key = key;
   g->r[q].dirty = true;
   drop(g, q);
}

static void
commit(struct gen *g, const struct tgsi_full_dst_register *d, bool sat,
       int chan, int q) /* q: locked, without a key */
{
   int f = d->Register.File == TGSI_FILE_OUTPUT      ? OUT
           : d->Register.File == TGSI_FILE_TEMPORARY ? TMP
                                                     : -1;
   if (f < 0 || d->Register.Indirect || d->Register.Dimension ||
       d->Register.Index < 0 ||
       d->Register.Index >= (f == OUT ? MAX_OUT : MAX_TMP)) {
      fail(g, "destination");
      return;
   }
   if (sat) { /* not a number becomes 0 */
      int z = zero(g), m = take(g);
      op3(g, VCGT, m, q, z);
      op3(g, VAND, q, q, m);
      drop(g, z);
      int o = one(g);
      op3(g, VCGT, m, o, q);
      op3(g, VBSL, m, q, o);
      op3(g, VORR, q, m, m);
      drop(g, o);
      drop(g, m);
   }
   const int k = f << 12 | (d->Register.Index * 4 + chan);
   if (g->deep) { /* the vertices that do not run keep what they have */
      const int was = held(g, k), m = held(g, MASK << 12 | (g->deep - 1));
      op3(g, VBIF, q, was, m);
      drop(g, was);
      drop(g, m);
   }
   give(g, k, q);
   if (f == OUT)
      g->outmask[d->Register.Index] |= 1 << chan;
}
static void
commit_all(struct gen *g, const struct tgsi_full_instruction *i,
           int q) /* one result for all components */
{
   unsigned w = i->Dst[0].Register.WriteMask;
   int t[4];
   for (int c = 0, first = 1; c < 4; c++)
      if (w >> c & 1) {
         if (first)
            t[c] = q;
         else {
            t[c] = take(g);
            op3(g, VORR, t[c], q, q);
         }
         first = 0;
      }
   if (!w)
      drop(g, q);
   for (int c = 0; c < 4; c++)
      if (w >> c & 1)
         commit(g, &i->Dst[0], i->Instruction.Saturate, c, t[c]);
}

/* Dot products one after another that do not read each other's results (the
 * rows of a matrix times a vector): their multiplications interleaved, so each
 * vmla does not wait for the one before it. Each sum is the same operations in
 * the same order as alone */
static void instruction(struct gen *, const struct tgsi_full_instruction *);
static bool
dots(const struct tgsi_full_instruction *i)
{
   const unsigned o = i->Instruction.Opcode;
   return (o == TGSI_OPCODE_DP2 || o == TGSI_OPCODE_DP3 ||
           o == TGSI_OPCODE_DP4) &&
          i->Instruction.NumDstRegs == 1 && !i->Dst[0].Register.Indirect &&
          (i->Dst[0].Register.File == TGSI_FILE_TEMPORARY ||
           i->Dst[0].Register.File == TGSI_FILE_OUTPUT);
}
static bool
apart(const struct tgsi_full_instruction *run, int n,
      const struct tgsi_full_instruction *i)
{
   for (int j = 0; j < n; j++) {
      const struct tgsi_dst_register *d = &run[j].Dst[0].Register;
      if (d->File == i->Dst[0].Register.File &&
          d->Index == i->Dst[0].Register.Index)
         return false;
      for (int k = 0; k < 2; k++) {
         const struct tgsi_src_register *r = &i->Src[k].Register;
         if (r->File == d->File && (r->Index == d->Index || r->Indirect))
            return false;
      }
   }
   return true;
}
static int
take_high(struct gen *g)
{
   for (int q = 15; q >= 8; q--)
      if (!g->r[q].lock && g->r[q].key < 0) {
         g->r[q].lock = 1;
         g->r[q].age = ++g->tick;
         return q;
      }
   return take(g);
}
static void
dot_run(struct gen *g, const struct tgsi_full_instruction *run, int nrun,
        int ip)
{
   if (nrun == 1) {
      const int at = g->ip;
      g->ip = ip;
      instruction(g, run);
      g->ip = at;
      return;
   }
   const unsigned o = run[0].Instruction.Opcode;
   const int n = o == TGSI_OPCODE_DP2 ? 2 : o == TGSI_OPCODE_DP3 ? 3 : 4,
             at = g->ip;
   int t[4];
   g->ip = ip;
   for (int j = 0; j < nrun; j++)
      t[j] = take_high(g);
   for (int c = 0; c < n; c++)
      for (int j = 0; j < nrun; j++) {
         const struct tgsi_full_instruction *i = &run[j];
         int m, x = row(g, &i->Src[1], c, &m), y = 1, a, b;
         if (x < 0)
            x = row(g, &i->Src[y = 0], c, &m);
         if (x >= 0) {
            a = src(g, &i->Src[!y], c);
            by(g, c ? VMLAS : VMULS, t[j], a, m);
            drop(g, a);
            drop(g, x);
            continue;
         }
         a = src(g, &i->Src[0], c);
         b = src(g, &i->Src[1], c);
         op3(g, c ? VMLA : VMUL, t[j], a, b);
         drop(g, a);
         drop(g, b);
      }
   for (int j = 0; j < nrun; j++) {
      g->ip = ip + j;
      commit_all(g, &run[j], t[j]);
   }
   g->ip = at;
}

static void
f_rcp(struct call *s)
{
   vst1q_f32(s->r, mf_rcp4(vld1q_f32(s->a)));
}
static void
f_rsq(struct call *s)
{
   vst1q_f32(s->r, mf_rsq4(vld1q_f32(s->a)));
}
static void
f_pow(struct call *s)
{
   vst1q_f32(s->r, mf_pow4(vld1q_f32(s->a), vld1q_f32(s->b)));
}
static void
f_ex2(struct call *s)
{
   vst1q_f32(s->r, mf_exp2_4(vld1q_f32(s->a)));
}
static void
f_flr(struct call *s)
{
   vst1q_f32(s->r, mf_floor4(vld1q_f32(s->a)));
}
static void
f_frc(struct call *s)
{
   const float32x4_t a = vld1q_f32(s->a);
   vst1q_f32(s->r, vsubq_f32(a, mf_floor4(a)));
}
static void
f_ceil(struct call *s)
{
   vst1q_f32(s->r, vnegq_f32(mf_floor4(vnegq_f32(vld1q_f32(s->a)))));
}
static void
f_trunc(struct call *s)
{
   vst1q_f32(s->r, mf_trunc4(vld1q_f32(s->a)));
}
/* the rest: what the interpreter does, with the same functions */
#define EACH(name, x)                                                          \
   static void name(struct call *s)                                            \
   {                                                                           \
      for (int i = 0; i < 4; i++) {                                            \
         float a = s->a[i];                                                    \
         s->r[i] = x;                                                          \
      }                                                                        \
   }
EACH(f_sqrt, sqrtf(a))
EACH(f_lg2, logf(a) * 1.442695f) EACH(f_sin, sinf(a)) EACH(f_cos, cosf(a))
   EACH(f_round, _mesa_roundevenf(a)) EACH(f_ssg, a < 0.0f   ? -1.0f
                                                  : a > 0.0f ? 1.0f
                                                             : 0.0f)

      static void call(struct gen *g, const struct tgsi_full_instruction *i,
                       void (*f)(struct call *), bool scalar)
{
   unsigned w = scalar ? 1 : i->Dst[0].Register.WriteMask;
   int t[4] = {0};
   for (int c = 0; c < 4; c++)
      if (w >> c & 1) {
         unsigned o = offsetof(struct mem, call) + c * sizeof(struct call);
         for (int k = 0; k < i->Instruction.NumSrcRegs; k++) {
            int s = src(g, &i->Src[k], c);
            st(g, s, 4, o + k * 16);
            drop(g, s);
         }
      }
   for (int q = 0; q < 16; q++)
      if (q < 4 || q > 7)
         evict(g, q); /* C keeps q4 to q7 */
   for (int c = 0; c < 4; c++)
      if (w >> c & 1) {
         address(g, 0, 4, offsetof(struct mem, call) + c * sizeof(struct call));
         movw(g, 12, (uintptr_t)f);
         put(g, 0xE12FFF3C);
      }
   for (int c = 0; c < 4; c++)
      if (w >> c & 1) {
         t[c] = take(g);
         ld(g, t[c], 4,
            offsetof(struct mem, call) + c * sizeof(struct call) +
               offsetof(struct call, r));
      }
   if (scalar)
      commit_all(g, i, t[0]);
   else
      for (int c = 0; c < 4; c++)
         if (w >> c & 1)
            commit(g, &i->Dst[0], i->Instruction.Saturate, c, t[c]);
}

/* ---- branches and loops ----
   Both parts of a branch run, each for its vertices. A loop ends when no vertex
   is left in it, or after as many rounds as the interpreter's. Where a jump
   leaves or comes, nothing is expected in the registers */
static void
any_left(struct gen *g, int q) /* flags: Z if the mask is 0 for all four */
{
   const int t = take(g), d = 2 * t, a = 2 * q, b = 2 * q + 1;
   put(g, 0xF2200110 | (d >> 4) << 22 | (d & 15) << 12 | (a & 15) << 16 |
             (a >> 4) << 7 | (b >> 4) << 5 | (b & 15)); /* vorr d, d, d */
   put(g, 0xEC532B10 | (d >> 4) << 5 | (d & 15));       /* vmov r2, r3, d */
   put(g, 0xE1922003);                                  /* orrs r2, r2, r3 */
   drop(g, t);
}
static bool
flow_control(struct gen *g, const struct tgsi_full_instruction *i)
{
   const unsigned o = i->Instruction.Opcode;
   int a, q, m;
   switch (o) {
   case TGSI_OPCODE_IF:
   case TGSI_OPCODE_UIF:
      if (g->deep == DEEP) {
         fail(g, "branches too deep");
         return true;
      }
      a = src(g, &i->Src[0], 0);
      q = take(g);
      if (o == TGSI_OPCODE_UIF)
         op3(g, VTST, q, a, a);
      else {
         m = zero(g);
         op3(g, VCEQ, q, a, m);
         op3(g, VCEI, m, m, m);
         op3(g, VBIC, q, m, q);
         drop(g, m);
      }
      drop(g, a);
      if (g->deep) {
         m = held(g, MASK << 12 | (g->deep - 1));
         op3(g, VAND, q, q, m);
         drop(g, m);
      }
      give(g, MASK << 12 | g->deep++, q);
      return true;
   case TGSI_OPCODE_ELSE:
      a = held(g, MASK << 12 | (g->deep - 1));
      q = take(g);
      if (g->deep > 1) {
         m = held(g, MASK << 12 | (g->deep - 2));
         op3(g, VBIC, q, m, a);
      } else {
         m = take(g);
         op3(g, VCEI, m, m, m);
         op3(g, VBIC, q, m, a);
      }
      drop(g, m);
      drop(g, a);
      give(g, MASK << 12 | (g->deep - 1), q);
      return true;
   case TGSI_OPCODE_ENDIF:
      g->deep--;
      if (!g->loop || g->deep != g->loop || !g->left)
         return true;
      g->left = false;
      if (g->exits == ARRAY_SIZE(g->exit))
         return true; /* seen at the loop's end */
      q = held(g, MASK << 12 | (g->deep - 1));
      any_left(g, q);
      drop(g, q);
      for (q = 0; q < 16; q++) { /* what is read after the loop */
         const int k = g->r[q].key;
         if (k < 0 || !g->r[q].dirty ||
             (k >> 12 == TMP && g->last[k & 0xFFF] <= g->loop_end))
            continue;
         st(g, q, base(k), offset(k));
         g->r[q].dirty = false;
      }
      g->exit[g->exits++] = g->n;
      put(g, 0x0A000000); /* beq */
      return true;
   case TGSI_OPCODE_BGNLOOP:
      if (g->loop || g->deep == DEEP) {
         fail(g, "a loop inside a loop");
         return true;
      }
      q = take(g);
      if (g->deep) {
         m = held(g, MASK << 12 | (g->deep - 1));
         op3(g, VORR, q, m, m);
         drop(g, m);
      } else
         op3(g, VCEI, q, q, q);
      give(g, MASK << 12 | g->deep++, q);
      g->loop = g->deep;
      g->exits = 0;
      g->left = false;
      movw(g, 8, ROUNDS);
      for (q = 0; q < 16; q++)
         evict(g, q);
      g->head = g->n;
      return true;
   case TGSI_OPCODE_BRK:
      if (!g->loop) {
         fail(g, "a break without a loop");
         return true;
      }
      a = take(g);
      q = held(g, MASK << 12 | (g->deep - 1));
      op3(g, VORR, a, q, q);
      drop(g, q);
      for (int k = g->loop - 1; k < g->deep; k++) {
         q = take(g);
         m = held(g, MASK << 12 | k);
         op3(g, VBIC, q, m, a);
         drop(g, m);
         give(g, MASK << 12 | k, q);
      }
      drop(g, a);
      g->left = true;
      return true;
   case TGSI_OPCODE_ENDLOOP:
      if (g->deep != g->loop) {
         fail(g, "a loop's end inside a branch");
         return true;
      }
      q = held(g, MASK << 12 | (g->deep - 1));
      any_left(g, q);
      drop(g, q);
      for (q = 0; q < 16; q++)
         evict(g, q);
      put(g, 0x12588001); /* subsne r8, r8, #1 */
      put(g, 0x1A000000 | ((g->head - g->n - 2) & 0xFFFFFF)); /* bne */
      for (unsigned k = 0; k < g->exits && !g->bad; k++)
         g->c[g->exit[k]] |= (g->n - g->exit[k] - 2) & 0xFFFFFF;
      g->deep--;
      g->loop = 0;
      return true;
   }
   return false;
}

static void
instruction(struct gen *g, const struct tgsi_full_instruction *i)
{
   unsigned w = i->Dst[0].Register.WriteMask, o = i->Instruction.Opcode;
   int t[4], a, b, n;
   if (flow_control(g, i))
      return;
   if (i->Instruction.NumDstRegs > 1) {
      fail(g, "destinations");
      return;
   }
#define COMPONENTS                                                             \
   for (int c = 0; c < 4; c++)                                                 \
      if (w >> c & 1)
   switch (o) {
   case TGSI_OPCODE_END:
      return;
   case TGSI_OPCODE_ARL: /* the next whole number below */
      if (i->Dst[0].Register.File != TGSI_FILE_ADDRESS ||
          i->Dst[0].Register.Index || i->Dst[0].Register.Indirect || g->deep) {
         fail(g, "address");
         return;
      }
      COMPONENTS
      {
         a = src(g, &i->Src[0], c);
         t[c] = take(g);
         b = take(g);
         op2(g, 0xF3BB0740, t[c], a);
         op2(g, 0xF3BB0640, b, t[c]); /* vcvt.s32.f32, vcvt.f32.s32 */
         op3(g, VCGT, b, b, a);
         op3(g, 0xF2200840, t[c], t[c], b);
         drop(g, a);
         drop(g, b); /* 1 less if that is more: vadd.i32 */
      }
      COMPONENTS
      {
         st(g, t[c], 4, offsetof(struct mem, addr) + c * 16);
         drop(g, t[c]);
         for (int q = 0; q < 16; q++)
            if (g->r[q].key >> 12 == REL + c)
               g->r[q].key = -1;
      }
      return;
   case TGSI_OPCODE_MOV:
      COMPONENTS
      {
         a = src(g, &i->Src[0], c);
         t[c] = take(g);
         op3(g, VORR, t[c], a, a);
         drop(g, a);
      }
      break;
   case TGSI_OPCODE_ADD:
   case TGSI_OPCODE_MUL:
   case TGSI_OPCODE_MAD:
      COMPONENTS
      {
         int m, x = -1, y = 0;
         if (o != TGSI_OPCODE_ADD) {
            x = row(g, &i->Src[0], c, &m);
            if (x < 0)
               x = row(g, &i->Src[y = 1], c, &m);
         }
         if (x >= 0) {
            a = src(g, &i->Src[!y], c);
            t[c] = take(g);
            by(g, VMULS, t[c], a, m);
            drop(g, a);
            drop(g, x);
            continue;
         }
         a = src(g, &i->Src[0], c);
         b = src(g, &i->Src[1], c);
         t[c] = take(g);
         op3(g, o == TGSI_OPCODE_ADD ? VADD : VMUL, t[c], a, b);
         drop(g, a);
         drop(g, b);
      }
      if (o == TGSI_OPCODE_MAD)
         COMPONENTS
         {
            a = src(g, &i->Src[2], c);
            op3(g, VADD, t[c], t[c], a);
            drop(g, a);
         }
      break;
   case TGSI_OPCODE_LRP:
      COMPONENTS
      {
         a = src(g, &i->Src[1], c);
         b = src(g, &i->Src[2], c);
         t[c] = take(g);
         op3(g, VSUB, t[c], a, b);
         drop(g, a);
         a = src(g, &i->Src[0], c);
         op3(g, VMUL, t[c], a, t[c]);
         op3(g, VADD, t[c], t[c], b);
         drop(g, a);
         drop(g, b);
      }
      break;
   case TGSI_OPCODE_DP2:
   case TGSI_OPCODE_DP3:
   case TGSI_OPCODE_DP4:
      n = o == TGSI_OPCODE_DP2 ? 2 : o == TGSI_OPCODE_DP3 ? 3 : 4;
      t[0] = take(g);
      for (int c = 0; c < n; c++) {
         int m, x = row(g, &i->Src[1], c, &m), y = 1;
         if (x < 0)
            x = row(g, &i->Src[y = 0], c, &m);
         if (x >= 0) {
            a = src(g, &i->Src[!y], c);
            by(g, c ? VMLAS : VMULS, t[0], a, m);
            drop(g, a);
            drop(g, x);
            continue;
         }
         a = src(g, &i->Src[0], c);
         b = src(g, &i->Src[1], c);
         op3(g, c ? VMLA : VMUL, t[0], a, b);
         drop(g, a);
         drop(g, b);
      }
      commit_all(g, i, t[0]);
      return;
   case TGSI_OPCODE_MIN:
   case TGSI_OPCODE_MAX: {
      /* as fminf, fmaxf: if one is not a number, the other. The comparison is
       * false then and picks b */
      bool swap = constant(&i->Src[0]), safe = swap || constant(&i->Src[1]);
      COMPONENTS
      {
         a = src(g, &i->Src[swap], c);
         b = src(g, &i->Src[!swap], c);
         t[c] = take(g);
         if (o == TGSI_OPCODE_MAX)
            op3(g, VCGT, t[c], a, b);
         else
            op3(g, VCGT, t[c], b, a);
         op3(g, VBSL, t[c], a, b);
         if (!safe) {
            int m = take(g);
            op3(g, VCEQ, m, b, b);
            op3(g, VBSL, m, t[c], a);
            op3(g, VORR, t[c], m, m);
            drop(g, m);
         }
         drop(g, a);
         drop(g, b);
      }
      break;
   }
   case TGSI_OPCODE_SLT:
   case TGSI_OPCODE_SGE:
   case TGSI_OPCODE_SGT:
   case TGSI_OPCODE_SLE:
   case TGSI_OPCODE_SEQ:
   case TGSI_OPCODE_SNE:
      n = one(g);
      COMPONENTS
      {
         a = src(g, &i->Src[0], c);
         b = src(g, &i->Src[1], c);
         t[c] = take(g);
         switch (o) {
         case TGSI_OPCODE_SLT:
            op3(g, VCGT, t[c], b, a);
            break;
         case TGSI_OPCODE_SGE:
            op3(g, VCGE, t[c], a, b);
            break;
         case TGSI_OPCODE_SGT:
            op3(g, VCGT, t[c], a, b);
            break;
         case TGSI_OPCODE_SLE:
            op3(g, VCGE, t[c], b, a);
            break;
         default:
            op3(g, VCEQ, t[c], a, b);
            break;
         }
         op3(g, o == TGSI_OPCODE_SNE ? VBIC : VAND, t[c], n, t[c]);
         drop(g, a);
         drop(g, b);
      }
      drop(g, n);
      break;
   case TGSI_OPCODE_CMP:
      COMPONENTS
      {
         a = src(g, &i->Src[0], c);
         t[c] = take(g);
         op2(g, VLT0, t[c], a);
         drop(g, a);
         a = src(g, &i->Src[1], c);
         b = src(g, &i->Src[2], c);
         op3(g, VBSL, t[c], a, b);
         drop(g, a);
         drop(g, b);
      }
      break;
   case TGSI_OPCODE_RCP:
      call(g, i, f_rcp, true);
      return;
   case TGSI_OPCODE_RSQ:
      call(g, i, f_rsq, true);
      return;
   case TGSI_OPCODE_SQRT:
      call(g, i, f_sqrt, true);
      return;
   case TGSI_OPCODE_EX2:
      call(g, i, f_ex2, true);
      return;
   case TGSI_OPCODE_LG2:
      call(g, i, f_lg2, true);
      return;
   case TGSI_OPCODE_POW:
      call(g, i, f_pow, true);
      return;
   case TGSI_OPCODE_SIN:
      call(g, i, f_sin, true);
      return;
   case TGSI_OPCODE_COS:
      call(g, i, f_cos, true);
      return;
   case TGSI_OPCODE_FLR:
      call(g, i, f_flr, false);
      return;
   case TGSI_OPCODE_FRC:
      call(g, i, f_frc, false);
      return;
   case TGSI_OPCODE_CEIL:
      call(g, i, f_ceil, false);
      return;
   case TGSI_OPCODE_TRUNC:
      call(g, i, f_trunc, false);
      return;
   case TGSI_OPCODE_ROUND:
      call(g, i, f_round, false);
      return;
   case TGSI_OPCODE_SSG:
      call(g, i, f_ssg, false);
      return;
   default:
      fail(g, tgsi_get_opcode_name(o));
      return;
   }
   COMPONENTS commit(g, &i->Dst[0], i->Instruction.Saturate, c, t[c]);
}

/* Which instructions does one output not need? Backwards, only for programs
 * without branches and loops. Gives their number, or 0 if few, and the inputs that the others read */
static unsigned
useless(const struct tgsi_token *tokens, const struct tgsi_shader_info *info,
        int output, bool *dead, uint32_t *inputs)
{
   unsigned n = 0, k = 0;
   struct tgsi_full_instruction *l = MALLOC(info->num_instructions * sizeof *l);
   struct tgsi_parse_context p;
   uint8_t tmp[MAX_TMP] = {0}, out[MAX_OUT] = {0}, adr = 0;
   *inputs = 0;
   tgsi_parse_init(&p, tokens);
   while (l && !tgsi_parse_end_of_tokens(&p)) {
      tgsi_parse_token(&p);
      if (p.FullToken.Token.Type == TGSI_TOKEN_TYPE_INSTRUCTION &&
          n < info->num_instructions)
         l[n++] = p.FullToken.FullInstruction;
   }
   tgsi_parse_free(&p);
   if (info->opcode_count[TGSI_OPCODE_IF] ||
       info->opcode_count[TGSI_OPCODE_UIF] ||
       info->opcode_count[TGSI_OPCODE_BGNLOOP]) {
      FREE(l);
      return 0;
   }
   out[output] = 15;
   for (int i = n - 1; i >= 0; i--) {
      const struct tgsi_full_instruction *q = &l[i];
      const struct tgsi_dst_register *d = &q->Dst[0].Register;
      if (q->Instruction.Opcode == TGSI_OPCODE_END)
         continue;
      uint8_t *const w = d->File == TGSI_FILE_OUTPUT    ? &out[d->Index]
                         : d->File == TGSI_FILE_ADDRESS ? &adr
                                                        : &tmp[d->Index];
      if (!(*w & d->WriteMask)) {
         dead[i] = true;
         k++;
         continue;
      }
      *w &= ~d->WriteMask;
      for (int s = 0; s < q->Instruction.NumSrcRegs; s++) {
         const struct tgsi_src_register *r = &q->Src[s].Register;
         const unsigned m = tgsi_util_get_inst_usage_mask(q, s);
         if (r->Indirect)
            adr |= 1 << q->Src[s].Indirect.Swizzle;
         if (r->File == TGSI_FILE_INPUT)
            *inputs |= 1u << r->Index;
         else if (r->File == TGSI_FILE_TEMPORARY)
            tmp[r->Index] |= m;
         else if (r->File == TGSI_FILE_OUTPUT)
            out[r->Index] |= m;
      }
   }
   FREE(l);
   return k >= 6 && 2 * k >= n ? k : 0;
}

static struct mf_vs_code *
mf_vs_compile(const struct tgsi_token *tokens,
              const struct tgsi_shader_info *info, bool *dead,
              const char **why) /* dead: of each instruction, or NULL */
{
   struct gen *g = CALLOC_STRUCT(gen);
   struct mf_vs_code *v = CALLOC_STRUCT(mf_vs_code);
   struct tgsi_parse_context p;
   unsigned ni = 0, nl = 0;
   int ip = 0, deep = 0, begin = 0, loops[16];
   uint32_t part = 0; /* outputs written in a branch or a loop */
   g->c = MALLOC(CODE * 4);
   v->mem = os_malloc_aligned(2 * sizeof *v->mem, 16);
   memset(v->mem, 0, 2 * sizeof *v->mem);
   if (info->num_inputs > MAX_IN || info->num_outputs > MAX_OUT ||
       info->file_count[TGSI_FILE_SYSTEM_VALUE])
      fail(g, "inputs or outputs");
   for (int i = 0; i < 16; i++)
      g->r[i].key = -1;
   for (int i = 0; i < MAX_TMP * 4; i++)
      g->last[i] = -1;
   tgsi_parse_init(&p, tokens); /* where each temporary is read last */
   while (!tgsi_parse_end_of_tokens(&p)) {
      tgsi_parse_token(&p);
      if (p.FullToken.Token.Type != TGSI_TOKEN_TYPE_INSTRUCTION)
         continue;
      const struct tgsi_full_instruction *i = &p.FullToken.FullInstruction;
      if (dead && dead[ip]) {
         ip++;
         continue;
      }
      const unsigned o = i->Instruction.Opcode;
      if (o == TGSI_OPCODE_BGNLOOP)
         begin = ip;
      if (o == TGSI_OPCODE_ENDLOOP) { /* what a round reads, the one before
                                         leaves */
         for (int k = 0; k < MAX_TMP * 4; k++)
            if (g->last[k] >= begin)
               g->last[k] = ip;
         if (nl == ARRAY_SIZE(loops))
            fail(g, "too many loops");
         else
            loops[nl++] = ip;
      }
      deep += o == TGSI_OPCODE_IF || o == TGSI_OPCODE_UIF ||
              o == TGSI_OPCODE_BGNLOOP;
      deep -= o == TGSI_OPCODE_ENDIF || o == TGSI_OPCODE_ENDLOOP;
      if (deep && i->Instruction.NumDstRegs &&
          i->Dst[0].Register.File == TGSI_FILE_OUTPUT &&
          i->Dst[0].Register.Index < MAX_OUT)
         part |= 1u << i->Dst[0].Register.Index;
      for (int k = 0; k < i->Instruction.NumSrcRegs; k++)
         if (i->Src[k].Register.File == TGSI_FILE_TEMPORARY &&
             i->Src[k].Register.Index >= 0 &&
             i->Src[k].Register.Index < MAX_TMP)
            for (int c = 0; c < 4; c++)
               g->last[i->Src[k].Register.Index * 4 +
                       tgsi_util_get_full_src_register_swizzle(&i->Src[k], c)] =
                  ip;
      ip++;
   }
   tgsi_parse_free(&p);
   put(g, 0xE92D41F0);
   put(g, 0xED2D8B10);
   put(g, 0xE1A04000);
   put(g, 0xE1A05001);
   put(g, 0xE1A07002);
   put(g,
       0xE5946000 |
          offsetof(struct mem, vecs)); /* push {r4-r8, lr}; vpush {d8-d15}; mov
                                          r4, r0; mov r5, r1; mov r7, r2; ldr
                                          r6, [r4, #]. r8 only keeps the stack
                                          aligned to 8 for the calls */
   if (part) { /* 0 where no vertex writes one */
      const int q = zero(g);
      for (int k = 0; k < MAX_OUT * 4; k++)
         if (part >> k / 4 & 1)
            st(g, q, 7, k * 16);
      drop(g, q);
   }
   nl = 0;
   tgsi_parse_init(&p, tokens);
   struct tgsi_full_instruction run[4];
   int nrun = 0, run_ip = 0;
   while (!tgsi_parse_end_of_tokens(&p) && !g->bad) {
      tgsi_parse_token(&p);
      if (p.FullToken.Token.Type == TGSI_TOKEN_TYPE_INSTRUCTION &&
          !(dead && dead[g->ip]) && dots(&p.FullToken.FullInstruction)) {
         const struct tgsi_full_instruction *i = &p.FullToken.FullInstruction;
         if (nrun && (nrun == 4 ||
                      i->Instruction.Opcode != run[0].Instruction.Opcode ||
                      !apart(run, nrun, i))) {
            dot_run(g, run, nrun, run_ip);
            nrun = 0;
         }
         if (!nrun)
            run_ip = g->ip;
         run[nrun++] = *i;
         g->ip++;
         continue;
      }
      if (nrun && !(p.FullToken.Token.Type == TGSI_TOKEN_TYPE_INSTRUCTION &&
                    dead && dead[g->ip])) {
         dot_run(g, run, nrun, run_ip);
         nrun = 0;
      }
      switch (p.FullToken.Token.Type) {
      case TGSI_TOKEN_TYPE_IMMEDIATE:
         if (ni == MAX_IMM) {
            fail(g, "immediates");
            break;
         }
         for (int c = 0; c < 4; c++)
            for (int l = 0; l < 4; l++)
               v->mem->imm[ni][c][l] = p.FullToken.FullImmediate.u[c].Float;
         ni++;
         break;
      case TGSI_TOKEN_TYPE_INSTRUCTION:
         if (p.FullToken.FullInstruction.Instruction.Opcode ==
             TGSI_OPCODE_BGNLOOP)
            g->loop_end = loops[nl++];
         if (!dead || !dead[g->ip])
            instruction(g, &p.FullToken.FullInstruction);
         g->ip++;
         break;
      default:
         break;
      }
   }
   if (nrun && !g->bad)
      dot_run(g, run, nrun, run_ip);
   tgsi_parse_free(&p);
   for (int q = 0; q < 16; q++)
      if (g->r[q].key >> 12 == OUT)
         evict(g, q);
   /* components that the shader does not write are 0: in mem->out they stay
    * as they were made, and the readers of a batch take them as 0 by
    * mf_vs_written(), so only the position's are stored, which the position
    * work reads whole. Stored at every group, they cost 0.2 to 0.4 ms a frame
    * in Celeste's menus. The lean one leaves the outputs it does not write at
    * all to the whole one, and stores as before */
   int z = -1;
   for (unsigned o = 0; o < info->num_outputs && o < MAX_OUT && !g->bad; o++) {
      const bool keep =
         dead || info->output_semantic_name[o] == TGSI_SEMANTIC_POSITION;
      g->defined[o] = keep ? 0xF : g->outmask[o];
      if (keep)
         for (int c = 0; c < 4; c++)
            if (!(g->outmask[o] >> c & 1) && (!dead || g->outmask[o])) {
               if (z < 0)
                  z = zero(g);
               st(g, z, 7, (o * 4 + c) * 16);
            }
   }
   put(g, 0xECBD8B10);
   put(g, 0xE8BD81F0); /* vpop {d8-d15}; pop {r4-r8, pc} */
   if (!g->bad) {
      v->size = align(g->n * 4, 4096);
      void *m = mmap(NULL, v->size, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
      if (m == MAP_FAILED)
         fail(g, "memory");
      else {
         memcpy(m, g->c, g->n * 4);
         if (mprotect(m, v->size, PROT_READ | PROT_EXEC)) {
            munmap(m, v->size);
            fail(g, "memory");
         } else {
            __builtin___clear_cache(m, (char *)m + g->n * 4);
            v->run = (void (*)(struct mem *, const float *, float *))m;
         }
      }
   }
   v->mem[1] = v->mem[0];
   v->nin = info->num_inputs;
   v->nout = info->num_outputs;
   v->cbytes = g->cbytes;
   memcpy(v->outmask, g->outmask, sizeof v->outmask);
   memcpy(v->defined, g->defined, sizeof v->defined);
   *why = g->bad;
   if (g->bad) {
      os_free_aligned(v->mem);
      FREE(v);
      v = NULL;
   }
   FREE(g->c);
   FREE(g);
   return v;
}
void
mf_vs_free(struct mf_vs_code *v)
{
   if (!v)
      return;
   munmap((void *)v->run, v->size);
   os_free_aligned(v->mem);
   FREE(v);
}
static bool
mf_vs_fits(const struct mf_vs_code *v, unsigned const_bytes)
{
   return v && const_bytes >= v->cbytes;
}

static inline void
turn(float32x4_t v[4]) /* four vertices <-> four components */
{
   float32x4x2_t a = vtrnq_f32(v[0], v[1]), b = vtrnq_f32(v[2], v[3]);
   v[0] = vcombine_f32(vget_low_f32(a.val[0]), vget_low_f32(b.val[0]));
   v[1] = vcombine_f32(vget_low_f32(a.val[1]), vget_low_f32(b.val[1]));
   v[2] = vcombine_f32(vget_high_f32(a.val[0]), vget_high_f32(b.val[0]));
   v[3] = vcombine_f32(vget_high_f32(a.val[1]), vget_high_f32(b.val[1]));
}
static void
mf_vs_run(struct mf_vs_code *v, const float (*input)[4], float (*output)[4],
          const float *constants, unsigned bytes, unsigned count, unsigned is,
          unsigned os)
{
   struct mem *m = v->mem;
   m->vecs = bytes / 16;
   float waste[4];
   float32x4_t q[4];
   for (unsigned n = 0; n < count; n += 4) {
      unsigned have = MIN2(4, count - n);
      for (unsigned s = 0; s < v->nin; s++) {
         for (unsigned k = 0; k < 4; k++)
            q[k] = vld1q_f32(
               (const float *)((const char *)input + (k < have ? k : 0) * is) +
               s * 4);
         turn(q);
         for (unsigned k = 0; k < 4; k++)
            vst1q_f32(m->in[s][k], q[k]);
      }
      v->run(m, constants, m->out[0][0]);
      for (unsigned s = 0; s < v->nout; s++) {
         for (unsigned k = 0; k < 4; k++)
            q[k] = vld1q_f32(m->out[s][k]);
         turn(q);
         for (unsigned k = 0; k < 4; k++)
            vst1q_f32(
               k < have ? (float *)((char *)output + k * os) + s * 4 : waste,
               q[k]);
      }
      input = (const void *)((const char *)input + 4 * is);
      output = (void *)((char *)output + 4 * os);
   }
}
unsigned
mf_vs_written(const struct mf_vs *v, unsigned output)
{
   return v->code && output < MAX_OUT ? v->code->defined[output] : 0xF;
}
static unsigned
mf_vs_mask(const struct mf_vs_code *v, unsigned slot)
{
   return v->outmask[slot];
}

/* for mf_direct.c: four vertices that are in place already, as
 * [register][component][vertex] */
bool
mf_vs_ready(struct mf_vs *v, unsigned bytes)
{
   return mf_vs_fits(v->code, bytes);
}
float *
mf_vs_places(struct mf_vs *v, bool lean, unsigned who)
{
   return (lean ? v->lean : v->code)->mem[who].in[0][0];
}
void
mf_vs_four(struct mf_vs *v, bool lean, unsigned who, const float *constants,
           unsigned bytes, float *out)
{
   const struct mf_vs_code *k = lean ? v->lean : v->code;
   k->mem[who].vecs = bytes / 16;
   k->run(&k->mem[who], constants, out);
}
bool
mf_vs_lean(struct mf_vs *v, uint32_t *inputs)
{
   if (v->lean)
      *inputs = v->lean->reads;
   return v->lean != NULL;
}
#else
struct mf_vs_code {
   uint32_t reads;
};
static unsigned
useless(const struct tgsi_token *t, const struct tgsi_shader_info *i, int o,
        bool *d, uint32_t *in)
{
   return 0;
}
static struct mf_vs_code *
mf_vs_compile(const struct tgsi_token *t, const struct tgsi_shader_info *i,
              bool *dead, const char **why)
{
   *why = "not ARM";
   return NULL;
}
void
mf_vs_free(struct mf_vs_code *v)
{
}
static bool
mf_vs_fits(const struct mf_vs_code *v, unsigned n)
{
   return false;
}
static void
mf_vs_run(struct mf_vs_code *v, const float (*i)[4], float (*o)[4],
          const float *c, unsigned bytes, unsigned n, unsigned is, unsigned os)
{
}
static unsigned
mf_vs_mask(const struct mf_vs_code *v, unsigned s)
{
   return 0;
}
unsigned
mf_vs_written(const struct mf_vs *v, unsigned output)
{
   return 0xF; /* the interpreter stores every component */
}
/* not ARM: the interpreter, so that mf_direct.c can be tested on other machines
 */
static __thread float four_in[16][4][4];
bool
mf_vs_ready(struct mf_vs *v, unsigned bytes)
{
   return !v->draw->info.file_count[TGSI_FILE_SYSTEM_VALUE];
}
bool
mf_vs_lean(struct mf_vs *v, uint32_t *inputs)
{
   *inputs = ~0u;
   return true;
} /* the whole shader, but then only the position is kept: what uses another
     output too early shows */
float *
mf_vs_places(struct mf_vs *v, bool lean, unsigned who)
{
   v->draw->prepare(v->draw, v->draw->draw);
   return four_in[0][0];
}
void
mf_vs_four(struct mf_vs *v, bool lean, unsigned who, const float *constants,
           unsigned bytes, float *out)
{
   float a[4][16][4], b[4][PIPE_MAX_SHADER_OUTPUTS][4];
   const void *k[PIPE_MAX_CONSTANT_BUFFERS] = {constants};
   const unsigned ks[PIPE_MAX_CONSTANT_BUFFERS] = {bytes};
   const struct tgsi_shader_info *s = &v->draw->info;
   for (int l = 0; l < 4; l++)
      for (unsigned i = 0; i < s->num_inputs; i++)
         for (int c = 0; c < 4; c++)
            a[l][i][c] = four_in[i][c][l];
   v->draw->run_linear(v->draw, (const float (*)[4])a, (float (*)[4])b, k, ks,
                       4, sizeof a[0], sizeof b[0], NULL);
   for (unsigned i = 0; i < s->num_outputs; i++)
      if (!lean || s->output_semantic_name[i] == TGSI_SEMANTIC_POSITION)
         for (int c = 0; c < 4; c++)
            for (int l = 0; l < 4; l++)
               out[16 * i + 4 * c + l] = b[l][i][c];
}
#endif

/* the draw module's entry points */
static void (*exec_prepare)(struct draw_vertex_shader *, struct draw_context *);
static void (*exec_run)(struct draw_vertex_shader *, const float (*)[4],
                        float (*)[4], const void *[PIPE_MAX_CONSTANT_BUFFERS],
                        const unsigned[PIPE_MAX_CONSTANT_BUFFERS], unsigned,
                        unsigned, unsigned, const unsigned *);
static int
mode(void)
{
   static int m = -1;
   if (m < 0) {
      const char *e = getenv("PND_ES2_VS");
      m = e && !strcmp(e, "exec") ? 0 : e && !strcmp(e, "check") ? 2 : 1;
   }
   return m;
}

static void
prepare(struct draw_vertex_shader *s, struct draw_context *d)
{
}
static bool
same(float a, float b)
{
   return a == b || (isnan(a) && isnan(b)) || fabsf(a - b) <= 1e-30f ||
          fabsf(a - b) <= 2e-5f * MAX2(fabsf(a), fabsf(b));
} /* mf_math.h: powers to 1e-5 */
static void
run(struct draw_vertex_shader *s, const float (*in)[4], float (*out)[4],
    const void *k[PIPE_MAX_CONSTANT_BUFFERS],
    const unsigned ks[PIPE_MAX_CONSTANT_BUFFERS], unsigned n, unsigned is,
    unsigned os, const unsigned *elts)
{
   struct mf_vs *v = mf_context(s->draw->pipe)->vs;
   bool fast = v && v->draw == s && mf_vs_fits(v->code, ks[0]) &&
               !s->draw->rasterizer->clamp_vertex_color;
   if (!fast || mode() == 2) {
      exec_prepare(s, s->draw);
      exec_run(s, in, out, k, ks, n, is, os, elts);
   }
   if (!fast)
      return;
   if (mode() == 1) {
      mf_vs_run(v->code, in, out, k[0], ks[0], n, is, os);
      return;
   }
   char *t = MALLOC(n * os);
   static unsigned long long total, wrong;
   mf_vs_run(v->code, in, (float (*)[4])t, k[0], ks[0], n, is, os);
   for (unsigned i = 0; i < n; i++)
      for (unsigned o = 0; o < s->info.num_outputs; o++)
         for (unsigned c = 0; c < 4; c++)
            if (mf_vs_mask(v->code, o) >> c & 1) {
               float a = ((float *)((char *)out + i * os))[o * 4 + c],
                     b = ((float *)(t + i * os))[o * 4 + c];
               if (!same(a, b) && wrong++ < 40)
                  fprintf(stderr,
                          "pinedra vs: vertex %u of %u, output %u.%c: %.9g, "
                          "should be %.9g\n",
                          i, n, o, "xyzw"[c], b, a);
            }
   total += n;
   if (total / 100000 != (total - n) / 100000)
      fprintf(stderr, "pinedra vs: %llu vertices, %llu values differ\n", total,
              wrong);
   FREE(t);
}
void
mf_vs_hook(struct mf_vs *v, bool debug)
{
   const char *why = NULL;
   if (!v->draw || !mode())
      return;
   const struct tgsi_shader_info *s = &v->draw->info;
   v->code = mf_vs_compile(v->tokens, s, NULL, &why);
   if (debug || mode() == 2)
      fprintf(stderr, "pinedra vs: %s%s\n",
              v->code ? "compiled" : "interpreted: ", v->code ? "" : why);
   if (!v->code)
      return;
   int pos = -1;
   for (unsigned k = 0; k < s->num_outputs; k++)
      if (s->output_semantic_name[k] == TGSI_SEMANTIC_POSITION &&
          !s->output_semantic_index[k])
         pos = k;
   bool *dead = CALLOC(s->num_instructions, 1);
   uint32_t reads;
   const unsigned k =
      dead && pos >= 0 ? useless(v->tokens, s, pos, dead, &reads) : 0;
   if (k && (v->lean = mf_vs_compile(v->tokens, s, dead, &why)))
      v->lean->reads = reads;
   if (debug)
      fprintf(stderr,
              "pinedra vs: %u of %u instructions are not for the position\n", k,
              s->num_instructions);
   FREE(dead);
   exec_prepare = v->draw->prepare;
   exec_run = v->draw->run_linear;
   v->draw->prepare = prepare;
   v->draw->run_linear = run;
}
/* Before a shader goes: the interpreter knows its shader by the address of the
 * tokens, and the next shader may get the same one */
void
mf_vs_unhook(struct mf_vs *v)
{
   if (!v->draw)
      return;
   struct tgsi_exec_machine *m = v->draw->draw->vs.tgsi.machine;
   if (m && m->Tokens == v->draw->state.tokens)
      m->Tokens = NULL;
}
