/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* See mf_compile.h. Steps: TGSI to simple instructions with branches as
 * selects; copies and dead code; uniform slots; registers. */
#include "mf_compile.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "pipe/p_shader_tokens.h"
#include "pipe/p_state.h"
#include "tgsi/tgsi_info.h"
#include "tgsi/tgsi_parse.h"
#include "tgsi/tgsi_scan.h"
#include "tgsi/tgsi_util.h"
#include "tgsi/tgsi_strings.h"
#include "util/u_math.h"

enum { ALU, SCL, TEX, KILL, LOOP, BRK, ENDLOOP, END, OUT_ };
/* OUT_: a vertex program's ALU that writes output n, not a register */
enum { MAD, MIN_, MAX_, SEL, SLT, SGE, FLR, MUL };
enum {
   RCP,
   RSQ,
   EXP2,
   LOG2,
   DDX,
   DDY,
   DP3,
   FRC
}; /* DDX, DDY: a * b + c as MAD, but a of the right or lower pixel and c of the
      left or upper one. DP3: of a.xyz and b.xyz, if key->dot.
      FRC: a.x * b.x + c.x less its floor, if key->narrow */
enum { R_IN = 0, R_OUT = 32, R_TEMP = 41, MAXR = 8192, MAXI = 8192 };

/* A source: a register, or four scalars. A scalar's key is its float bits, or of
 * a uniform's component that, 1 << 63 and index and component << 40: the bits
 * are what it is multiplied by, once for a draw */
typedef uint64_t K;
typedef struct {
   bool on, k, neg, abs;
   uint8_t sw[4];
   int reg;
   K c[4];
} Src;
typedef struct {
   uint8_t kind, op, mask, tc, samp, n;
   bool sat, dup, bias;
   int dst;
   Src s[3];
} Ins; /* dup: s[1] is s[0]. tc: coordinates TEX reads */

/* An open branch. What it writes to a register that lives on outside it goes
 * to a shadow first, one for the then part and one for the else part; at its
 * end one selection by the condition gives the register those values. */
struct level {
   int p_then;    /* the then part's condition */
   bool in_else;
   int *s[2];     /* the shadow of each register in each part, 0: none */
   uint8_t *w[2]; /* its components written there */
};
/* What a temporary's component is, as far as an address can be made of it: x =
   an input's component * scale * mul + add, or floor(x) + plus if whole */
struct form {
   bool on, whole;
   uint8_t bit;
   uint16_t scale;
   float mul, add, plus;
};
struct cc {
   Ins *i;
   int n, regs, ntemp, loops, early;
   struct {
      int reg;
      uint8_t samp, comps;
      int tex; /* the register the program reads the texel from */
   } fetch[2]; /* early() */
   struct mf_prog *p;
   bool fail;
   float (*imm)[4];
   int nimm;
   const struct mf_key *key;
   const struct mf_vkey *vkey; /* NULL: a fragment program */
   int pred[32];
   int npred;
   int *where;
   int in_reg[PIPE_MAX_SHADER_INPUTS], out_reg[PIPE_MAX_SHADER_OUTPUTS];
   uint8_t wrote[PIPE_MAX_SHADER_OUTPUTS]; /* the components it writes */
   struct level lv[32];
   int nreal;     /* registers that have shadows: inputs, outputs, temporaries */
   bool noshadow; /* a loop inside a branch: each write is selected at once */
   struct form (*form)[4]; /* vertex programs: of each temporary */
   int picked, plus; /* mf_prog.addr's that the address register has, plus 1, and
                        what is added; 0: something else */
};

static const uint8_t XYZW[4] = {0, 1, 2, 3};
#define BAD(c, ...)                                                            \
   do {                                                                        \
      if (!(c)->fail) {                                                        \
         (c)->fail = true;                                                     \
         snprintf((c)->p->error, sizeof(c)->p->error, __VA_ARGS__);            \
      }                                                                        \
   } while (0)

/* ---- sources ---- */
static K
imm(float v)
{
   uint32_t b;
   if (v == 0)
      v = 0;
   memcpy(&b, &v, 4);
   return b;
}
static bool
is_imm(K k)
{
   return !(k >> 40);
}
static float
val(K k)
{
   uint32_t b = (uint32_t)k;
   float f;
   memcpy(&f, &b, 4);
   return f;
}
static Src
reg(int r)
{
   Src s = {.on = true, .reg = r};
   memcpy(s.sw, XYZW, 4);
   return s;
}
static Src
lit(float v)
{
   Src s = {.on = true, .k = true};
   for (int i = 0; i < 4; i++)
      s.c[i] = imm(v);
   memcpy(s.sw, XYZW, 4);
   return s;
}
static Src
swz(Src s, int x, int y, int z, int w)
{
   const int o[4] = {x, y, z, w};
   Src r = s;
   for (int i = 0; i < 4; i++) {
      r.sw[i] = s.sw[o[i]];
      r.c[i] = s.c[o[i]];
   }
   return r;
}
static Src
one(Src s, int c)
{
   return swz(s, c, c, c, c);
}
static Src
neg(Src s)
{
   bool all = s.k;
   for (int i = 0; i < 4; i++)
      all &= is_imm(s.c[i]);
   if (!all) {
      s.neg = !s.neg;
      return s;
   }
   for (int i = 0; i < 4; i++) {
      float v = val(s.c[i]);
      if (s.abs)
         v = fabsf(v);
      s.c[i] = imm(s.neg ? v : -v);
   }
   s.neg = s.abs = false;
   return s;
}
static Src
absolute(Src s)
{
   s.neg = false;
   s.abs = true;
   return s;
}
static bool
is_const(const Src *s, float v, unsigned comps)
{
   if (!s->on || !s->k)
      return false;
   for (int i = 0; i < 4; i++)
      if (comps >> i & 1) {
         if (!is_imm(s->c[i]))
            return false;
         float f = val(s->c[i]);
         if (s->abs)
            f = fabsf(f);
         if (s->neg)
            f = -f;
         if (f != v)
            return false;
      }
   return true;
}

/* ---- instructions ---- */
static int
tmp(struct cc *c)
{
   if (c->regs >= MAXR) {
      BAD(c, "too many values");
      return R_TEMP;
   }
   return c->regs++;
}
static Ins *
put(struct cc *c, int kind, int op, int dst, unsigned mask, Src a, Src b, Src d)
{
   if (c->n >= MAXI) {
      BAD(c, "too long");
      return &c->i[0];
   }
   Ins *i = &c->i[c->n++];
   *i = (Ins){.kind = kind, .op = op, .dst = dst, .mask = mask, .s = {a, b, d}};
   return i;
}
static const Src none;
static Src
alu(struct cc *c, int op, unsigned mask, Src a, Src b, Src d)
{
   int t = tmp(c);
   put(c, ALU, op, t, mask, a, b, d);
   return reg(t);
}
static Src
scl(struct cc *c, int op, Src a)
{
   int t = tmp(c);
   put(c, SCL, op, t, 1, a, none, none);
   return reg(t);
}
static Ins *
mov(struct cc *c, int dst, unsigned mask, Src a)
{
   Ins *i = put(c, ALU, MAX_, dst, mask, a, a, none);
   i->dup = true;
   return i;
}

static bool
scalar(const Ins *i)
{
   return i->kind == SCL && i->op < DDX;
} /* works on a.x only */
static bool
dot(const Ins *i)
{
   return i->kind == SCL && i->op == DP3;
}
static bool
splat(const Ins *i)
{
   return i->kind == SCL && i->op != DDX && i->op != DDY;
} /* one result, for every component it writes */
static bool
lanes(const Ins *i)
{
   return i->kind == ALU || (i->kind == SCL && (i->op == DDX || i->op == DDY));
} /* writes a register, each component by itself */

/* components of source k that the result depends on */
static unsigned
need(const Ins *i, int k)
{
   (void)k;
   if (lanes(i))
      return i->mask;
   if (dot(i))
      return 7;
   switch (i->kind) {
   case SCL:
   case KILL:
   case BRK:
      return 1;
   case TEX:
      return i->tc;
   case END:
      return 15;
   default:
      return i->mask;
   }
}
static unsigned
reads(const Ins *i,
      int k) /* components of the register behind source k, 0 if it is none */
{
   unsigned m = 0;
   const Src *s = &i->s[k];
   if (!s->on || s->k)
      return 0;
   for (int c = 0; c < 4; c++)
      if (need(i, k) >> c & 1)
         m |= 1 << s->sw[c];
   return m;
}

/* An input, of which the instruction reads the components m: those that the
 * vertex shader gives the same value come from one, constants from nowhere */
static Src
input(struct cc *c, int r, unsigned m)
{
   const unsigned link = r < 8 ? c->key->link[r] : 0;
   Src s = reg(r), k = lit(0);
   unsigned konst = 0;
   for (int x = 0; x < 4; x++) {
      const unsigned l = link >> 3 * x & 7;
      if (l > 3) {
         konst |= 1 << x;
         k.c[x] = imm(l == 5);
      } else if (l)
         s.sw[x] = l - 1;
   }
   if (!(m & konst))
      return s;
   if (!(m & ~konst))
      return k;
   const int t = tmp(c);
   mov(c, t, m & ~konst, s);
   mov(c, t, m & konst, k);
   return reg(t);
}

static int current(struct cc *c, int r, unsigned m);
static Src
operand(struct cc *c, const struct tgsi_full_src_register *r, unsigned m)
{
   Src s = none;
   const int i = r->Register.Index,
             sw[4] = {r->Register.SwizzleX, r->Register.SwizzleY,
                      r->Register.SwizzleZ, r->Register.SwizzleW};
   if (r->Register.Indirect &&
       (r->Register.File != TGSI_FILE_CONSTANT || !c->picked ||
        r->Indirect.File != TGSI_FILE_ADDRESS || r->Indirect.Index ||
        r->Indirect.Swizzle || i + c->plus < 0 || i + c->plus > 1023))
      BAD(c, "indirect register");
   switch (r->Register.File) {
   case TGSI_FILE_TEMPORARY:
      s = reg(current(c, R_TEMP + i, m));
      break;
   case TGSI_FILE_INPUT:
      s = c->in_reg[i] < 0 ? lit(c->key->face) /* see mf_key */
          : c->in_reg[i] < 8 && c->key->ones >> c->in_reg[i] & 1
             ? lit(1)
             : input(c, c->in_reg[i], m);
      break;
   case TGSI_FILE_IMMEDIATE:
      s = lit(0);
      for (int k = 0; k < 4; k++)
         s.c[k] = imm(c->imm[i][k]);
      break;
   case TGSI_FILE_CONSTANT:
      s = lit(0);
      for (int k = 0; k < 4; k++) {
         if (r->Register.Indirect) {
            s.c[k] = (K)1 << 63 |
                     (K)((MF_BONE + 1024 * (c->picked - 1) + i + c->plus) << 2 | k) << 40 |
                     imm(1);
            continue;
         }
         s.c[k] = (K)1 << 63 | (K)(i << 2 | k) << 40 | imm(1);
         for (int f = 0; f < MF_FLAGS; f++)
            if (c->key->flag[f].at == (i << 2 | k) + 1)
               s.c[k] = imm(c->key->flag[f].one);
      }
      if (r->Register.Dimension && r->Dimension.Index)
         BAD(c, "second uniform buffer");
      break;
   default:
      BAD(c, "register file %s", tgsi_file_name(r->Register.File));
      return lit(0);
   }
   s = swz(s, sw[0], sw[1], sw[2], sw[3]);
   if (r->Register.Absolute) {
      s.abs = true;
      if (r->Register.File == TGSI_FILE_IMMEDIATE)
         s = neg(neg(s));
   }
   return r->Register.Negate ? neg(s) : s;
}

static void
note(struct cc *c, int file, int i, int blk)
{
   if (file == TGSI_FILE_TEMPORARY)
      c->where[i] = c->where[i] == -1 || c->where[i] == blk ? blk : -2;
}

static void
texture(struct cc *c, const struct tgsi_full_instruction *t, int op, Src a,
        int d, unsigned m, bool sat, int samp)
{
   const int tg = t->Texture.Texture;
   Ins *i;
   const uint8_t *z = samp < 8 ? c->key->swz[samp] : XYZW;
   unsigned tc = 3, from = 0, konst = 0;
   int raw = d;
   if (samp > 7) {
      BAD(c, "sampler %d", samp);
      return;
   }
   if (tg == TGSI_TEXTURE_CUBE)
      tc = 7;
   else if (tg != TGSI_TEXTURE_2D && tg != TGSI_TEXTURE_RECT &&
            tg != TGSI_TEXTURE_1D) {
      BAD(c, "texture target %s", tgsi_texture_names[tg]);
      return;
   }
   if (tg == TGSI_TEXTURE_1D)
      a = swz(a, 0, 0, 2, 3);
   const Src O1 = lit(1);
   const int wr = samp < 8 ? c->key->wrap[samp] : 0;
   if (op == TGSI_OPCODE_TXP && c->key->q1 >> samp & 1)
      op = TGSI_OPCODE_TEX;
   if (wr) {
      const Src O = lit(1);
      int t2 = tmp(c);
      if (op == TGSI_OPCODE_TXP) {
         a = alu(c, MUL, 7, a, one(scl(c, RCP, one(a, 3)), 0), none);
         op = TGSI_OPCODE_TEX;
      }
      mov(c, t2, tc | (op == TGSI_OPCODE_TXB ? 8 : 0), a);
      if (wr & 3)
         put(c, ALU, MAD, t2, wr & 3, a, O,
             neg(alu(c, FLR, wr & 3, a, none, none)));
      if (wr >> 2) { /* 1 - abs(2 * fract(x / 2) - 1) */
         unsigned w = wr >> 2;
         Src h = alu(c, MUL, w, a, lit(.5f), none);
         h = alu(c, MAD, w, h, O, neg(alu(c, FLR, w, h, none, none)));
         h = alu(c, MAD, w, h, lit(2), lit(-1));
         put(c, ALU, MAD, t2, w, neg(absolute(h)), O, O);
      }
      a = reg(t2);
   }
   if (samp < 8 && c->key->depth[samp]) {
      const float s = 255.f / 16777215;
      Src e = lit(0), r, k = lit(0);
      int t2 = tmp(c);
      e.c[0] = imm(65536 * s);
      e.c[1] = imm(256 * s);
      e.c[2] = imm(s);
      if (op == TGSI_OPCODE_TXP)
         i = put(c, TEX, MUL, t2, 7, a, one(scl(c, RCP, one(a, 3)), 0), none);
      else {
         i = put(c, TEX, MAX_, t2, 7, a, a, none);
         i->dup = true;
      }
      i->tc = tc;
      i->samp = samp;
      r = alu(c, MUL, 7, reg(t2), e, none);
      int d1 = tmp(c);
      put(c, ALU, MAD, d1, 1, one(r, 1), O1, one(r, 2));
      r = alu(c, MAD, 1, one(r, 0), O1, one(reg(d1), 0));
      for (int q = 0; q < 4; q++) {
         k.c[q] = imm(z[q] == 3 || z[q] == 5);
         if (!z[q])
            from |= 1 << q;
      } /* the texel is (depth, 0, 0, 1) */
      if (m & from)
         mov(c, d, m & from, one(r, 0));
      if (m & ~from)
         mov(c, d, m & ~from, k);
      return;
   }
   for (int k = 0; k < 4; k++)
      if (m >> k & 1) {
         if (z[k] > 3)
            konst |= 1 << k;
         else if (z[k] != k)
            from |= 1 << k;
      }
   if (from)
      raw = tmp(c);
   if (op == TGSI_OPCODE_TXP)
      i = put(c, TEX, MUL, raw, 15, a, one(scl(c, RCP, one(a, 3)), 0), none);
   else {
      i = put(c, TEX, MAX_, raw, 15, a, a, none);
      i->dup = true;
      i->bias = op == TGSI_OPCODE_TXB;
      if (i->bias)
         tc |= 8;
      else if (op != TGSI_OPCODE_TEX)
         BAD(c, "%s", tgsi_get_opcode_name(op));
   }
   i->tc = tc;
   i->samp = samp;
   i->sat = false;
   i->mask = from ? 15 : m & ~konst;
   (void)sat; /* texels are 0..1 already */
   if (!i->mask)
      c->n--;
   if (from)
      mov(c, d, m & ~konst,
          swz(reg(raw), z[0] & 3, z[1] & 3, z[2] & 3, z[3] & 3));
   if (konst) {
      Src k = lit(0);
      for (int q = 0; q < 4; q++)
         k.c[q] = imm(z[q] == 5);
      mov(c, d, konst, k);
   }
}

/* ---- branches ---- */
static int
holder(const struct cc *c, int r, int q,
       int below) /* where component q of register r is, seen from inside the
                     branches 0 to below - 1 */
{
   int h = r;
   for (int L = 0; L < below; L++) {
      const struct level *l = &c->lv[L];
      if (l->w[l->in_else][r] >> q & 1)
         h = l->s[l->in_else][r];
   }
   return h;
}
static int
shadow(struct cc *c, int L, int r)
{
   struct level *l = &c->lv[L];
   int *s = &l->s[l->in_else][r];
   if (!*s)
      *s = tmp(c);
   return *s;
}
/* The register to read components m of register r from. If they are in
 * different places, the innermost branch's shadow gets copies first */
static int
current(struct cc *c, int r, unsigned m)
{
   int h[4], first = -1;
   bool mixed = false;
   if (!c->npred || r >= c->nreal)
      return r;
   for (int q = 0; q < 4; q++)
      if (m >> q & 1) {
         h[q] = holder(c, r, q, c->npred);
         mixed |= first >= 0 && h[q] != first;
         if (first < 0)
            first = h[q];
      }
   if (!mixed)
      return first < 0 ? r : first;
   struct level *l = &c->lv[c->npred - 1];
   const int S = shadow(c, c->npred - 1, r);
   for (int q = 0; q < 4; q++) {
      unsigned g = 0;
      if (!(m >> q & 1) || h[q] == S)
         continue;
      for (int x = q; x < 4; x++)
         if (m >> x & 1 && h[x] == h[q]) {
            g |= 1 << x;
            m &= ~(1u << x);
         }
      m |= g; /* left for the test above, h[] says they are done */
      mov(c, S, g, reg(h[q]));
      for (int x = 0; x < 4; x++)
         if (g >> x & 1)
            h[x] = S;
      l->w[l->in_else][r] |= g;
   }
   return S;
}
/* Branch L's shadows into the register they stand for, as it is seen from the
 * branch around it: the then part's where its condition holds, the else
 * part's elsewhere */
static void
merge(struct cc *c, int L)
{
   struct level *l = &c->lv[L];
   const Src P = neg(one(reg(l->p_then), 0));
   for (int r = 0; r < c->nreal; r++) {
      const unsigned wt = l->w[0][r], we = l->in_else ? l->w[1][r] : 0;
      int tv[4], ev[4], t;
      unsigned all = wt | we;
      if (!all)
         continue;
      for (int q = 0; q < 4; q++)
         if (all >> q & 1) {
            const int par = holder(c, r, q, L);
            tv[q] = wt >> q & 1 ? l->s[0][r] : par;
            ev[q] = we >> q & 1 ? l->s[1][r] : par;
         }
      if (L) {
         t = shadow(c, L - 1, r);
         c->lv[L - 1].w[c->lv[L - 1].in_else][r] |= all;
      } else
         t = r;
      while (all) {
         const int q = __builtin_ctz(all);
         unsigned g = 0;
         for (int x = q; x < 4; x++)
            if (all >> x & 1 && tv[x] == tv[q] && ev[x] == ev[q])
               g |= 1 << x;
         all &= ~g;
         put(c, ALU, SEL, t, g, P, reg(tv[q]), reg(ev[q]));
      }
   }
   for (int k = 0; k < 2; k++) {
      memset(l->s[k], 0, c->nreal * sizeof *l->s[k]);
      memset(l->w[k], 0, c->nreal);
   }
}
static void
merge_all(struct cc *c) /* before a loop or a break: every register as it is */
{
   for (int L = c->npred - 1; L >= 0; L--)
      merge(c, L);
}

static struct form
form_of(const struct cc *c, const struct tgsi_full_src_register *r, int x)
{
   const struct tgsi_src_register *s = &r->Register;
   const int q = tgsi_util_get_full_src_register_swizzle(r, x);
   if (s->Indirect || s->Negate || s->Absolute || s->Dimension)
      return (struct form){0};
   if (s->File == TGSI_FILE_INPUT && s->Index < 16)
      return (struct form){.on = true, .bit = s->Index << 2 | q, .scale = 0xFFFF, .mul = 1};
   return s->File == TGSI_FILE_TEMPORARY ? c->form[s->Index][q] : (struct form){0};
}
static bool
literal(const struct cc *c, const struct tgsi_full_src_register *r, int x, float *f)
{
   if (r->Register.File != TGSI_FILE_IMMEDIATE || r->Register.Indirect)
      return false;
   *f = c->imm[r->Register.Index][tgsi_util_get_full_src_register_swizzle(r, x)];
   if (r->Register.Absolute)
      *f = fabsf(*f);
   if (r->Register.Negate)
      *f = -*f;
   return true;
}
static struct form
times(const struct cc *c, const struct tgsi_full_instruction *t, int x)
{
   for (int k = 0; k < 2; k++) {
      const struct tgsi_full_src_register *const b = &t->Src[1 - k];
      struct form f = form_of(c, &t->Src[k], x);
      float v;
      if (!f.on || f.whole || f.add != 0)
         continue;
      if (literal(c, b, x, &v)) {
         f.mul *= v;
         return f;
      }
      if (b->Register.File == TGSI_FILE_CONSTANT && f.scale == 0xFFFF &&
          !b->Register.Indirect && !b->Register.Negate && !b->Register.Absolute &&
          !(b->Register.Dimension && b->Dimension.Index)) {
         f.scale = b->Register.Index << 2 | tgsi_util_get_full_src_register_swizzle(b, x);
         return f;
      }
   }
   return (struct form){0};
}
static struct form
plus(struct form f, bool known, float v)
{
   if (!known)
      f.on = false;
   *(f.whole ? &f.plus : &f.add) += v;
   return f;
}
/* Follows the forms through one instruction. True: it was an address, which
   gives the program nothing itself */
static bool
address(struct cc *c, const struct tgsi_full_instruction *t)
{
   const int op = t->Instruction.Opcode;
   const struct tgsi_dst_register *const o = &t->Dst[0].Register;
   struct form f[4] = {{0}};
   if (!t->Instruction.NumDstRegs)
      return false;
   for (int x = 0; x < 4 && !c->npred && !c->loops && !t->Instruction.Saturate; x++) {
      float v = 0;
      if (!(o->WriteMask >> x & 1))
         continue;
      switch (op) {
      case TGSI_OPCODE_MOV:
         f[x] = form_of(c, &t->Src[0], x);
         break;
      case TGSI_OPCODE_MUL:
         f[x] = times(c, t, x);
         break;
      case TGSI_OPCODE_MAD: {
         const bool known = literal(c, &t->Src[2], x, &v);
         f[x] = plus(times(c, t, x), known, v);
         break;
      }
      case TGSI_OPCODE_ADD:
         for (int k = 0; k < 2 && !f[x].on; k++) {
            const bool known = literal(c, &t->Src[1 - k], x, &v);
            f[x] = plus(form_of(c, &t->Src[k], x), known, v);
         }
         break;
      case TGSI_OPCODE_TRUNC: /* of whole numbers */
      case TGSI_OPCODE_FLR:
      case TGSI_OPCODE_ARL:
         f[x] = form_of(c, &t->Src[0], x);
         f[x].on &= op != TGSI_OPCODE_TRUNC || f[x].whole;
         f[x].on &= f[x].plus == floorf(f[x].plus);
         f[x].whole = true;
         break;
      }
   }
   if (o->File == TGSI_FILE_ADDRESS) {
      const struct form *const a = &f[0];
      c->picked = 0;
      if (!c->vkey || op != TGSI_OPCODE_ARL || o->Index || o->WriteMask != 1)
         BAD(c, "destination ADDR");
      else if (a->on && fabsf(a->plus) < 1024) {
         struct mf_prog *const p = c->p;
         unsigned k = 0;
         while (k < p->addrs && (p->addr[k].bit != a->bit || p->addr[k].scale != a->scale ||
                                 p->addr[k].mul != a->mul || p->addr[k].add != a->add))
            k++;
         if (k == p->addrs && k < MF_ADDRS)
            p->addr[p->addrs++] = (struct mf_addr){a->bit, a->scale, a->mul, a->add};
         c->picked = k < p->addrs ? k + 1 : 0;
         c->plus = a->plus;
      }
      return true;
   }
   if (o->File == TGSI_FILE_TEMPORARY)
      for (int x = 0; x < 4; x++)
         if (o->WriteMask >> x & 1)
            c->form[o->Index][x] = f[x];
   return false;
}

static void
instruction(struct cc *c, const struct tgsi_full_instruction *t)
{
   if (c->vkey && address(c, t))
      return;
   const int op = t->Instruction.Opcode;
   const bool sat = t->Instruction.Saturate;
   Src a = none, b = none, d = none, P = none;
   const int ns = t->Instruction.NumSrcRegs;
   const bool tex = t->Instruction.Texture;
   const int nop = ns - (tex ? 1 : 0);
   for (int k = 0; k < nop && k < 3; k++) {
      unsigned used = 0; /* components of the register, after the swizzle */
      if (op == TGSI_OPCODE_KILL_IF)
         for (int x = 0; x < 4; x++)
            used |= 1 << tgsi_util_get_full_src_register_swizzle(&t->Src[k], x);
      else
         used = tgsi_util_get_inst_usage_mask(t, k);
      *(k == 0 ? &a : k == 1 ? &b : &d) = operand(c, &t->Src[k], used);
   }
   if (c->npred)
      P = one(reg(c->pred[c->npred - 1]), 0);
   const Src ONE = lit(1), ZERO = lit(0), T = c->npred ? P : ONE;
   switch (op) {
   case TGSI_OPCODE_IF:
   case TGSI_OPCODE_UIF: {
      int p = tmp(c);
      if (c->npred >= 31) {
         BAD(c, "branches too deep");
         return;
      }
      if (c->npred)
         put(c, ALU, MUL, p, 1, one(a, 0), P, none);
      else
         mov(c, p, 1, one(a, 0));
      struct level *l = &c->lv[c->npred];
      *l = (struct level){.p_then = p};
      for (int k = 0; k < 2; k++) {
         l->s[k] = calloc(c->nreal, sizeof *l->s[k]);
         l->w[k] = calloc(c->nreal, 1);
         if (!l->s[k] || !l->w[k])
            BAD(c, "memory");
      }
      c->pred[c->npred++] = p;
      return;
   }
   case TGSI_OPCODE_ELSE: {
      int p = tmp(c);
      c->npred--;
      if (c->npred)
         put(c, ALU, MAD, p, 1, one(reg(c->pred[c->npred - 1]), 0), ONE,
             neg(P));
      else
         put(c, ALU, SGE, p, 1, neg(P), ZERO, none);
      c->lv[c->npred].in_else = true;
      c->pred[c->npred++] = p;
      return;
   }
   case TGSI_OPCODE_ENDIF: {
      struct level *l = &c->lv[c->npred - 1];
      if (c->fail)
         return;
      merge(c, c->npred - 1);
      for (int k = 0; k < 2; k++) {
         free(l->s[k]);
         free(l->w[k]);
         l->s[k] = NULL;
         l->w[k] = NULL;
      }
      c->npred--;
      return;
   }
   case TGSI_OPCODE_BGNLOOP:
      if (c->loops++) {
         BAD(c, "a loop inside a loop");
         return;
      }
      if (c->npred) { /* a write in the loop is carried to its next round */
         merge_all(c);
         c->noshadow = true;
      }
      put(c, LOOP, 0, -1, 0, none, none, none)->n = 255;
      return;
   case TGSI_OPCODE_ENDLOOP:
      c->loops--;
      c->noshadow = false;
      put(c, ENDLOOP, 0, -1, 0, none, none, none);
      return;
   case TGSI_OPCODE_BRK:
      if (c->npred && !c->noshadow)
         merge_all(c); /* a pixel that leaves runs nothing up to the loop's end */
      put(c, BRK, MAX_, -1, 0, T, T, none)->dup = true;
      return;
   case TGSI_OPCODE_KILL:
      put(c, KILL, MAX_, -1, 0, T, T, none)->dup = true;
      c->p->kill = true;
      return;
   case TGSI_OPCODE_KILL_IF:
      for (int k = 0; k < 4; k++) {
         bool seen = false;
         for (int q = 0; q < k; q++)
            seen |= a.k ? a.c[q] == a.c[k] : a.sw[q] == a.sw[k];
         if (seen || (a.k && is_imm(a.c[k]) && val(a.c[k]) >= 0))
            continue;
         if (c->npred)
            put(c, KILL, MUL, -1, 0, alu(c, SLT, 1, one(a, k), ZERO, none), P,
                none);
         else
            put(c, KILL, SLT, -1, 0, one(a, k), ZERO, none);
         c->p->kill = true;
      }
      return;
   case TGSI_OPCODE_END:
   case TGSI_OPCODE_NOP:
      return;
   }
   if (!t->Instruction.NumDstRegs) {
      BAD(c, "%s", tgsi_get_opcode_name(op));
      return;
   }
   const struct tgsi_dst_register *o = &t->Dst[0].Register;
   const unsigned m = o->WriteMask;
   int real;
   if (o->File == TGSI_FILE_TEMPORARY)
      real = R_TEMP + o->Index;
   else if (o->File == TGSI_FILE_OUTPUT)
      real = c->out_reg[o->Index];
   else {
      BAD(c, "destination %s", tgsi_file_name(o->File));
      return;
   }
   const bool guard =
      c->npred && !(o->File == TGSI_FILE_TEMPORARY && c->where[o->Index] >= 0);
   int D = real;
   if (guard && c->noshadow)
      D = tmp(c);
   else if (guard) {
      struct level *l = &c->lv[c->npred - 1];
      D = shadow(c, c->npred - 1, real);
      l->w[l->in_else][real] |= m;
   }
#define OUT(op, a, b, d) put(c, ALU, op, D, m, a, b, d)->sat = sat
#define SC(op, a)        put(c, SCL, op, D, m, a, none, none)->sat = sat
#define X(s)             one(s, 0)
   switch (op) {
   case TGSI_OPCODE_MOV:
      mov(c, D, m, a)->sat = sat;
      break;
   case TGSI_OPCODE_ADD:
      OUT(MAD, a, ONE, b);
      break;
   case TGSI_OPCODE_MUL:
      OUT(MUL, a, b, none);
      break;
   case TGSI_OPCODE_MAD:
      OUT(MAD, a, b, d);
      break;
   case TGSI_OPCODE_MIN:
      OUT(MIN_, a, b, none);
      break;
   case TGSI_OPCODE_MAX:
      OUT(MAX_, a, b, none);
      break;
   case TGSI_OPCODE_SLT:
      OUT(SLT, a, b, none);
      break;
   case TGSI_OPCODE_SGE:
      OUT(SGE, a, b, none);
      break;
   case TGSI_OPCODE_SEQ:
   case TGSI_OPCODE_SNE: {
      Src e = is_const(&b, 0, m)   ? a
              : is_const(&a, 0, m) ? b
                                   : alu(c, MAD, m, a, ONE, neg(b));
      OUT(op == TGSI_OPCODE_SEQ ? SGE : SLT, neg(absolute(e)), ZERO, none);
      break;
   }
   case TGSI_OPCODE_CMP: {
      int lo = 0, hi = 0;
      for (int k = 0; k < 4; k++)
         if (m >> k & 1) {
            if (a.k && is_imm(a.c[k]) && !a.neg && !a.abs) {
               if (val(a.c[k]) < 0)
                  lo++;
               else
                  hi++;
            } else
               lo = hi = 99;
         }
      if (!lo || !hi)
         mov(c, D, m, lo ? b : d)->sat = sat;
      else
         OUT(SEL, a, b, d);
      break;
   }
   case TGSI_OPCODE_LRP:
      OUT(MAD, a, alu(c, MAD, m, b, ONE, neg(d)), d);
      break;
   case TGSI_OPCODE_FLR:
      OUT(FLR, a, none, none);
      break;
   case TGSI_OPCODE_FRC:
      if (c->key->narrow && __builtin_popcount(m) < 4) {
         /* one for each value: a clock each. Of four, FLR and MAD take four too */
         const bool own = !a.k && a.reg == D;
         const int to = own ? tmp(c) : D;
         for (unsigned left = m; left;) {
            const int x = __builtin_ctz(left);
            unsigned w = 0;
            for (int y = x; y < 4; y++)
               if (left >> y & 1 &&
                   (a.k ? a.c[y] == a.c[x] : a.sw[y] == a.sw[x]))
                  w |= 1 << y;
            put(c, SCL, FRC, to, w, one(a, x), ONE, ZERO)->sat = sat;
            left &= ~w;
         }
         if (own)
            mov(c, D, m, reg(to));
         break;
      }
      OUT(MAD, a, ONE, neg(alu(c, FLR, m, a, none, none)));
      break;
   case TGSI_OPCODE_CEIL:
      mov(c, D, m, neg(alu(c, FLR, m, neg(a), none, none)))->sat = sat;
      break;
   case TGSI_OPCODE_TRUNC: {
      Src e = alu(c, FLR, m, absolute(a), none, none);
      OUT(SEL, a, neg(e), e);
      break;
   }
   case TGSI_OPCODE_ROUND:
      OUT(FLR, alu(c, MAD, m, a, ONE, lit(.5)), none, none);
      break;
   case TGSI_OPCODE_SSG: {
      Src e = alu(c, SLT, m, ZERO, a, none);
      OUT(MAD, e, ONE, neg(alu(c, SLT, m, a, ZERO, none)));
      break;
   }
   case TGSI_OPCODE_DP2:
      if (c->key->dot &&
          (a.k || b.k)) { /* as a product of three, if one can have a 0 there */
         Src *z = b.k ? &b : &a;
         z->c[2] = imm(0);
         put(c, SCL, DP3, D, m, a, b, none)->sat = sat;
         break;
      } else {
         Src e = alu(c, MUL, 3, a, b, none);
         OUT(MAD, X(e), ONE, one(e, 1));
         break;
      }
   case TGSI_OPCODE_DP3:
      if (c->key->dot) {
         put(c, SCL, DP3, D, m, a, b, none)->sat = sat;
         break;
      } else {
         Src e = alu(c, MUL, 7, a, b, none),
             f = alu(c, MAD, 1, e, ONE, one(e, 1));
         OUT(MAD, X(f), ONE, one(e, 2));
         break;
      }
   case TGSI_OPCODE_DP4:
      if (c->key->dot) {
         Src e = scl(c, DP3, a);
         c->i[c->n - 1].s[1] = b;
         OUT(MAD, one(a, 3), one(b, 3), X(e));
         break;
      } else {
         Src e = alu(c, MUL, 15, a, b, none),
             f = alu(c, MAD, 3, e, ONE, swz(e, 2, 3, 2, 3));
         OUT(MAD, X(f), ONE, one(f, 1));
         break;
      }
   case TGSI_OPCODE_RCP:
      SC(RCP, a);
      break;
   case TGSI_OPCODE_DDX:
   case TGSI_OPCODE_DDY:
      put(c, SCL, op == TGSI_OPCODE_DDX ? DDX : DDY, D, m, a, ONE, neg(a))->sat =
         sat;
      break;
   case TGSI_OPCODE_RSQ:
      SC(RSQ, a);
      break;
   case TGSI_OPCODE_EX2:
      SC(EXP2, a);
      break;
   case TGSI_OPCODE_LG2:
      SC(LOG2, a);
      break;
   case TGSI_OPCODE_SQRT: {
      Src e = scl(c, RSQ, a);
      OUT(MUL, X(e), absolute(X(a)), none);
      break;
   }
   case TGSI_OPCODE_DIV: {
      int t2 = tmp(c), n = 0, w[4] = {0}, from[4];
      Src q = reg(t2);
      for (int k = 0; k < 4; k++)
         if (m >> k & 1) {
            int j = 0;
            while (j < n &&
                   !(b.k ? b.c[from[j]] == b.c[k] : b.sw[from[j]] == b.sw[k]))
               j++;
            if (j == n) {
               from[n++] = k;
               put(c, SCL, RCP, t2, 1 << j, one(b, k), none, none);
            }
            w[k] = j;
         }
      OUT(MUL, a, swz(q, w[0], w[1], w[2], w[3]), none);
      break;
   }
   case TGSI_OPCODE_POW:
      SC(EXP2, alu(c, MUL, 1, X(scl(c, LOG2, a)), X(b), none));
      break;
   case TGSI_OPCODE_SIN:
   case TGSI_OPCODE_COS: { /* turns, then -1..1, then a parabola refined once:
                              error below 0.0011 */
      Src e = alu(c, MAD, 1, X(a), lit(.15915494f),
                  lit(op == TGSI_OPCODE_SIN ? .5f : .75f));
      e = alu(c, MAD, 1, e, ONE, neg(alu(c, FLR, 1, e, none, none)));
      e = alu(c, MAD, 1, e, lit(2), lit(-1));
      Src p = alu(c, MUL, 1, alu(c, MAD, 1, neg(absolute(e)), lit(4), lit(4)),
                  e, none);
      Src q = alu(c, MUL, 1, p, absolute(p), none),
          r = alu(c, MUL, 1, p, lit(.775f), none);
      OUT(MAD, X(q), lit(.225f), X(r));
      break;
   }
   default:
      if (tex)
         texture(c, t, op, a, D, m, sat, t->Src[ns - 1].Register.Index);
      else
         BAD(c, "%s", tgsi_get_opcode_name(op));
   }
   if (guard && c->noshadow)
      put(c, ALU, SEL, real, m, neg(P), reg(D), reg(real));
}

/* ---- uniform scalars of an instruction ---- */
static int
scalars(const Ins *i, K out[12])
{
   int n = 0;
   for (int k = 0; k < 3; k++) {
      const Src *s = &i->s[k];
      unsigned nd = need(i, k);
      if (!s->on || !s->k || (k == 1 && !scalar(i) && is_const(s, 1, nd)))
         continue;
      for (int c = 0; c < 4; c++)
         if (nd >> c & 1) {
            int j = 0;
            while (j < n && out[j] != s->c[c])
               j++;
            if (j == n)
               out[n++] = s->c[c];
         }
   }
   return n;
}

static bool
flow(const Ins *i)
{
   return i->kind == LOOP || i->kind == ENDLOOP;
}

static bool
known(const Src *s, unsigned comps)
{
   if (!s->on || !s->k)
      return false;
   for (int i = 0; i < 4; i++)
      if (comps >> i & 1 && !is_imm(s->c[i]))
         return false;
   return true;
}
static float
value(const Src *s, int i)
{
   float f = val(s->c[i]);
   if (s->abs)
      f = fabsf(f);
   return s->neg ? -f : f;
}
static bool
same(const Src *a, const Src *b, unsigned comps) /* apart from the sign */
{
   if (a->k != b->k || a->abs != b->abs || (!a->k && a->reg != b->reg))
      return false;
   for (int i = 0; i < 4; i++)
      if (comps >> i & 1 && (a->k ? a->c[i] != b->c[i] : a->sw[i] != b->sw[i]))
         return false;
   return true;
}
static void
copy_of(Ins *i, Src s)
{
   i->op = MAX_;
   i->dup = true;
   i->s[0] = i->s[1] = s;
   i->s[2] = none;
}

/* the last instruction before n, in the same part of the flow, that writes the
   component: -1 if there is none */
static int
writer(const Ins *p, int n, int reg, int comp)
{
   while (--n >= 0 && !flow(&p[n]))
      if (p[n].dst == reg && p[n].mask >> comp & 1)
         return n;
   return -1;
}

static int /* how many sources of the program read the component */
uses(const struct cc *c, int reg, int comp)
{
   int n = 0;
   for (int j = 0; j < c->n; j++)
      for (int k = 0; k < 3; k++)
         n += c->i[j].s[k].reg == reg && reads(&c->i[j], k) >> comp & 1;
   return n;
}
static int /* the component of a register that source k reads, -1 if none or
              more than one */
only(const Ins *i, int k)
{
   const unsigned m = reads(i, k);
   return util_is_power_of_two_nonzero(m) ? ffs(m) - 1 : -1;
}

/* What gives component x of register r before instruction n, if it is 1 where
 * a < b (SLT) or a >= b (SGE) holds and 0 elsewhere: that comparison, made at
 * *at. A "not" of such a value, -|y| >= 0, turns it round, which is exact: f24
 * has no NaN. */
static bool
compare_of(const Ins *p, int n, int r, int x, int *at, int *op, Src *a, Src *b)
{
   for (int j = n - 1; j >= 0; j--) {
      const Ins *q = &p[j];
      if (flow(q))
         return false;
      if (q->dst != r || !(q->mask >> x & 1))
         continue;
      if (q->kind != ALU || (q->op != SLT && q->op != SGE))
         return false;
      const Src y = q->s[0];
      if (q->op == SGE && !y.k && y.neg && y.abs && is_const(&q->s[1], 0, 1 << x)) {
         if (!compare_of(p, j, y.reg, y.sw[x], at, op, a, b))
            return false;
         *op = *op == SLT ? SGE : SLT;
         return true;
      }
      *at = j;
      *op = q->op;
      *a = one(q->s[0], x);
      *b = one(q->s[1], x);
      return true;
   }
   return false;
}

/* ---- loops whose rounds are known ----
   A loop is written out, round after round, if what ends it follows from
   constants alone: small whole numbers and halves, which f24 counts exactly. At
   most a bank of the core's program memory. */
enum { ROUNDS = 32, BANK = 240 };
static bool
exact(float f)
{
   return fabsf(f) <= 32768 && 2 * f == floorf(2 * f);
}
struct state {
   float (*v)[4];
   uint8_t *known;
};
static bool
get(const struct state *s, const Src *a, int x, float *f)
{
   if (a->k) {
      if (!is_imm(a->c[x]))
         return false;
      *f = value(a, x);
   } else {
      if (!(s->known[a->reg] >> a->sw[x] & 1))
         return false;
      *f = s->v[a->reg][a->sw[x]];
      if (a->abs)
         *f = fabsf(*f);
      if (a->neg)
         *f = -*f;
   }
   return exact(*f);
}
/* follows one instruction. True: it only gives constants, which are in *to */
static bool
step(struct state *s, const Ins *i, Src *to)
{
   float r[4] = {0};
   unsigned ok = 0;
   if (i->dst < 0)
      return false;
   for (int x = 0; x < 4 && i->kind == ALU; x++) {
      float a, b, d = 0;
      if (!(i->mask >> x & 1) || !get(s, &i->s[0], x, &a) ||
          !get(s, &i->s[1], x, &b) ||
          (i->s[2].on && !get(s, &i->s[2], x, &d)))
         continue;
      switch (i->op) {
      case MUL:
         r[x] = a * b;
         break;
      case MAD:
         r[x] = a * b + d;
         break;
      case MIN_:
         r[x] = MIN2(a, b);
         break;
      case MAX_:
         r[x] = MAX2(a, b);
         break;
      case SLT:
         r[x] = a < b;
         break;
      case SGE:
         r[x] = a >= b;
         break;
      default:
         continue;
      }
      if (i->sat)
         r[x] = CLAMP(r[x], 0, 1);
      ok |= (unsigned)exact(r[x]) << x;
   }
   *to = lit(0);
   for (int x = 0; x < 4; x++)
      if (ok >> x & 1) {
         s->v[i->dst][x] = r[x];
         to->c[x] = imm(r[x]);
      }
   s->known[i->dst] = (s->known[i->dst] & ~i->mask) | ok;
   return ok == i->mask;
}
static void
unroll(struct cc *c)
{
   bool any = false;
   for (int n = 0; n < c->n; n++)
      any |= c->i[n].kind == LOOP;
   if (!any || c->n > BANK)
      return;
   Ins *const p = c->i, *const o = malloc(MAXI * sizeof *o);
   struct state s = {calloc(c->regs, sizeof *s.v), calloc(c->regs, 1)};
   int m = 0;
   Src v;
   if (!o || !s.v || !s.known) {
      BAD(c, "memory");
      goto out;
   }
   for (int n = 0; n < c->n; n++) {
      if (p[n].kind != LOOP) {
         step(&s, &p[n], &v);
         o[m++] = p[n];
         continue;
      }
      const int start = m;
      int end = n, state = 0; /* 1: left, 2: not known */
      while (p[end].kind != ENDLOOP)
         end++;
      for (int round = 0; !state; round++) {
         if (round > ROUNDS)
            state = 2;
         for (int j = n + 1; j < end && !state; j++) {
            float f;
            if (m + c->n - end > BANK)
               state = 2;
            else if (p[j].kind == BRK) {
               state = !get(&s, &p[j].s[0], 0, &f) ? 2 : f != 0;
            } else {
               o[m] = p[j];
               if (step(&s, &p[j], &v)) {
                  copy_of(&o[m], v);
                  o[m].sat = false;
               }
               m++;
            }
         }
      }
      if (state == 2) {
         m = start;
         memset(s.known, 0, c->regs);
         memcpy(&o[m], &p[n], (end + 1 - n) * sizeof *p);
         m += end + 1 - n;
      }
      n = end;
   }
   memcpy(p, o, m * sizeof *p);
   c->n = m;
out:
   free(o);
   free(s.v);
   free(s.known);
}

/* ---- one register for each value ----
   A temporary that is written again, with nothing of what it held read after
   that, goes on as another register: the passes below give up where a source is
   overwritten. Only inside a part of the flow that the new value does not leave */
static void
split(struct cc *c)
{
   Ins *const p = c->i;
   bool loops = false;
   for (int n = 0; n < c->n; n++)
      loops |= p[n].kind == LOOP;
   for (int n = 1; n < c->n && c->regs < MAXR / 2; n++) {
      const int r = p[n].dst;
      if (r < R_TEMP)
         continue;
      bool before = false, ok = true;
      for (int j = 0; j < n; j++) {
         before |= p[j].dst == r;
         for (int k = 0; k < 3; k++)
            ok &= !loops || !reads(&p[j], k) || p[j].s[k].reg != r;
      }
      if (!before)
         continue;
      unsigned have = p[n].mask;
      int end = n + 1;
      for (; end < c->n && !flow(&p[end]) && p[end].kind != BRK; end++) {
         for (int k = 0; k < 3; k++)
            if (reads(&p[end], k) && p[end].s[k].reg == r)
               ok &= !(reads(&p[end], k) & ~have);
         if (p[end].dst == r)
            have |= p[end].mask;
      }
      for (int j = end; j < c->n; j++)
         for (int k = 0; k < 3; k++)
            ok &= !reads(&p[j], k) || p[j].s[k].reg != r;
      if (!ok)
         continue;
      const int t = tmp(c);
      p[n].dst = t;
      for (int j = n + 1; j < end; j++) {
         for (int k = 0; k < 3; k++)
            if (p[j].s[k].on && !p[j].s[k].k && p[j].s[k].reg == r)
               p[j].s[k].reg = t;
         if (p[j].dst == r)
            p[j].dst = t;
      }
   }
}

/* Does the instruction give the components x and y of its register one value? */
static bool
twins(const Ins *i, int x, int y)
{
   if (splat(i))
      return true;
   if (i->kind != ALU)
      return false;
   for (int k = 0; k < 3; k++) {
      const Src *const s = &i->s[k];
      if (s->on && (s->k ? s->c[x] != s->c[y] : s->sw[x] != s->sw[y]))
         return false;
   }
   return true;
}

/* Of components that are one value the first is read: the others need not be
 * written, and a colour is seen to be grey. (Not by a derivative, which also
 * reads pixels that have left the loop) */
static bool
firsts(struct cc *c)
{
   bool changed = false;
   Ins *const p = c->i;
   for (int n = 0; n < c->n; n++)
      for (int k = 0; k < 3 && !(p[n].kind == SCL && !splat(&p[n])); k++) {
         Src *const s = &p[n].s[k];
         for (int x = 0; x < 4 && s->on && !s->k; x++) {
            const int y = s->sw[x],
                      w = need(&p[n], k) >> x & 1 ? writer(p, n, s->reg, y) : -1;
            for (int z = 0; z < y && w >= 0; z++)
               if (p[w].mask >> z & 1 && twins(&p[w], z, y) &&
                   writer(p, n, s->reg, z) == w) {
                  s->sw[x] = z;
                  changed = true;
                  break;
               }
         }
      }
   return changed;
}

/* the components of the colour that something uses */
static unsigned
colour(const struct cc *c)
{
   return c->key->no_alpha && !c->vkey ? 7 : 15;
}

static bool
optimise(struct cc *c, uint8_t *live, uint8_t *any)
{
   bool changed = firsts(c);
   Ins *p = c->i;
   K tmpk[12];
   for (int n = 0; n < c->n;
        n++) { /* sums and products with 0, 1 or only known values */
      Ins *i = &p[n];
      const unsigned m = i->mask;
      if (i->kind != ALU || (i->op != MUL && i->op != MAD))
         continue;
      const bool add = i->op == MAD;
      const Src a = i->s[0], b = i->s[1], d = add ? i->s[2] : lit(0);
      if (known(&a, m) && known(&b, m) && known(&d, m)) {
         Src r = lit(0);
         for (int k = 0; k < 4; k++)
            if (m >> k & 1)
               r.c[k] = imm(value(&a, k) * value(&b, k) + value(&d, k));
         copy_of(i, r);
         changed = true;
      } else if (is_const(&a, 0, m) || is_const(&b, 0, m)) {
         copy_of(i, d);
         changed = true;
      } else if (is_const(&d, 0, m) &&
                 (is_const(&a, 1, m) || is_const(&b, 1, m))) {
         copy_of(i, is_const(&a, 1, m) ? b : a);
         changed = true;
      }
   }
   for (int n = 0; n < c->n;
        n++) { /* a register copied in two parts: one copy, at the first */
      const Ins i = p[n];
      const Src s = i.s[0];
      if (i.kind != ALU || i.op != MAX_ || !i.dup || i.sat || s.k ||
          i.dst == s.reg)
         continue;
      for (int j = n - 1; j >= 0; j--) {
         Ins *q = &p[j];
         bool used = false;
         if (flow(q) || q->dst == s.reg)
            break;
         if (q->dst == i.dst) {
            if (q->kind != ALU || q->op != MAX_ || !q->dup || q->sat ||
                q->s[0].k || q->s[0].reg != s.reg || q->s[0].neg != s.neg ||
                q->s[0].abs != s.abs || q->mask & i.mask)
               break;
            for (int x = 0; x < 4; x++)
               if (i.mask >> x & 1)
                  q->s[0].sw[x] = s.sw[x];
            q->s[1] = q->s[0];
            q->mask |= i.mask;
            memmove(&p[n], &p[n + 1], (c->n - n - 1) * sizeof *p);
            c->n--;
            n--;
            changed = true;
            break;
         }
         for (int k = 0; k < 3; k++)
            used |= q->s[k].on && !q->s[k].k && q->s[k].reg == i.dst &&
                    reads(q, k) & i.mask;
         if (used)
            break;
      }
   }
   for (int n = 0; n < c->n; n++) { /* a * b + (d - a * b) is d */
      Ins *i = &p[n];
      const Src r = i->s[2];
      if (i->kind != ALU || i->op != MAD || r.k || r.neg || r.abs)
         continue;
      for (int j = n - 1; j >= 0; j--) {
         const Ins *q = &p[j];
         if (flow(q))
            break;
         if (q->dst != r.reg)
            continue;
         bool ok = q->kind == ALU && q->op == MAD && !q->sat;
         int w[4], lo = __builtin_ctz(i->mask);
         for (int x = 0; x < 4; x++) {
            if (i->mask >> x & 1)
               ok &= q->mask >> r.sw[x] & 1;
            w[x] = r.sw[i->mask >> x & 1 ? x : lo];
         }
         for (int k = 0; k < 3; k++)
            if (q->s[k].on && !q->s[k].k)
               for (int y = j; y < n; y++)
                  ok &= p[y].dst != q->s[k].reg;
         if (!ok)
            break;
         const Src a = swz(q->s[0], w[0], w[1], w[2], w[3]),
                   b = swz(q->s[1], w[0], w[1], w[2], w[3]),
                   d = swz(q->s[2], w[0], w[1], w[2], w[3]);
         if ((i->s[0].neg ^ i->s[1].neg) == (a.neg ^ b.neg))
            break;
         if ((same(&a, &i->s[0], i->mask) && same(&b, &i->s[1], i->mask)) ||
             (same(&a, &i->s[1], i->mask) && same(&b, &i->s[0], i->mask))) {
            copy_of(i, d);
            changed = true;
         }
         break;
      }
   }
   for (int n = 0; n < c->n; n++) { /* a selection by a known value is a copy */
      Ins *i = &p[n];
      const Src *a = &i->s[0];
      int lo = 0, hi = 0;
      if (i->kind != ALU || i->op != SEL || !a->k)
         continue;
      for (int k = 0; k < 4; k++)
         if (i->mask >> k & 1) {
            float v = is_imm(a->c[k]) ? val(a->c[k]) : 0;
            if (a->abs)
               v = fabsf(v);
            if (a->neg)
               v = -v;
            if (!is_imm(a->c[k]))
               lo = hi = 99;
            else if (v < 0)
               lo++;
            else
               hi++;
         }
      if (lo && hi)
         continue;
      const Src s = i->s[lo ? 1 : 2];
      i->op = MAX_;
      i->dup = true;
      i->s[0] = i->s[1] = s;
      i->s[2] = none;
      changed = true;
   }
   for (int n = 0; n < c->n; n++) { /* forward copies */
      const Ins i = p[n];
      const Src s = i.s[0];
      if (i.kind != ALU || i.op != MAX_ || !i.dup || i.sat ||
          (i.dst >= R_OUT && i.dst < R_TEMP) || (!s.k && s.reg == i.dst))
         continue;
      for (int j = n + 1; j < c->n; j++) {
         Ins *q = &p[j];
         if (flow(q))
            break;
         for (int k = 0; k < 3; k++) {
            const Src r = q->s[k];
            unsigned nd = need(q, k), all = 1;
            int w[4], lo = __builtin_ctz(i.mask);
            if (!r.on || r.k || r.reg != i.dst)
               continue;
            for (int x = 0; x < 4; x++) {
               if (nd >> x & 1)
                  all &= i.mask >> r.sw[x];
               w[x] = i.mask >> r.sw[x] & 1 ? r.sw[x] : lo;
            }
            if (!all)
               continue;
            Src t = swz(s, w[0], w[1], w[2], w[3]);
            if (r.abs) {
               t.neg = false;
               t.abs = true;
            }
            t.neg = t.neg != r.neg;
            Ins was = *q;
            q->s[k] = t;
            if (q->dup)
               q->s[0] = q->s[1] = t;
            if (t.k && scalars(q, tmpk) > 4) {
               *q = was;
               continue;
            }
            changed = true;
         }
         if (q->dst >= 0 && ((q->dst == i.dst && q->mask & i.mask) ||
                             (!s.k && q->dst == s.reg)))
            break;
      }
   }
   for (int n = 0; n < c->n; n++) { /* a pixel discarded where -x < 0, x a
                                       comparison: the comparison itself */
      Ins *i = &p[n];
      const Src x = i->s[0];
      int at, op;
      Src a, b;
      if (i->kind != KILL || i->op != SLT || x.k || !x.neg || x.abs ||
          !is_const(&i->s[1], 0, 1) ||
          !compare_of(p, n, x.reg, x.sw[0], &at, &op, &a, &b))
         continue;
      bool ok = true; /* what the comparison read, unchanged up to here */
      for (int k = 0; k < 2; k++) {
         const Src *s = k ? &b : &a;
         for (int y = at; ok && !s->k && y < n; y++)
            ok = p[y].dst != s->reg || !(p[y].mask >> s->sw[0] & 1);
      }
      if (!ok)
         continue;
      i->op = op;
      i->dup = false;
      i->s[0] = a;
      i->s[1] = b;
      i->s[2] = none;
      changed = true;
   }
   for (int n = 0; n < c->n;
        n++) { /* coordinates worked out inside the texture instruction */
      Ins *i = &p[n];
      const Src r = i->s[0];
      if (i->kind != TEX || i->op != MAX_ || !i->dup || r.k || r.neg || r.abs)
         continue;
      for (int j = n - 1; j >= 0; j--) {
         const Ins *q = &p[j];
         if (flow(q))
            break;
         if (q->dst != r.reg)
            continue;
         bool ok =
            q->kind == ALU && !q->sat && !(q->dst >= R_OUT && q->dst < R_TEMP);
         int w[4], lo = __builtin_ctz(i->tc);
         for (int x = 0; x < 4; x++) {
            if (i->tc >> x & 1)
               ok &= q->mask >> r.sw[x] & 1;
            w[x] = r.sw[i->tc >> x & 1 ? x : lo];
         }
         for (int k = 0; k < 3; k++)
            if (q->s[k].on && !q->s[k].k)
               for (int y = j; y < n; y++)
                  ok &= p[y].dst != q->s[k].reg;
         if (ok) {
            i->op = q->op;
            i->dup = q->dup;
            for (int k = 0; k < 3; k++)
               i->s[k] =
                  q->s[k].on ? swz(q->s[k], w[0], w[1], w[2], w[3]) : none;
            changed = true;
         }
         break;
      }
   }
   for (int n = 0; n < c->n; n++) { /* a square root, 1 / (1 / sqrt(x)) or
                                       abs(x) / sqrt(x): the absolute value of y
                                       if x is y * y (the length of a float) */
      Ins *i = &p[n];
      const bool whole = i->kind == ALU && i->op == MUL;
      Src r = one(i->s[whole], __builtin_ctz(i->mask | 16));
      if (!(whole || (i->kind == SCL && i->op == RCP)) || r.k || r.neg)
         continue;
      if (!whole)
         r = one(i->s[0], 0);
      const int j = writer(p, n, r.reg, r.sw[0]);
      if (j < 0 || p[j].kind != SCL || p[j].op != RSQ || p[j].sat)
         continue;
      const Src x = one(p[j].s[0], 0);
      bool ok = !x.k; /* x is still there */
      for (int k = j; k < n && ok; k++)
         ok = p[k].dst != x.reg;
      if (whole) {
         const Src *const t = &i->s[0];
         ok &= !t->k && t->abs && !t->neg && t->reg == x.reg;
         for (int k = 0; k < 4 && ok; k++)
            ok = !(i->mask >> k & 1) ||
                 (t->sw[k] == x.sw[0] && i->s[1].sw[k] == r.sw[0]);
         if (!ok)
            continue;
      }
      const int m = x.k ? -1 : writer(p, j, x.reg, x.sw[0]);
      Src y = none;
      if (m >= 0 && p[m].kind == ALU && p[m].op == MUL && !p[m].sat) {
         const Src b = one(p[m].s[1], x.sw[0]);
         y = one(p[m].s[0], x.sw[0]);
         y.on = !y.k && !b.k && y.reg == b.reg && y.sw[0] == b.sw[0];
         for (int k = m; k < n; k++)
            y.on &= p[k].dst != y.reg;
      }
      if (y.on) {
         i->op = MAX_;
         i->dup = true;
         y.neg = false;
         y.abs = true;
         i->s[0] = i->s[1] = y;
      } else if (!whole && ok && c->key->narrow) {
         i->op = MUL;
         i->s[0] = x;
         i->s[0].neg = false;
         i->s[0].abs = true;
         i->s[1] = r;
      } else
         continue;
      i->kind = ALU;
      changed = true;
   }
   bool floors = false; /* x - fract(x) must stay whole: no fraction of an x that
                           is not rounded, if the program has the floor of one */
   for (int n = 0; n < c->n; n++)
      floors |= p[n].kind == ALU && p[n].op == FLR;
   for (int n = 0; n < c->n && !floors; n++) { /* the fraction of a sum or
                                                  product that nothing else reads */
      Ins *i = &p[n];
      const Src r = i->s[0];
      if (i->kind != SCL || i->op != FRC || r.k || r.abs ||
          !is_const(&i->s[1], 1, 1) || !is_const(&i->s[2], 0, 1))
         continue;
      int uses = 0;
      for (int j = 0; j < c->n; j++)
         for (int k = 0; k < 3; k++)
            uses += reads(&p[j], k) >> r.sw[0] & 1 && p[j].s[k].reg == r.reg;
      for (int j = n - 1; j >= 0 && uses == 1; j--) {
         const Ins *q = &p[j];
         if (flow(q))
            break;
         if (q->dst != r.reg || !(q->mask >> r.sw[0] & 1))
            continue;
         bool ok = q->kind == ALU && !q->sat && (q->op == MUL || q->op == MAD);
         for (int k = 0; k < 3; k++)
            if (q->s[k].on && !q->s[k].k)
               for (int y = j; y < n; y++)
                  ok &= p[y].dst != q->s[k].reg;
         if (ok) {
            const Src a = one(q->s[0], r.sw[0]), b = one(q->s[1], r.sw[0]),
                      d = q->op == MAD ? one(q->s[2], r.sw[0]) : lit(0);
            i->s[0] = r.neg ? neg(a) : a;
            i->s[1] = b;
            i->s[2] = r.neg ? neg(d) : d;
            changed = true;
         }
         break;
      }
   }
   for (int n = 0; n < c->n; n++) { /* (x * f) * (y * a + b), f a literal, a and
                                       b literals or uniforms: f goes into those,
                                       x * (y * (f * a) + f * b) */
      Ins *const i = &p[n];
      const bool frc = i->kind == SCL && i->op == FRC;
      if (!frc && !(i->kind == ALU && (i->op == MUL || i->op == MAD)))
         continue;
      for (int k = 0; k < 2; k++) {
         const Src r = i->s[k], t = i->s[1 - k];
         const int x = only(i, k), y = only(i, 1 - k);
         if (x < 0 || y < 0 || r.abs || t.abs || uses(c, r.reg, x) != 1 ||
             uses(c, t.reg, y) != 1)
            continue;
         const int u = writer(p, n, r.reg, x), v = writer(p, n, t.reg, y);
         if (u < 0 || v < 0 || u == v || p[u].kind != ALU || p[u].op != MUL ||
             p[u].sat || p[v].kind != ALU || p[v].sat || p[v].mask != 1u << y ||
             (p[v].op != MUL && p[v].op != MAD))
            continue;
         const int l = known(&p[u].s[0], 1 << x) ? 0 : 1;
         const Src from = one(p[u].s[1 - l], x);
         const int a = p[v].s[0].k ? 0 : 1;
         if (!known(&p[u].s[l], 1 << x) || from.k || !p[v].s[a].k ||
             (p[v].op == MAD && !p[v].s[2].k))
            continue;
         const float f = value(&p[u].s[l], x);
         bool ok = f != 0 && isfinite(f);
         for (int j = u; j < n; j++)
            ok &= p[j].dst != from.reg;
         if (!ok)
            continue;
         for (int q = a; q <= 2; q += 2 - a)
            if (p[v].s[q].on)
               for (int j = 0; j < 4; j++) {
                  K *const z = &p[v].s[q].c[j];
                  *z = (*z & ~(K)UINT32_MAX) | imm(val(*z) * fabsf(f));
               }
         i->s[k] = from;
         i->s[k].neg = (from.neg ^ r.neg) != (f < 0);
         changed = true;
         break;
      }
   }
   for (int n = 0; n < c->n; n++) { /* one of two results of the same operation,
                                       which differ in one constant: the
                                       operation with one of two constants */
      Ins *const i = &p[n];
      const int x = only(i, 1), y = only(i, 2);
      if (i->kind != ALU || i->op != SEL || x < 0 || y < 0 || i->s[1].abs ||
          i->s[1].neg || i->s[2].abs || i->s[2].neg ||
          uses(c, i->s[1].reg, x) != 1 || uses(c, i->s[2].reg, y) != 1)
         continue;
      const int u = writer(p, n, i->s[1].reg, x), v = writer(p, n, i->s[2].reg, y);
      if (u < 0 || v < 0 || u == v || p[u].kind != p[v].kind ||
          p[u].op != p[v].op || p[u].sat != p[v].sat || p[u].dup || p[v].dup ||
          p[v].mask != 1u << y || !(p[u].kind == ALU || scalar(&p[u]) ||
                                    (p[u].kind == SCL && p[u].op == FRC)))
         continue;
      Src s[3], other = none;
      int at = -1;
      bool ok = true;
      for (int k = 0; k < 3; k++) {
         const Src a = p[u].s[k], b = p[v].s[k];
         s[k] = none;
         ok &= a.on == b.on;
         if (!ok || !a.on)
            continue;
         s[k] = one(b, p[v].kind == ALU ? y : 0);
         const Src o = one(a, p[u].kind == ALU ? x : 0);
         for (int j = MIN2(u, v); j < n && !s[k].k; j++)
            ok &= p[j].dst != s[k].reg;
         if (same(&o, &s[k], 1) && o.neg == s[k].neg)
            continue;
         ok &= at < 0 && o.k && s[k].k;
         at = k;
         other = o;
      }
      if (!ok || at < 0)
         continue;
      const Ins was = p[v];
      const Src cond = i->s[0], second = s[at];
      const unsigned m = i->mask;
      if (__builtin_popcount(cond.k ? 0 : reads(i, 0)) != 1)
         continue;
      s[at] = one(reg(was.dst), y);
      i->kind = was.kind;
      i->op = was.op;
      i->sat |= was.sat;
      memcpy(i->s, s, sizeof s);
      memmove(&p[u], &p[u + 1], (n - 1 - u) * sizeof *p);
      p[n - 1] = (Ins){.kind = ALU, .op = SEL, .mask = was.mask, .dst = was.dst};
      p[n - 1].s[0] = one(cond, __builtin_ctz(m));
      p[n - 1].s[1] = other;
      p[n - 1].s[2] = second;
      changed = true;
   }
   for (int n = 0; n < c->n; n++) { /* a * (1 - b) is a - a * b */
      Ins *i = &p[n];
      if (i->kind != ALU || i->op != MUL)
         continue;
      for (int k = 0; k < 2 && i->op == MUL; k++) {
         const Src r = i->s[k];
         Src a = i->s[1 - k];
         if (r.k || r.abs)
            continue;
         for (int j = n - 1; j >= 0; j--) {
            const Ins *q = &p[j];
            if (flow(q))
               break;
            if (q->dst != r.reg)
               continue;
            bool ok = q->kind == ALU && q->op == MAD && !q->sat &&
                      is_const(&q->s[1], 1, q->mask);
            const int one0 = is_const(&q->s[0], 1, q->mask) ? 0 : 2;
            const Src *b = &q->s[2 - one0];
            ok &= is_const(&q->s[one0], 1, q->mask) && !b->k;
            int w[4], lo = __builtin_ctz(i->mask);
            for (int x = 0; x < 4; x++) {
               if (i->mask >> x & 1)
                  ok &= q->mask >> r.sw[x] & 1;
               w[x] = r.sw[i->mask >> x & 1 ? x : lo];
            }
            for (int y = j; ok && y < n; y++)
               ok &= p[y].dst != b->reg;
            if (ok) {
               if (r.neg)
                  a = neg(a);
               i->op = MAD;
               i->s[0] = a;
               i->s[1] = swz(*b, w[0], w[1], w[2], w[3]);
               i->s[2] = a;
               changed = true;
            }
            break;
         }
      }
   }
   for (int n = 1; n < c->n;
        n++) { /* a value made only to be copied: made in the copy's place.
                  Forward copies do not reach it if its register is used again
                  before the copy is */
      const Ins i = p[n];
      const Src s = i.s[0];
      const unsigned S = reads(&i, 0);
      if (i.kind != ALU || i.op != MAX_ || !i.dup || s.k || s.neg || s.abs ||
          i.dst < R_TEMP || s.reg < R_TEMP || s.reg == i.dst)
         continue;
      int at = -1;
      unsigned left = S;
      bool ok = true;
      for (int j = n - 1; ok && j >= 0 && at < 0; j--) {
         const Ins *q = &p[j];
         if (flow(q) || q->kind == BRK) {
            ok = false;
            break;
         }
         if (q->dst == s.reg && q->mask & S) {
            at = j;
            break;
         }
         ok = !(q->dst == i.dst && q->mask & i.mask);
         for (int k = 0; k < 3; k++)
            if (q->s[k].on && !q->s[k].k)
               ok &= !(q->s[k].reg == i.dst && reads(q, k) & i.mask) &&
                     !(q->s[k].reg == s.reg && reads(q, k) & S);
      }
      if (!ok || at < 0 || p[at].mask != S)
         continue;
      for (int j = n + 1; ok && left && j < c->n;
           j++) { /* and nothing else needs it */
         const Ins *q = &p[j];
         if (flow(q) || q->kind == BRK) {
            ok = false;
            break;
         }
         for (int k = 0; k < 3; k++)
            if (q->s[k].on && !q->s[k].k && q->s[k].reg == s.reg)
               ok &= !(reads(q, k) & left);
         if (q->dst == s.reg)
            left &= ~q->mask;
      }
      Ins *q = &p[at];
      if (!ok)
         continue;
      if (lanes(q)) {
         int w[4], lo = s.sw[__builtin_ctz(i.mask)];
         for (int x = 0; x < 4; x++)
            w[x] = i.mask >> x & 1 ? s.sw[x] : lo;
         for (int k = 0; k < 3; k++)
            if (q->s[k].on)
               q->s[k] = swz(q->s[k], w[0], w[1], w[2], w[3]);
      } else if (!splat(q)) {
         for (int x = 0; x < 4; x++)
            if (i.mask >> x & 1)
               ok &= s.sw[x] == x;
         if (!ok || q->kind != TEX || i.sat)
            continue;
      }
      q->dst = i.dst;
      q->mask = i.mask;
      q->sat |= i.sat;
      memmove(&p[n], &p[n + 1], (c->n - n - 1) * sizeof *p);
      c->n--;
      n--;
      changed = true;
   }
   memset(live, 0, c->regs);
   memset(any, 0, c->regs);
   int loops = 0, out = c->n; /* dead code, from the end */
   for (int n = 0; n < c->n; n++)
      for (int k = 0; k < 3; k++)
         if (p[n].s[k].on && !p[n].s[k].k)
            any[p[n].s[k].reg] |= reads(&p[n], k);
   for (int n = c->n - 1; n >= 0; n--) {
      Ins i = p[n];
      loops += (i.kind == ENDLOOP) - (i.kind == LOOP);
      if (i.dst >= 0) {
         unsigned want = i.dst == R_OUT
                            ? i.mask & (colour(c) | (loops ? any : live)[R_OUT])
                         : i.dst > R_OUT && i.dst < R_TEMP
                            ? (c->vkey ? i.mask : 0)
                            : i.mask & (loops ? any : live)[i.dst];
         if (want != i.mask)
            changed = true;
         if (!want)
            continue;
         i.mask = want;
         if (!loops)
            live[i.dst] &= ~want;
      }
      for (int k = 0; k < 3; k++)
         if (i.s[k].on && !i.s[k].k)
            live[i.s[k].reg] |= reads(&i, k);
      p[--out] = i;
   }
   c->n -= out;
   memmove(p, p + out, c->n * sizeof *p);
   return changed;
}

/* The colour in two parts, of which one is a copy: the last instruction can
 * pick that copy up by itself. */
static bool
two_parts(struct cc *c)
{
   int at[2], n = 0;
   for (int k = 0; k < c->n; k++) {
      if (flow(&c->i[k]))
         return false;
      if (c->i[k].dst == R_OUT) {
         if (n == 2)
            return false;
         at[n++] = k;
      }
   }
   if (n != 2 || (c->i[at[0]].mask ^ c->i[at[1]].mask) != colour(c))
      return false;
   for (int k = 1; k >= 0; k--) {
      const Ins m = c->i[at[k]];
      Src pick = lit(0);
      bool ok = m.kind == ALU && m.op == MAX_ && m.dup && !m.sat;
      if (!ok)
         continue;
      if (!m.s[0].k)
         for (int y = at[k]; y < c->n; y++)
            ok &= c->i[y].dst != m.s[0].reg;
      if (!ok)
         continue;
      for (int x = 0; x < 4; x++)
         if (m.mask >> x & 1)
            pick.c[x] = imm(-1);
      Src s = m.s[0], o = reg(R_OUT);
      const int lo = __builtin_ctz(m.mask),
                no = __builtin_ctz(
                   ~m.mask); /* what is not picked must not count as read */
      for (int x = 0; x < 4; x++)
         if (m.mask >> x & 1)
            o.sw[x] = no;
         else {
            s.sw[x] = s.sw[lo];
            s.c[x] = s.c[lo];
         }
      memmove(&c->i[at[k]], &c->i[at[k] + 1],
              (c->n - at[k] - 1) * sizeof *c->i);
      c->n--;
      put(c, END, SEL, -1, 15, pick, s, o);
      return true;
   }
   return false;
}

/* Lets component x of a factor be what component x of s is */
static bool
carry(Src *a, int x, const Src *s)
{
   if (a->k != s->k)
      return false;
   if (!a->k) {
      a->sw[x] = s->sw[x];
      return a->reg == s->reg && a->neg == s->neg && a->abs == s->abs;
   }
   a->c[x] = a->neg == s->neg   ? s->c[x]
             : is_imm(s->c[x]) ? imm(-val(s->c[x]))
                               : s->c[x] ^ 1u << 31;
   return !a->abs && !s->abs;
}
/* Lets it be 1: a literal, or the alpha of a texture that has none */
static bool
unit(struct cc *c, Src *a, int x)
{
   int at = -1;
   if (a->k) {
      a->c[x] = imm(a->neg ? -1 : 1);
      return !a->neg || !a->abs;
   }
   for (int n = 0; n < c->n; n++)
      if (c->i[n].dst == a->reg) {
         if (at >= 0)
            return false;
         at = n;
      }
   if (a->neg || at < 0 || c->i[at].kind != TEX || c->i[at].samp > 7 ||
       !(c->key->full >> c->i[at].samp & 1))
      return false;
   c->i[at].mask |= 8;
   a->sw[x] = 3;
   return true;
}
/* A product, and behind it an END that takes it but for one component, mostly
 * alpha, which comes from elsewhere: one instruction, if one factor can have
 * that component and the other a 1 in its place */
static void
one_product(struct cc *c)
{
   Ins *const e = &c->i[c->n - 1];
   const Src pick = e->s[0], s = e->s[1], o = e->s[2];
   int at = c->n - 2, part = -1, other = -1;
   if (c->n < 2 || e->kind != END || e->op != SEL || e->sat || !pick.k || o.k ||
       o.neg || o.abs)
      return;
   for (int x = 0; x < 4; x++)
      if (is_const(&pick, 0, 1 << x))
         other = x;
      else if (part >= 0 || !is_const(&pick, -1, 1 << x))
         return;
      else
         part = x;
   for (int n = 0; n < c->n; n++)
      if (flow(&c->i[n]))
         return;
   while (at >= 0 && c->i[at].kind == KILL) { /* it changes no register */
      for (int k = 0; k < 3; k++)
         if (reads(&c->i[at], k) && c->i[at].s[k].reg == o.reg)
            return;
      at--;
   }
   if (at < 0 || part < 0 || other < 0)
      return;
   const Ins q = c->i[at];
   int w[4];
   if (q.kind != ALU || q.dst != o.reg)
      return;
   for (int x = 0; x < 4; x++) {
      w[x] = o.sw[x == part ? other : x];
      if (!(q.mask >> w[x] & 1))
         return;
   }
   if (!(q.op == MUL || q.op == MAD || (q.op == MAX_ && q.dup)))
      return;
   for (int k = 0; k < 2; k++) {
      Ins t = q;
      K sc[12];
      if (q.op == MAX_) {
         t.op = MUL;
         t.s[1] = lit(1);
      }
      t.kind = END;
      t.dst = -1;
      t.mask = 15;
      t.dup = false;
      for (int j = 0; j < 3; j++)
         if (t.s[j].on)
            t.s[j] = swz(t.s[j], w[0], w[1], w[2], w[3]);
      if (t.op == MAD) {
         if (!t.s[2].k)
            return;
         t.s[2].c[part] = imm(0);
      }
      if (!carry(&t.s[k], part, &s) || scalars(&t, sc) > 4 ||
          !unit(c, &t.s[1 - k], part) || scalars(&t, sc) > 4)
         continue;
      memmove(&c->i[at], &c->i[at + 1], (c->n - 2 - at) * sizeof *c->i);
      c->n--;
      c->i[c->n - 1] = t;
      return;
   }
}

/* ---- texels before the program ----
   A read of a texture at a varying's own coordinates: the core fetches the texel
   while the quad waits for its place, and puts it into the varying's register,
   if nothing else reads the varying, or into one behind the inputs (SPEC_ES2
   3.4). Two for a program, of different varyings. finish() gives the places */
static void
early(struct cc *c)
{
   struct mf_prog *p = c->p;
   for (int n = 0, loop = 0; n < c->n && c->early < 2; n++) {
      const Ins i = c->i[n];
      const Src *a = &i.s[0];
      if (i.kind == LOOP)
         loop = 1; /* and what follows: rounds may not reach a read there */
      if (loop || i.kind != TEX || i.op != MAX_ || !i.dup || i.bias || a->k ||
          a->neg || a->abs || a->reg >= (int)p->varyings || a->sw[0] != 0 ||
          a->sw[1] != 1 || (i.tc & 4 && a->sw[2] != 2))
         continue;
      bool ok = !c->early || c->fetch[0].reg != a->reg;
      for (int x = 0; x < c->n && ok; x++) {
         if (x == n)
            continue;
         ok = c->i[x].dst != i.dst;
         for (int k = 0; k < 3 && !c->key->pack; k++)
            ok &= !reads(&c->i[x], k) || c->i[x].s[k].reg != a->reg;
      }
      if (!ok)
         continue;
      c->fetch[c->early].reg = a->reg;
      c->fetch[c->early].samp = i.samp;
      c->fetch[c->early].tex = i.dst;
      c->fetch[c->early++].comps = i.tc & 4 ? 3 : 2;
      memmove(&c->i[n], &c->i[n + 1], (c->n - n - 1) * sizeof *c->i);
      c->n--;
      n--;
   }
}

/* ---- registers ---- */
struct iv {
   int a, b, reg;
   uint8_t use, pin, first, masks;
};
static int
by_start(const void *x, const void *y)
{
   const struct iv *a = x, *b = y;
   return a->a != b->a ? (a->a > b->a) - (a->a < b->a) : a->reg - b->reg;
}

static int
assign(struct cc *c, int inputs, uint8_t *place, uint8_t (*comp)[4])
{
   struct iv *v = calloc(c->regs, sizeof *v);
   int (*busy)[4] = malloc(256 * sizeof *busy), top = 0, loop = -1;
   Ins *p = c->i;
   if (!v || !busy) {
      free(v);
      free(busy);
      BAD(c, "memory");
      return 0;
   }
   for (int r = 0; r < c->regs; r++) {
      v[r].reg = r;
      v[r].a = r < inputs ? -1 : -2;
      v[r].b = -1;
      v[r].use = 0; /* an input's components that are not read are free: it is
                       written before the program starts */
      v[r].pin = r < inputs;
   }
   for (int k = 0; k < 256; k++)
      for (int q = 0; q < 4; q++)
         busy[k][q] = -2;
   for (int n = 0; n < c->n; n++)
      for (int k = 0; k < 4; k++) {
         int r;
         unsigned m;
         if (k < 3) {
            if (!p[n].s[k].on || p[n].s[k].k)
               continue;
            r = p[n].s[k].reg;
            m = reads(&p[n], k);
         } else {
            if (p[n].dst < 0)
               continue;
            r = p[n].dst;
            m = p[n].mask;
         }
         if (v[r].a == -2)
            v[r].a = n;
         v[r].b = n;
         v[r].use |= m;
         if (!v[r].first)
            v[r].first = k < 3 ? 1 : 2;
         if (k == 3) {
            if (p[n].kind == TEX)
               v[r].pin = 1;
            if (!v[r].masks)
               v[r].masks = m;
            else if (v[r].masks != m)
               v[r].masks |= 0x80;
         }
      }
   for (int n = 0; n < c->n; n++) {
      if (p[n].kind == LOOP)
         loop = n;
      if (p[n].kind != ENDLOOP)
         continue;
      for (int r = 0; r < c->regs; r++) { /* what a loop carries from round to
                                             round stays for all of it */
         if (v[r].a == -2)
            continue;
         if (v[r].a < loop && v[r].b > loop) {
            if (v[r].b < n)
               v[r].b = n;
         } else if (v[r].a >= loop && v[r].a <= n &&
                    (v[r].b > n || v[r].first == 1 || v[r].masks & 0x80)) {
            v[r].a = loop;
            if (v[r].b < n)
               v[r].b = n;
         }
      }
   }
   qsort(v, c->regs, sizeof *v, by_start);
   for (int x = 0; x < c->regs; x++) {
      if (v[x].a == -2)
         continue;
      for (int k = 0; k < 256; k++) {
         if (v[x].reg < inputs && k != v[x].reg)
            continue; /* varying n is in register n */
         unsigned fr = 0;
         for (int q = 0; q < 4; q++)
            if (busy[k][q] <= v[x].a && !(busy[k][q] == -1 && v[x].a == -1))
               fr |= 1 << q;
         uint8_t mp[4] = {0, 1, 2, 3};
         if (v[x].pin ? (v[x].use & ~fr) != 0
                      : __builtin_popcount(fr) < __builtin_popcount(v[x].use)) {
            if (k == 255)
               BAD(c, "registers");
            continue;
         }
         if (!v[x].pin)
            for (int q = 0; q < 4; q++)
               if (v[x].use >> q & 1) {
                  mp[q] = __builtin_ctz(fr);
                  fr &= ~(1 << mp[q]);
                  /* two components: one of x and z, one of y and w (narrow()) */
                  if (__builtin_popcount(v[x].use) == 2 &&
                      fr & (mp[q] & 1 ? 5 : 10))
                     fr &= mp[q] & 1 ? 5 : 10;
               }
         for (int q = 0; q < 4; q++)
            if (v[x].use >> q & 1)
               busy[k][mp[q]] = v[x].b;
         place[v[x].reg] = k;
         memcpy(comp[v[x].reg], mp, 4);
         if (k + 1 > top)
            top = k + 1;
         break;
      }
   }
   free(v);
   free(busy);
   return top;
}

/* ---- order of instructions, for programs that need too many registers ----
   Between two instructions of the flow any order will do that keeps each read
   after its write and each write after the reads and writes before it. From the
   end towards the start, the next one is always the one that leaves the fewest
   components alive. Ties: how 0, the last in the old order; 1, the one whose
   result came alive last; 2, the one whose result has been alive longest. */
static bool
fence(const Ins *i)
{
   return flow(i) || i->kind == BRK || i->kind == END;
}

static bool
follows(const Ins *i,
        const Ins *j) /* j, later in the program, has to stay behind i */
{
   if (i->dst >= 0 && i->dst == j->dst && i->mask & j->mask)
      return true;
   for (int k = 0; k < 3; k++) {
      if (i->dst >= 0 && j->s[k].on && !j->s[k].k && j->s[k].reg == i->dst &&
          reads(j, k) & i->mask)
         return true;
      if (j->dst >= 0 && i->s[k].on && !i->s[k].k && i->s[k].reg == j->dst &&
          reads(i, k) & j->mask)
         return true;
   }
   return false;
}

static void
reorder(const struct cc *c, Ins *p,
        int how) /* p: a copy of c->i, which gets the new order */
{
   const Ins *o = c->i;
   const int n = c->n;
   uint8_t *live = malloc(c->regs);
   int *since = malloc(c->regs * sizeof *since),
       *after = malloc(n * sizeof *after), loop = -1;
   bool *done = malloc(n);
   if (live && since && after && done)
      for (int s = 0; s < n; s++) {
         if (o[s].kind == LOOP)
            loop = s;
         if (o[s].kind == ENDLOOP)
            loop = -1;
         if (fence(&o[s]))
            continue;
         int e = s;
         while (e < n && !fence(&o[e]))
            e++;
         memset(live, 0, c->regs);
         memset(since, 0, c->regs * sizeof *since);
         for (int i = loop >= 0 ? loop : e, in = loop >= 0; i < n;
              i++) { /* what is read outside: behind this part, or anywhere in
                        its loop */
            if (in && o[i].kind == ENDLOOP)
               in = 0;
            if (i < e && (!in || i >= s))
               continue;
            for (int k = 0; k < 3; k++)
               if (o[i].s[k].on && !o[i].s[k].k)
                  live[o[i].s[k].reg] |= reads(&o[i], k);
         }
         for (int i = s; i < e; i++) {
            done[i] = false;
            after[i] = 0;
            for (int j = i + 1; j < e; j++)
               after[i] += follows(&o[i], &o[j]);
         }
         for (int at = e - 1; at >= s; at--) {
            int best = -1, cost = 0, age = 0;
            for (int i = e - 1; i >= s; i--) {
               if (done[i] || after[i])
                  continue;
               const Ins *q = &o[i];
               int w = 0, y = q->dst >= 0 ? since[q->dst] : 0;
               if (how == 2)
                  y = -y;
               if (q->dst >= 0)
                  w -= __builtin_popcount(live[q->dst] & q->mask);
               for (int k = 0; k < 3; k++)
                  if (q->s[k].on && !q->s[k].k) {
                     unsigned m = reads(q, k), have = live[q->s[k].reg];
                     if (q->s[k].reg == q->dst)
                        have &= ~q->mask;
                     for (int x = 0; x < k; x++)
                        if (q->s[x].on && !q->s[x].k &&
                            q->s[x].reg == q->s[k].reg)
                           have |= reads(q, x);
                     w += __builtin_popcount(m & ~have);
                  }
               if (best < 0 || w < cost || (w == cost && how && y > age)) {
                  best = i;
                  cost = w;
                  age = y;
               }
            }
            const Ins *q = &o[best];
            p[at] = *q;
            done[best] = true;
            if (q->dst >= 0)
               live[q->dst] &= ~q->mask;
            for (int k = 0; k < 3; k++)
               if (q->s[k].on && !q->s[k].k) {
                  if (!live[q->s[k].reg])
                     since[q->s[k].reg] = e - at;
                  live[q->s[k].reg] |= reads(q, k);
               }
            for (int i = s; i < best; i++)
               if (!done[i])
                  after[i] -= follows(&o[i], q);
         }
         s = e - 1;
      }
   free(live);
   free(since);
   free(after);
   free(done);
}

/* Does the core run it for all four pixels in one clock? Two of its lanes work
 * for a pixel: one gives x and z, the other y and w (sh_alu.sv). An END with
 * the mask 9 takes its r, g and b from the one and a from the other */
static bool
narrow(const uint32_t w[4])
{
   const uint64_t lo = w[0] | (uint64_t)w[1] << 32;
   const unsigned kind = w[2] >> 5 & 7, op = (lo >> 62) | (w[2] & 1) << 2,
                  mask = lo >> 53 & 15;
   if (kind == LOOP || kind == ENDLOOP || (kind == SCL && op == FRC))
      return true;
   if (kind != ALU)
      return kind == END && mask == 9;
   for (int x = 0; x < 2; x++)
      for (int k = 0; k < 3; k++) {
         const unsigned sw = lo >> (15 * k + 2) & 255;
         if ((mask >> x & 5) == 5 && !(k == 1 && w[2] >> 4 & 1) &&
             (sw >> 2 * x & 3) != (sw >> (2 * x + 4) & 3))
            return false;
      }
   return true;
}

/* ---- the inputs' registers ----
   Only the inputs and their components that are still read, each register takes
   the GPU two clocks for every four pixels. With key->pack whole varyings share
   one as far as they fit: first those with a texel's coordinates, which have to
   be its x and y (and z), then the others, the largest first. Gives the number
   of registers that are written before the program starts, texels included */
static int
places(struct cc *c, int inputs)
{
   struct mf_prog *p = c->p;
   const int nv = p->varyings;
   uint8_t pos[10][4], m[10] = {0}, first[10] = {0}; /* first: coordinates */
   int to[10], tex[2] = {-1, -1}, left = 0;
   memset(pos, 0, sizeof pos);
   memcpy(p->all, p->var, sizeof p->all);
   memset(p->var, 0, sizeof p->var);
   p->inputs = nv;
   for (int n = 0; n < c->n; n++)
      for (int k = 0; k < 3; k++)
         if (c->i[n].s[k].on && !c->i[n].s[k].k && c->i[n].s[k].reg < inputs)
            m[c->i[n].s[k].reg] |= reads(&c->i[n], k);
   for (int e = 0; e < c->early; e++)
      first[c->fetch[e].reg] = c->fetch[e].comps;
   for (int size = 8; size > 0; size--)
      for (int v = 0; v < nv; v++) {
         const unsigned all = m[v] | ((1 << first[v]) - 1);
         const int have = __builtin_popcount(all);
         int k = 0;
         if (!have || (c->key->pack ? have + (first[v] ? 4 : 0) != size
                                    : size != 8 - v))
            continue;
         while (k < left && (!c->key->pack || first[v] ||
                             p->var[k].comps + have > 4))
            k++;
         struct mf_varying *const a = &p->var[k];
         if (k == left) {
            *a = p->all[v];
            a->comps = 0;
            left++;
         }
         to[v] = k;
         for (int q = 0; q < 4; q++)
            if (all >> q & 1) {
               pos[v][q] = a->comps;
               a->from[a->comps] = v;
               a->sel[a->comps++] = q;
            }
      }
   p->varyings = left;
   for (int v = nv; v < inputs; v++) {
      for (int q = 0; q < 4; q++)
         pos[v][q] = q;
      if (m[v])
         to[v] = left++;
      else if (p->coord && v == nv)
         p->coord = false;
      else
         p->face = false;
   }
   inputs = left;
   for (int e = 0; e < c->early; e++) {
      const int v = c->fetch[e].reg, k = to[v];
      const bool stays = m[v] || p->var[k].comps > c->fetch[e].comps;
      tex[e] = stays ? left + e : k;
      if (stays)
         inputs = left + e + 1;
      p->early |= (stays << 7 | 64 | c->fetch[e].samp << 3 | k) << 8 * e;
   }
   for (int n = 0; n < c->n; n++)
      for (int k = 0; k < 3; k++) {
         Src *const a = &c->i[n].s[k];
         if (!a->on || a->k)
            continue;
         for (int e = 0; e < c->early; e++)
            if (a->reg == c->fetch[e].tex) {
               a->reg = tex[e];
               goto next;
            }
         if (a->reg < R_OUT) {
            for (int q = 0; q < 4; q++)
               a->sw[q] = pos[a->reg][a->sw[q]];
            a->reg = to[a->reg];
         }
      next:;
      }
   return inputs;
}

static void
finish(struct cc *c, int inputs)
{
   struct mf_prog *p = c->p;
   K(*slot)[4] = calloc(256, sizeof *slot);
   int *have = calloc(256, sizeof *have), ns = 0;
   uint8_t *place = calloc(c->regs, 1);
   uint8_t (*comp)[4] = calloc(c->regs, 4);
   K sc[12];
   inputs = places(c, inputs);
   p->regs = assign(c, inputs, place, comp);
   if (p->regs > 8 && !c->fail) {
      /* the GPU has 16 registers, and with at most 8 it works on twice as many
       * quads at a time */
      Ins *old = c->i, *try = malloc(c->n * sizeof *try);
      int least = p->regs, order = -1;
      const int goal = p->regs > 16 ? 16 : 8;
      for (int how = 0; how < 3 && try && least > goal; how++) {
         memcpy(try, old, c->n * sizeof *try);
         reorder(c, try, how);
         c->i = try;
         const int r = assign(c, inputs, place, comp);
         c->i = old;
         if (r < least) {
            least = r;
            order = how;
         }
      }
      if (order >= 0 && (goal == 16 || least <= 8)) {
         memcpy(try, old, c->n * sizeof *try);
         reorder(c, try, order);
         memcpy(old, try, c->n * sizeof *try);
      }
      free(try);
      p->regs = assign(c, inputs, place, comp);
   }
   if (p->regs > 16)
      BAD(c, "needs %d registers", p->regs);
   if (c->n > 1024)
      BAD(c, "needs %d instructions", c->n);
   p->code = calloc(c->n, sizeof *p->code);
   p->n = c->n;
   for (int n = 0; n < c->n && !c->fail; n++) {
      const Ins *i = &c->i[n];
      int cnt = scalars(i, sc), u = 0;
      unsigned mask = 15, dst = 0;
      int lane[4] = {0, 1, 2, 3};
      if (cnt)
         for (;; u++) {
            int extra = 0;
            if (u == 256) {
               BAD(c, "uniform slots");
               break;
            }
            for (int k = 0; k < cnt; k++) {
               int j = 0;
               while (j < have[u] && slot[u][j] != sc[k])
                  j++;
               extra += j == have[u];
            }
            if (have[u] + extra > 4)
               continue;
            for (int k = 0; k < cnt; k++) {
               int j = 0;
               while (j < have[u] && slot[u][j] != sc[k])
                  j++;
               if (j == have[u])
                  slot[u][have[u]++] = sc[k];
            }
            if (u >= ns)
               ns = u + 1;
            break;
         }
      if (c->fail)
         break;
      if (i->dst >= 0) {
         dst = place[i->dst];
         mask = 0;
         if (lanes(i))
            memset(lane, -1, sizeof lane);
         for (int k = 0; k < 4; k++)
            if (i->mask >> k & 1) {
               mask |= 1 << comp[i->dst][k];
               if (lanes(i))
                  lane[comp[i->dst][k]] = k;
            }
      }
      bool one1 = !scalar(i) && !flow(i) && is_const(&i->s[1], 1, need(i, 1));
      uint64_t lo = 0, hi;
      uint32_t s[3] = {0};
      for (int k = 0; k < 3; k++) {
         const Src *a = &i->s[k];
         unsigned nd = need(i, k), sw = 0;
         if (!a->on || (k == 1 && one1)) {
            s[k] = c->key->narrow ? 0 : 0xE4 << 2;
            continue;
         }
         for (int L = 0; L < 4; L++) {
            int q = lane[L], w = 0;
            if (q < 0 || !(nd >> q & 1))
               continue;
            if (a->k)
               while (slot[u][w] != a->c[q])
                  w++;
            else
               w = comp[a->reg][a->sw[q]];
            sw |= w << 2 * L;
         }
         s[k] = (uint32_t)a->k << 14 | (a->k ? 0 : place[a->reg]) << 10 |
                sw << 2 | a->neg << 1 | a->abs;
      }
      if (i->kind == OUT_) {
         mask = 0;
         dst = i->n;
      }
      if (i->kind == END && c->key->grey) {
         bool grey = true;
         for (int k = 0; k < 3; k++) {
            const unsigned sw = s[k] >> 2 & 63;
            grey &= (k == 1 && one1) || sw == (sw & 3) * 21;
         }
         if (grey)
            mask = 9;
      }
      /* bits 0..44 sources, 45 uniform, 53 mask, 57 destination, 61 saturate,
       * 62 operation, 65 sampler, 68 one, 69 kind, 72 bias */
      lo = s[0] | (uint64_t)s[1] << 15 | (uint64_t)s[2] << 30 |
           (uint64_t)(i->kind == LOOP ? i->n : u) << 45 | (uint64_t)mask << 53 |
           (uint64_t)dst << 57 | (uint64_t)i->sat << 61 | (uint64_t)i->op << 62;
      hi = i->op >> 2 | i->samp << 1 | one1 << 4 |
           (i->kind == OUT_ ? ALU : i->kind) << 5 | i->bias << 8;
      p->code[n][0] = lo;
      p->code[n][1] = lo >> 32;
      p->code[n][2] = hi;
   }
   if (c->key->narrow && !c->fail) {
      /* the core picks an instruction before it has read it: the one before says
         whether what can come next takes one clock */
      for (int n = 0, loop = 0; n < c->n - 1; n++) {
         if (c->i[n].kind == LOOP)
            loop = n + 1;
         if (c->i[n + 1].kind != OUT_ && narrow(p->code[n + 1]) &&
             (c->i[n].kind != ENDLOOP || narrow(p->code[loop])))
            p->code[n][2] |= 1 << 9;
      }
      p->narrow = c->i[0].kind != OUT_ && narrow(p->code[0]);
   }
   /* The inputs' registers and the program take turns at the registers' memory:
    * measured, glmark2's texture has 160 frames a second with one instruction
    * and 125 with two. A program with more than 8 registers has half as many
    * quads in flight */
   unsigned clocks = 0;
   for (int n = 0; n < c->n && !c->fail; n++)
      clocks += c->key->narrow && narrow(p->code[n]) ? 1 : 2;
   p->cost = 16 * (clocks + 2 * (p->varyings + p->coord + p->face)) +
             (p->regs > 8 ? 4 * clocks : 0);
   for (unsigned k = 0; k < p->varyings; k++)
      p->cost += p->var[k].comps;
   p->slots = ns;
   p->slot = calloc(ns + 1, sizeof *p->slot);
   if (ns > 127)
      BAD(c, "needs %d uniform slots", ns);
   for (int n = 0; n < ns; n++)
      for (int k = 0; k < 4; k++) {
         K x = k < have[n] ? slot[n][k] : 0;
         p->slot[n][k] =
            is_imm(x)
               ? (struct mf_scalar){.imm = true, .value = val(x)}
               : (struct mf_scalar){.index = x >> 42 & 0xFFFF,
                                    .comp = x >> 40 & 3,
                                    .value = val(x)};
      }
   free(slot);
   free(have);
   free(place);
   free(comp);
}

/* First those that a comparison in a loop has, mostly the number of rounds, then
 * those that choose between two results, then those that a whole product is
 * multiplied by: an effect that is off has 0 there */
unsigned
mf_flags(const struct tgsi_token *tokens, uint16_t at[MF_FLAGS],
         uint8_t *factors, uint8_t *limits)
{
   struct tgsi_parse_context t;
   unsigned n = 0;
   int loops = 0;
   *factors = *limits = 0;
   tgsi_parse_init(&t, tokens);
   while (!tgsi_parse_end_of_tokens(&t)) {
      tgsi_parse_token(&t);
      if (t.FullToken.Token.Type != TGSI_TOKEN_TYPE_INSTRUCTION)
         continue;
      const struct tgsi_full_instruction *i = &t.FullToken.FullInstruction;
      const int op = i->Instruction.Opcode;
      loops += (op == TGSI_OPCODE_BGNLOOP) - (op == TGSI_OPCODE_ENDLOOP);
      if (!loops || (op != TGSI_OPCODE_SGE && op != TGSI_OPCODE_SLT))
         continue;
      for (int q = 0; q < 2; q++) {
         const struct tgsi_src_register *r = &i->Src[q].Register;
         const int sw[4] = {r->SwizzleX, r->SwizzleY, r->SwizzleZ, r->SwizzleW};
         const unsigned m = i->Dst[0].Register.WriteMask;
         if (r->File != TGSI_FILE_CONSTANT || r->Indirect ||
             (r->Dimension && i->Src[q].Dimension.Index) || r->Index >= 4096 ||
             !util_is_power_of_two_nonzero(m))
            continue;
         const uint16_t v = r->Index * 4 + sw[ffs(m) - 1] + 1;
         unsigned j = 0;
         while (j < n && at[j] != v)
            j++;
         if (j == n && n < MF_FLAGS) {
            *limits |= 1 << n;
            at[n++] = v;
         }
      }
   }
   tgsi_parse_free(&t);
   tgsi_parse_init(&t, tokens);
   while (!tgsi_parse_end_of_tokens(&t)) {
      tgsi_parse_token(&t);
      if (t.FullToken.Token.Type != TGSI_TOKEN_TYPE_INSTRUCTION)
         continue;
      const struct tgsi_full_instruction *i = &t.FullToken.FullInstruction;
      const struct tgsi_src_register *r = &i->Src[0].Register;
      const int op = i->Instruction.Opcode,
                sw[4] = {r->SwizzleX, r->SwizzleY, r->SwizzleZ, r->SwizzleW};
      if ((op != TGSI_OPCODE_CMP && op != TGSI_OPCODE_IF &&
           op != TGSI_OPCODE_UIF) ||
          r->File != TGSI_FILE_CONSTANT || r->Indirect || r->Index >= 4096)
         continue;
      for (int k = 0; k < 4; k++)
         if ((op == TGSI_OPCODE_CMP ? i->Dst[0].Register.WriteMask : 1) >> k &
             1) {
            const uint16_t v = r->Index * 4 + sw[k] + 1;
            unsigned j = 0;
            while (j < n && at[j] != v)
               j++;
            if (j == n && n < MF_FLAGS)
               at[n++] = v;
         }
   }
   tgsi_parse_free(&t);
   tgsi_parse_init(&t, tokens);
   while (!tgsi_parse_end_of_tokens(&t)) {
      tgsi_parse_token(&t);
      if (t.FullToken.Token.Type != TGSI_TOKEN_TYPE_INSTRUCTION)
         continue;
      const struct tgsi_full_instruction *i = &t.FullToken.FullInstruction;
      const int op = i->Instruction.Opcode;
      if (op != TGSI_OPCODE_MUL && op != TGSI_OPCODE_MAD)
         continue;
      for (int q = 0; q < 2; q++) {
         const struct tgsi_src_register *r = &i->Src[q].Register;
         const int sw[4] = {r->SwizzleX, r->SwizzleY, r->SwizzleZ, r->SwizzleW};
         const unsigned m = i->Dst[0].Register.WriteMask;
         int k = -1;
         bool one = true;
         if (r->File != TGSI_FILE_CONSTANT || r->Indirect ||
             (r->Dimension && i->Src[q].Dimension.Index) || r->Index >= 4096)
            continue;
         for (int x = 0; x < 4; x++)
            if (m >> x & 1) {
               if (k < 0)
                  k = sw[x];
               else
                  one &= sw[x] == k;
            }
         if (k < 0 || !one)
            continue;
         const uint16_t v = r->Index * 4 + k + 1;
         unsigned j = 0;
         while (j < n && at[j] != v)
            j++;
         if (j == n && n < MF_FLAGS) {
            *factors |= 1 << n;
            at[n++] = v;
         }
      }
   }
   tgsi_parse_free(&t);
   return n;
}

/* ---- equal components of a vertex shader's outputs ----
   Every value gets a number, the same for the same operation on the same
   values. A node is an operation and up to 8 numbers. */
enum { VALUES = 2048, V_ZERO = 0, V_ONE = 1 };
struct value {
   uint16_t op, n; /* op 0: the constant with the bits at[0]. 1: nothing known */
   uint32_t at[8];
};
struct values {
   struct value v[VALUES];
   unsigned n;
};
static int
numbered(struct values *t, unsigned op, unsigned n, const uint32_t *at)
{
   struct value v = {.op = op, .n = n};
   memcpy(v.at, at, 4 * n);
   if (op != 1)
      for (unsigned k = 0; k < t->n; k++)
         if (!memcmp(&t->v[k], &v, sizeof v))
            return k;
   if (t->n == VALUES)
      return -1;
   t->v[t->n] = v;
   return t->n++;
}
static int
constant(struct values *t, float f)
{
   const uint32_t b = imm(f);
   return numbered(t, 0, 1, &b);
}
enum { V_NEG = 1000, V_ABS, V_SAT, V_READ };

unsigned
mf_links(const struct tgsi_token *tokens, struct mf_link *out, unsigned room)
{
   struct tgsi_shader_info info;
   struct tgsi_parse_context p;
   tgsi_scan_shader(tokens, &info);
   const unsigned nt = info.file_max[TGSI_FILE_TEMPORARY] + 1,
                  no = MIN2(info.num_outputs, room);
   struct values *t = calloc(1, sizeof *t);
   int(*temp)[4] = malloc((nt + 1) * sizeof *temp),
       (*imms)[4] = malloc((info.immediate_count + 1) * sizeof *imms),
       to[PIPE_MAX_SHADER_OUTPUTS][4];
   unsigned ni = 0;
   bool ok = t && temp && imms;
   if (ok) {
      constant(t, 0);
      constant(t, 1);
      for (unsigned k = 0; k < nt; k++)
         for (unsigned x = 0; x < 4; x++)
            temp[k][x] = numbered(t, 1, 0, NULL);
      memset(to, -1, sizeof to);
   }
   tgsi_parse_init(&p, tokens);
   while (ok && !tgsi_parse_end_of_tokens(&p)) {
      tgsi_parse_token(&p);
      if (p.FullToken.Token.Type == TGSI_TOKEN_TYPE_IMMEDIATE) {
         const struct tgsi_full_immediate *m = &p.FullToken.FullImmediate;
         for (unsigned k = 0; k < 4; k++)
            imms[ni][k] = k < m->Immediate.NrTokens - 1u
                             ? constant(t, m->u[k].Float)
                             : V_ZERO;
         ni++;
         continue;
      }
      if (p.FullToken.Token.Type != TGSI_TOKEN_TYPE_INSTRUCTION)
         continue;
      const struct tgsi_full_instruction *i = &p.FullToken.FullInstruction;
      const unsigned op = i->Instruction.Opcode, ns = i->Instruction.NumSrcRegs;
      int s[3][4], r[4];
      unsigned dots = 0; /* the components a sum of products takes */
      bool each = false; /* a component of the result from those of the operands */
      if (op == TGSI_OPCODE_END)
         break;
      switch (op) {
      case TGSI_OPCODE_MOV:
      case TGSI_OPCODE_ADD:
      case TGSI_OPCODE_MUL:
      case TGSI_OPCODE_MAD:
      case TGSI_OPCODE_MIN:
      case TGSI_OPCODE_MAX:
      case TGSI_OPCODE_SLT:
      case TGSI_OPCODE_SGE:
      case TGSI_OPCODE_SEQ:
      case TGSI_OPCODE_SNE:
      case TGSI_OPCODE_CMP:
      case TGSI_OPCODE_LRP:
      case TGSI_OPCODE_FLR:
      case TGSI_OPCODE_FRC:
      case TGSI_OPCODE_CEIL:
      case TGSI_OPCODE_SSG:
         each = true;
         break;
      case TGSI_OPCODE_DP2:
         dots = 2;
         break;
      case TGSI_OPCODE_DP3:
         dots = 3;
         break;
      case TGSI_OPCODE_DP4:
         dots = 4;
         break;
      case TGSI_OPCODE_RCP:
      case TGSI_OPCODE_RSQ:
      case TGSI_OPCODE_SQRT:
      case TGSI_OPCODE_EX2:
      case TGSI_OPCODE_LG2:
      case TGSI_OPCODE_POW:
      case TGSI_OPCODE_SIN:
      case TGSI_OPCODE_COS:
         dots = 1;
         break;
      default: /* branches, addresses and the like */
         ok = i->Instruction.NumDstRegs == 1 && op != TGSI_OPCODE_ARL;
      }
      if (!ok || ns > 3 || i->Instruction.NumDstRegs != 1 ||
          i->Dst[0].Register.Indirect) {
         ok = false;
         break;
      }
      for (unsigned k = 0; k < ns; k++) {
         const struct tgsi_full_src_register *a = &i->Src[k];
         const unsigned f = a->Register.File, at = a->Register.Index;
         for (unsigned x = 0; x < 4; x++) {
            const unsigned c = tgsi_util_get_full_src_register_swizzle(a, x);
            int v;
            if (a->Register.Indirect)
               v = numbered(t, 1, 0, NULL);
            else if (f == TGSI_FILE_TEMPORARY)
               v = temp[at][c];
            else if (f == TGSI_FILE_IMMEDIATE)
               v = imms[at][c];
            else
               v = numbered(t, V_READ, 4,
                            (uint32_t[]){f, a->Register.Dimension
                                               ? a->Dimension.Index
                                               : 0, at, c});
            if (v >= 0 && a->Register.Absolute && v != V_ZERO && v != V_ONE)
               v = numbered(t, V_ABS, 1, (uint32_t[]){v});
            if (v >= 0 && a->Register.Negate && v != V_ZERO)
               v = numbered(t, V_NEG, 1, (uint32_t[]){v});
            ok &= v >= 0;
            s[k][x] = v;
         }
      }
      for (unsigned x = 0; x < 4 && ok; x++) {
         uint32_t a[8];
         unsigned n = 0;
         if (each)
            for (unsigned k = 0; k < ns; k++)
               a[n++] = s[k][x];
         else
            for (unsigned k = 0; k < ns; k++)
               for (unsigned y = 0; y < dots; y++)
                  a[n++] = s[k][y];
         r[x] = -1;
         if (op == TGSI_OPCODE_MOV)
            r[x] = a[0];
         if (op == TGSI_OPCODE_MUL || op == TGSI_OPCODE_MAD) {
            /* products with 0 and 1 */
            const int m = a[0] == V_ZERO || a[1] == V_ZERO ? V_ZERO
                          : a[0] == V_ONE                  ? (int)a[1]
                          : a[1] == V_ONE                  ? (int)a[0]
                                                           : -1;
            if (op == TGSI_OPCODE_MUL)
               r[x] = m;
            else if (m == V_ZERO)
               r[x] = a[2];
            else if (a[2] == V_ZERO)
               r[x] = m >= 0 ? m : numbered(t, TGSI_OPCODE_MUL, 2, a);
         }
         if (op == TGSI_OPCODE_ADD && (a[0] == V_ZERO || a[1] == V_ZERO))
            r[x] = a[a[0] == V_ZERO];
         if (r[x] < 0)
            r[x] = numbered(t, each || dots ? op : 1, each || dots ? n : 0, a);
         if (r[x] >= 0 && i->Instruction.Saturate && r[x] != V_ZERO &&
             r[x] != V_ONE)
            r[x] = numbered(t, V_SAT, 1, (uint32_t[]){r[x]});
         ok &= r[x] >= 0;
      }
      const unsigned f = i->Dst[0].Register.File, at = i->Dst[0].Register.Index;
      for (unsigned x = 0; x < 4 && ok; x++)
         if (i->Dst[0].Register.WriteMask >> x & 1) {
            if (f == TGSI_FILE_TEMPORARY)
               temp[at][x] = r[x];
            else if (f == TGSI_FILE_OUTPUT)
               to[at][x] = r[x];
            else
               ok = false;
         }
   }
   tgsi_parse_free(&p);
   for (unsigned o = 0; o < no && ok; o++) {
      out[o] = (struct mf_link){info.output_semantic_name[o],
                                info.output_semantic_index[o], 0};
      for (unsigned x = 0; x < 4; x++) {
         unsigned l = to[o][x] == V_ZERO ? 4 : to[o][x] == V_ONE ? 5 : 0;
         for (unsigned y = 0; y < x && !l; y++)
            if (to[o][x] >= 0 && to[o][x] == to[o][y])
               l = y + 1;
         out[o].link |= l << 3 * x;
      }
   }
   free(t);
   free(temp);
   free(imms);
   return ok ? no : 0;
}

void
mf_coords(const struct tgsi_token *tokens, struct mf_coord coord[8])
{
   struct tgsi_parse_context t;
   struct tgsi_shader_info info;
   bool seen[8] = {0};
   tgsi_scan_shader(tokens, &info);
   memset(coord, 0, 8 * sizeof *coord);
   tgsi_parse_init(&t, tokens);
   enum { COPIES = 64 };
   struct {
      uint8_t mask, in, sw[4];
   } copy[COPIES];
   memset(copy, 0, sizeof copy);
   int deep = 0; /* temporaries that hold a varying's components */
   while (!tgsi_parse_end_of_tokens(&t)) {
      tgsi_parse_token(&t);
      if (t.FullToken.Token.Type != TGSI_TOKEN_TYPE_INSTRUCTION)
         continue;
      const struct tgsi_full_instruction *i = &t.FullToken.FullInstruction;
      const struct tgsi_src_register *r = &i->Src[0].Register;
      const int op = i->Instruction.Opcode;
      const bool plain = i->Instruction.NumSrcRegs && !r->Indirect &&
                         !r->Negate && !r->Absolute;
      uint8_t sw[4] = {r->SwizzleX, r->SwizzleY, r->SwizzleZ, r->SwizzleW};
      int in = plain && r->File == TGSI_FILE_INPUT ? r->Index : -1;
      if (op == TGSI_OPCODE_IF || op == TGSI_OPCODE_UIF)
         deep++;
      else if (op == TGSI_OPCODE_ENDIF)
         deep--;
      else if (op == TGSI_OPCODE_BGNLOOP) {
         deep++;
         memset(copy, 0, sizeof copy);
      } else if (op == TGSI_OPCODE_ENDLOOP)
         deep--;
      const unsigned u =
         i->Instruction.Texture
            ? i->Src[i->Instruction.NumSrcRegs - 1].Register.Index
            : 8;
      if (u < 8) {
         struct mf_coord c;
         memset(&c, 0, sizeof c);
         const bool proj = op == TGSI_OPCODE_TXP;
         if (plain && r->File == TGSI_FILE_TEMPORARY && r->Index < COPIES) {
            const unsigned want =
               1 << sw[0] | 1 << sw[1] | (proj ? 1 << sw[3] : 0);
            if (copy[r->Index].mask && (copy[r->Index].mask & want) == want) {
               in = copy[r->Index].in;
               for (int k = 0; k < 4; k++)
                  sw[k] = copy[r->Index].sw[sw[k]];
            }
         }
         if ((op == TGSI_OPCODE_TEX || op == TGSI_OPCODE_TXB || proj) &&
             in >= 0) {
            c.ok = true;
            c.proj = proj;
            c.bias = op == TGSI_OPCODE_TXB;
            c.name = info.input_semantic_name[in];
            c.index = info.input_semantic_index[in];
            c.s = sw[0];
            c.t = sw[1];
            c.q = proj ? sw[3] : 0;
         }
         if (!seen[u])
            coord[u] = c;
         else if (memcmp(&coord[u], &c, sizeof c))
            coord[u].ok = false;
         seen[u] = true;
      }
      for (int k = 0; k < i->Instruction.NumDstRegs; k++) {
         const struct tgsi_dst_register *d = &i->Dst[k].Register;
         if (d->File != TGSI_FILE_TEMPORARY)
            continue;
         if (d->Indirect)
            memset(copy, 0, sizeof copy);
         if (d->Index >= COPIES)
            continue;
         copy[d->Index].mask = 0;
         if (op == TGSI_OPCODE_MOV && !deep && !i->Instruction.Saturate &&
             plain && r->File == TGSI_FILE_INPUT) {
            copy[d->Index].mask = d->WriteMask;
            copy[d->Index].in = r->Index;
            memcpy(copy[d->Index].sw, sw, 4);
         }
      }
   }
   tgsi_parse_free(&t);
}

/* ---- vertex programs ----
   What the clip position depends on, and whether it is a matrix times that plus
   a constant: then the corners of a box around vertices bound their positions.
   Also followed is one selection: "w is not 0 ? the position : a constant". id
   names a value, 0 a constant's; test: 1, it is 1 where the value `of` is not 0
   and else 0; 2, the other way round. guard: the value is `arm`, or bent if
   armbent, where the value `guard` is not 0, and the constant `other` where it is */
struct dep {
   uint64_t on, pairs, armpairs; /* pairs: products of inputs in it, see pair */
   bool bent, armbent;
   bool bone; /* takes uniforms that an address picks */
   uint8_t test;
   int id, of, guard, arm;
   float other;
};
/* products of two values that take different inputs: of degree 1 in each */
struct pairs {
   uint64_t on[64][2];
   int n;
};
static struct dep
join(struct pairs *l, struct dep a, struct dep b, bool product)
{
   struct dep o = {.on = a.on | b.on, .pairs = a.pairs | b.pairs,
                   .bent = a.bent || b.bent, .bone = a.bone || b.bone};
   if (product && a.on && b.on) {
      int k = 0;
      while (k < l->n && !(l->on[k][0] == a.on && l->on[k][1] == b.on) &&
             !(l->on[k][0] == b.on && l->on[k][1] == a.on))
         k++;
      if (a.on & b.on || k == 64)
         o.bent = true;
      else {
         if (k == l->n) {
            l->on[k][0] = a.on;
            l->on[k][1] = b.on;
            l->n++;
         }
         o.pairs |= 1ull << k;
      }
   }
   return o;
}
/* The fewest inputs which, while they stay the same, leave a matrix times the
   others: one side of each product. ~0: not found */
static uint64_t
weights(const struct pairs *l, uint64_t pairs)
{
   uint64_t best = ~0ull;
   if (!pairs)
      return 0;
   for (int a = 0; a < 2 * l->n; a++)
      for (int b = a; b < 2 * l->n; b++) {
         const uint64_t w = l->on[a / 2][a % 2] | l->on[b / 2][b % 2];
         bool ok = (best == ~0ull || util_bitcount64(w) < util_bitcount64(best));
         for (int k = 0; ok && k < l->n; k++)
            ok = !(pairs >> k & 1) || !(l->on[k][0] & ~w) || !(l->on[k][1] & ~w);
         if (ok)
            best = w;
      }
   return best;
}
static bool
bone(const Src *a, int x)
{
   const unsigned i = a->on && a->k && !is_imm(a->c[x]) ? a->c[x] >> 42 & 0xFFFF : 0;
   return i >= MF_BONE && i < MF_BONE + 1024 * MF_ADDRS;
}
/* a source's component as it is, its sign and absolute value left out */
static struct dep
value_of(const struct dep (*d)[4], const Src *a, int x)
{
   return a->on && !a->k ? d[a->reg][a->sw[x]] : (struct dep){0};
}
static bool
number(const Src *a, int x, float *f)
{
   if (!a->on || !a->k || !is_imm(a->c[x]))
      return false;
   *f = a->abs ? fabsf(val(a->c[x])) : val(a->c[x]);
   if (a->neg)
      *f = -*f;
   return true;
}
/* what is known of the value that i gives component x, beside its inputs */
static void
follow(const struct dep (*d)[4], const Ins *i, int x, struct dep *o)
{
   const Src *const s = i->s;
   float f;
   if (i->kind != ALU || i->sat)
      return;
   if (i->op == MAX_ && i->dup && !s[0].k && !s[0].neg && !s[0].abs) {
      const int id = o->id;
      *o = value_of(d, &s[0], x); /* a copy */
      if (!o->id)
         o->id = id;
   } else if ((i->op == SLT || i->op == SGE) && !s[0].k && s[0].neg && s[0].abs &&
              number(&s[1], x, &f) && f == 0) {
      o->of = value_of(d, &s[0], x).id;
      o->test = !o->of ? 0 : i->op == SLT ? 1 : 2;
   } else if (i->op == SEL && !s[0].k && s[0].neg && !s[0].abs) {
      const struct dep t = value_of(d, &s[0], x);
      const Src *const arm = &s[t.test == 1 ? 1 : 2], *const rest = &s[t.test == 1 ? 2 : 1];
      if (t.test && !arm->k && !arm->neg && !arm->abs && number(rest, x, &f)) {
         const struct dep a = value_of(d, arm, x);
         o->guard = t.of;
         o->arm = a.id;
         o->armbent = a.bent;
         o->armpairs = a.pairs;
         o->other = f;
      }
   }
}
static void
affine(struct cc *c, int pos)
{
   struct mf_prog *p = c->p;
   struct dep(*d)[4] = calloc(c->regs, sizeof *d);
   struct pairs list = {.n = 0};
   int ids = 0;
   if (!d) {
      BAD(c, "memory");
      return;
   }
   for (unsigned r = 0; r < p->varyings; r++)
      for (int x = 0; x < 4; x++) {
         d[r][x].on = 1ull << (4 * p->var[r].index + x);
         d[r][x].id = ++ids;
      }
   p->affine = true;
   bool branches = false;
   for (int n = 0; n < c->n; n++) {
      const Ins *i = &c->i[n];
      struct dep o[4] = {{0}};
      if (flow(i)) { /* a round's values reach the next: not followed */
         p->affine = false;
         p->on = ~0ull;
         branches = true;
      }
      if (i->dst < 0)
         continue;
      for (int x = 0; x < 4; x++) {
         struct dep s[3][3] = {{{0}}}; /* of a dot product, three pairs */
         const int terms = dot(i) ? 3 : 1;
         if (!(i->mask >> x & 1))
            continue;
         for (int k = 0; k < 3; k++)
            for (int t = 0; t < terms; t++) {
               const Src *a = &i->s[k];
               if (!a->on || a->k) {
                  s[k][t].bone = bone(a, lanes(i) ? x : t);
                  continue;
               }
               s[k][t] = d[a->reg][a->sw[lanes(i) ? x : t]];
               s[k][t].bent |= a->abs && s[k][t].on;
            }
         for (int t = 0; t < terms; t++)
            o[x] = join(&list, o[x],
                        join(&list, s[0][t], s[1][t],
                             !(i->op == MAX_ && i->dup && lanes(i))),
                        false);
         o[x] = join(&list, o[x], s[2][0], false);
         const bool sum = dot(i) || (i->kind == ALU &&
                                     (i->op == MUL || i->op == MAD ||
                                      (i->op == MAX_ && i->dup)));
         o[x].bent |= o[x].on && (!sum || i->sat);
         o[x].id = ++ids;
         follow(d, i, x, &o[x]);
      }
      for (int x = 0; x < 4; x++)
         if (i->mask >> x & 1) /* or, in a branch, what it was */
            d[i->dst][x] = o[x];
   }
   const struct dep *const o = d[pos];
   p->guard = !branches && o[3].guard && o[3].arm == o[3].guard && o[3].other < 0 &&
              o[0].other == 0 && o[1].other == 0;
   uint64_t pairs = 0;
   for (int x = 0; x < 4; x++)
      p->guard &= o[x].guard == o[3].guard;
   for (int x = 0; x < 4; x++) {
      p->on |= o[x].on;
      p->affine &= !(p->guard ? o[x].armbent : o[x].bent);
      pairs |= p->guard ? o[x].armpairs : o[x].pairs;
   }
   /* products of inputs are for skinned models alone (mf_verts.c) */
   p->weigh = weights(&list, pairs);
   p->affine &= p->weigh != ~0ull && (p->addrs || !p->weigh);
   const struct mf_vkey *v = c->vkey;
   for (unsigned k = 0; k < v->varyings; k++)
      for (unsigned x = 0; x < v->comps[k]; x++) {
         const struct dep *o = &d[c->out_reg[v->from[k][x] >> 2]][v->from[k][x] & 3];
         p->from[k][x] = branches || o->bent || o->pairs || o->bone ? ~0ull : o->on;
      }
   free(d);
}

/* The varyings from the shader's outputs, and the position in the window: x, y in
   pixels, z up to 0xFFFFFF, and 1/w */
static void
outputs(struct cc *c)
{
   const struct mf_vkey *v = c->vkey;
   const Src P = reg(c->out_reg[v->pos]);
   if (!v->placed && c->wrote[v->pos] != 15)
      BAD(c, "an incomplete position");
   for (int k = 0; k < v->varyings; k++)
      for (unsigned x = 0, done = 0; x < v->comps[k]; x++) {
         const int o = v->from[k][x] >> 2;
         unsigned m = 0, zero = 0;
         Src s = reg(c->out_reg[o]);
         for (unsigned y = x; y < v->comps[k]; y++) {
            const int q = v->from[k][y] & 3;
            if (v->from[k][y] >> 2 != o || done >> y & 1)
               continue;
            if (c->wrote[o] >> q & 1) {
               m |= 1 << y;
               s.sw[y] = q;
            } else
               zero |= 1 << y;
         }
         if (m)
            mov(c, R_OUT + 1 + k, m, s);
         if (zero)
            mov(c, R_OUT + 1 + k, zero, lit(0));
         done |= m | zero;
      }
   if (v->placed) {
      mov(c, R_OUT, 15, reg(R_IN));
      return;
   }
   const int r = tmp(c);
   Src scale = lit(1), at = lit(0);
   for (int x = 0; x < 3; x++) {
      const K view = (K)1 << 63 | (K)(MF_VIEW << 2 | x) << 40;
      scale.c[x] = view | imm(x == 2 ? 16777215 : 1);
      at.c[x] = (view + ((K)4 << 40)) | imm(x == 2 ? 16777215 : 1);
   }
   put(c, SCL, RCP, r, 8, one(P, 3), none, none);
   put(c, ALU, MUL, r, 7, P, swz(reg(r), 3, 3, 3, 3), none);
   put(c, ALU, MAD, R_OUT, 15, reg(r), scale, at);
}

/* After optimise(): what writes a whole output by itself does so directly, else
   a copy. The position's is the last, END */
static void
write_out(struct cc *c)
{
   for (int o = c->vkey->varyings; o >= 0; o--) {
      const unsigned m = o ? (1u << c->vkey->comps[o - 1]) - 1 : 15;
      const int r = R_OUT + o;
      int at = -1, writers = 0;
      bool read = false;
      for (int n = 0; n < c->n; n++) {
         if (c->i[n].dst == r) {
            at = n;
            writers++;
         }
         for (int k = 0; k < 3; k++)
            read |= reads(&c->i[n], k) && c->i[n].s[k].reg == r;
      }
      bool own = writers == 1 && !read && c->i[at].kind == ALU &&
                 c->i[at].mask == m;
      for (int n = at + 1; !o && own && n < c->n; n++)
         for (int k = 0; k < 3; k++)
            own &= !reads(&c->i[at], k) || c->i[n].dst != c->i[at].s[k].reg;
      if (!own) {
         Ins *e = put(c, o ? OUT_ : END, MAX_, -1, m, reg(r), reg(r), none);
         e->dup = true;
         e->n = o;
         continue;
      }
      Ins e = c->i[at];
      e.kind = o ? OUT_ : END;
      e.dst = -1;
      e.n = o;
      if (!o) {
         memmove(&c->i[at], &c->i[at + 1], (c->n - at - 1) * sizeof e);
         at = c->n - 1;
      }
      c->i[at] = e;
   }
}

static bool
compile(const struct tgsi_token *tokens, const struct mf_key *key,
        const struct mf_vkey *vkey, struct mf_prog *p)
{
   struct cc c = {.p = p, .key = key, .vkey = vkey};
   struct tgsi_shader_info info;
   struct tgsi_parse_context t;
   int inputs = 0, blk = 0, depth[32] = {0}, nd = 0;
   memset(p, 0, sizeof *p);
   tgsi_scan_shader(tokens, &info);
   c.ntemp = info.file_max[TGSI_FILE_TEMPORARY] + 1;
   c.regs = c.nreal = R_TEMP + c.ntemp + (vkey ? info.num_outputs : 0);
   c.nimm = info.immediate_count;
   if (c.regs > MAXR / 2) {
      BAD(&c, "too many temporaries");
      return false;
   }
   c.i = malloc(MAXI * sizeof *c.i);
   c.where = malloc((c.ntemp + 1) * sizeof(int));
   c.form = calloc(c.ntemp + 1, sizeof *c.form);
   c.imm = calloc(c.nimm + 1, sizeof *c.imm);
   for (int k = 0; k <= c.ntemp; k++)
      c.where[k] = -1;

   /* varyings take the first registers, then gl_FragCoord and gl_FrontFacing */
   if (vkey && vkey->placed) {
      p->var[p->varyings++] = (struct mf_varying){TGSI_SEMANTIC_GENERIC, MF_PLACED, 4, {0}, {0, 1, 2, 3}};
      inputs = 1;
   }
   for (int pass = 0; pass < 3; pass++)
      for (unsigned k = 0; k < info.num_inputs; k++) {
         int s = info.input_semantic_name[k],
             cls = vkey                        ? 0
                   : s == TGSI_SEMANTIC_POSITION ? 1
                   : s == TGSI_SEMANTIC_FACE   ? 2
                                               : 0;
         if (cls != pass)
            continue;
         if (cls == 2 && key->face) {
            c.in_reg[k] = -1; /* known: no register */
            continue;
         }
         c.in_reg[k] = inputs++;
         if (cls == 1)
            p->coord = true;
         if (cls == 2)
            p->face = true;
         if (cls)
            continue;
         if (p->varyings == 8) {
            BAD(&c, "more than 8 varyings");
            break;
         }
         unsigned m = info.input_usage_mask[k];
         p->var[p->varyings++] =
            (struct mf_varying){vkey ? TGSI_SEMANTIC_GENERIC : s,
                                vkey ? k : info.input_semantic_index[k],
                                m & 8   ? 4
                                : m & 4 ? 3
                                : m & 2 ? 2
                                        : 1,
                                {0}, {0, 1, 2, 3}};
      }
   for (unsigned k = 0; k < info.num_outputs && vkey; k++)
      c.out_reg[k] = R_TEMP + c.ntemp + k;
   for (unsigned k = 0; k < info.num_outputs && !vkey;
        k++) { /* colours past the first have nowhere to go */
      c.out_reg[k] =
         R_OUT + (info.output_semantic_name[k] == TGSI_SEMANTIC_COLOR
                     ? MIN2(info.output_semantic_index[k], 7)
                     : 7);
      if (info.output_semantic_name[k] != TGSI_SEMANTIC_COLOR)
         BAD(&c, "output %s",
             tgsi_semantic_names[info.output_semantic_name[k]]);
   }
   for (int pass = 0; pass < 2 && !c.fail;
        pass++) { /* first only where each temporary is used */
      int ni = 0;
      tgsi_parse_init(&t, tokens);
      blk = nd = 0;
      while (!tgsi_parse_end_of_tokens(&t) && !c.fail) {
         tgsi_parse_token(&t);
         if (t.FullToken.Token.Type == TGSI_TOKEN_TYPE_IMMEDIATE) {
            const struct tgsi_full_immediate *m = &t.FullToken.FullImmediate;
            if (m->Immediate.DataType != TGSI_IMM_FLOAT32)
               BAD(&c, "integer constants");
            for (unsigned k = 0; k < m->Immediate.NrTokens - 1 && k < 4; k++)
               c.imm[ni][k] = m->u[k].Float;
            ni++;
         }
         if (t.FullToken.Token.Type != TGSI_TOKEN_TYPE_INSTRUCTION)
            continue;
         const struct tgsi_full_instruction *i = &t.FullToken.FullInstruction;
         const int op = i->Instruction.Opcode;
         if (pass) {
            instruction(&c, i);
            continue;
         }
         if (op == TGSI_OPCODE_ELSE) {
            depth[nd] = ++blk;
            continue;
         }
         if (op == TGSI_OPCODE_ENDIF) {
            nd--;
            continue;
         }
         for (int k = 0; k < i->Instruction.NumSrcRegs; k++)
            note(&c, i->Src[k].Register.File, i->Src[k].Register.Index,
                 depth[nd]);
         for (int k = 0; k < i->Instruction.NumDstRegs; k++) {
            note(&c, i->Dst[k].Register.File, i->Dst[k].Register.Index,
                 depth[nd]);
            if (i->Dst[k].Register.File == TGSI_FILE_OUTPUT)
               c.wrote[i->Dst[k].Register.Index] |=
                  i->Dst[k].Register.WriteMask;
         }
         if (op == TGSI_OPCODE_IF || op == TGSI_OPCODE_UIF) {
            if (nd == 31)
               BAD(&c, "branches too deep");
            else
               depth[++nd] = ++blk;
         }
      }
      tgsi_parse_free(&t);
   }
   for (int n = 0; n < c.n && vkey; n++)
      if (c.i[n].kind == TEX || c.i[n].kind == KILL)
         BAD(&c, "a texture or KILL");
   if (vkey && !c.fail) {
      if (!vkey->placed)
         affine(&c, c.out_reg[vkey->pos]);
      outputs(&c);
   }
   if (!c.fail)
      unroll(&c);
   if (!c.fail)
      split(&c);
   if (!c.fail) {
      uint8_t *live = malloc(c.regs), *any = malloc(c.regs);
      for (int k = 0; k < 12 && optimise(&c, live, any); k++)
         ;
      free(live);
      free(any);
      Ins *e =
         c.n ? &c.i[c.n - 1] : NULL; /* the last instruction gives the colour */
      if (vkey) {
         write_out(&c);
         e = &c.i[c.n - 1];
      } else if (e && e->kind == ALU && e->dst == R_OUT && e->mask == colour(&c)) {
         e->kind = END;
         e->dst = -1;
      } else if (two_parts(&c))
         e = &c.i[c.n - 1];
      else {
         Src o = reg(R_OUT);
         e = put(&c, END, MAX_, -1, 15, o, o, none);
         e->dup = true;
      }
      if (colour(&c) == 7) /* any value will do for alpha: one that is read already */
         for (int k = 0; k < 3; k++)
            if (e->s[k].on)
               e->s[k] = swz(e->s[k], 0, 1, 2, 0);
      if (!vkey && c.n > 1 && e->op == MAX_ && e->dup && !e->sat && !e->s[0].k &&
          !e->s[0].neg && !e->s[0].abs) { /* which may be the one before */
         Ins *q = e - 1;
         const uint8_t *w = e->s[0].sw;
         if (q->kind == ALU && q->dst == e->s[0].reg && !(reads(e, 0) & ~q->mask)) {
            q->kind = END;
            q->dst = -1;
            for (int k = 0; k < 3; k++)
               if (q->s[k].on)
                  q->s[k] = swz(q->s[k], w[0], w[1], w[2], w[3]);
            c.n--;
         }
      }
      if (!vkey)
         one_product(&c);
      firsts(&c); /* two_parts() made another reader */
      Ins *old = c.i;
      int n = c.n;
      c.i = malloc(MAXI * sizeof *c.i);
      c.n = 0;
      for (int k = 0; k < n && !c.fail; k++) {
         Ins i = old[k];
         K sc[12];
         if (i.op == MAD && i.kind != SCL && !flow(&i)) {
            if (is_const(&i.s[2], 0, need(&i, 2))) {
               i.op = MUL;
               i.s[2] = none;
            } else if (is_const(&i.s[0], 1, need(&i, 0))) {
               Src x = i.s[0];
               i.s[0] = i.s[1];
               i.s[1] = x;
            }
         }
         for (int q = 0; q < 3 && scalars(&i, sc) > 4;
              q++) { /* more than one slot's worth: move one operand first */
            if (!i.s[q].on || !i.s[q].k)
               continue;
            Src s = i.s[q];
            int r = tmp(&c);
            s.neg = s.abs = false;
            mov(&c, r, need(&i, q), s);
            s = reg(r);
            s.neg = i.s[q].neg;
            s.abs = i.s[q].abs;
            i.s[q] = s;
         }
         if (c.n < MAXI)
            c.i[c.n++] = i;
         else
            BAD(&c, "too long");
      }
      free(old);
      if (!c.fail && c.n == 2 && c.i[0].kind == TEX && !c.i[0].samp &&
          !c.i[0].bias && (c.i[0].mask & 7) == 7 && c.i[1].kind == END) {
         const Ins *q = &c.i[1];
         const Src *a = &q->s[0];
         p->copies = q->op == MAX_ && q->dup && !a->k && !a->neg && !a->abs &&
                     a->reg == c.i[0].dst && a->sw[0] == 0 && a->sw[1] == 1 &&
                     a->sw[2] == 2;
      }
      if (!c.fail && key->early)
         early(&c);
      if (!c.fail)
         finish(&c, inputs);
      if (vkey && !c.fail && !p->varyings)
         BAD(&c, "no inputs");
   }
   free(c.i);
   free(c.where);
   free(c.form);
   free(c.imm);
   for (int L = 0; L < 32; L++)
      for (int k = 0; k < 2; k++) {
         free(c.lv[L].s[k]);
         free(c.lv[L].w[k]);
      }
   if (c.fail) {
      char e[96];
      memcpy(e, p->error, 96);
      mf_prog_free(p);
      memcpy(p->error, e, 96);
   }
   return !c.fail;
}

bool
mf_compile(const struct tgsi_token *tokens, const struct mf_key *key,
           struct mf_prog *p)
{
   return compile(tokens, key, NULL, p);
}
bool
mf_compile_vertex(const struct tgsi_token *tokens, const struct mf_key *like,
                  const struct mf_vkey *vkey, struct mf_prog *p)
{
   struct mf_key key = {.dot = like->dot, .narrow = like->narrow, .pack = true};
   return compile(tokens, &key, vkey, p);
}

void
mf_prog_free(struct mf_prog *p)
{
   free(p->code);
   free(p->slot);
   memset(p, 0, sizeof *p);
}
