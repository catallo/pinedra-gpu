/* See pnd_es2.h. Each section names the files of model/pinedra/es2 it follows. */
#include "pnd_es2.h"
#include <math.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include "tables.h"

typedef __int128 i128;
typedef uint32_t f24;
enum { TILE = 32, ONE = 0x3F0000, F24_MAX = 0x7FFFFF, SIGN = 0x800000, NREG = 0x48 };
enum {
    SCISSOR_MIN,
    SCISSOR_MAX,
    CULL,
    DEPTH,
    OFFSET_FACTOR,
    OFFSET_UNITS,
    STENCIL_FUNC,
    STENCIL_OP,
    BLEND = 9,
    BLEND_COLOR,
    COLOR_MASK = 12,
    CLEAR_COLOR = 0x18,
    CLEAR_DEPTH,
    CLEAR_STENCIL,
    SHADER_PROG = 0x40,
    SHADER_SIZE,
    SHADER_UNI,
    VARYING_SIZE,
    WINDOW,
    STENCIL_FUNC_BACK,
    STENCIL_OP_BACK,
    BLEND_ALPHA
};
enum { OP_NOP, OP_SET_REG, OP_DRAW, OP_CLEAR, OP_FRAME_END, OP_FENCE, OP_BIND_TEXTURE, OP_SET_FB, OP_SET_DEPTH, OP_SET_CLEAR_MAP, OP_VERTS };
enum { DISCARD = 1, OFFSCREEN = 2, KEEP_DEPTH = 4, LOAD_DEPTH = 8 };
enum { K_ALU, K_SCL, K_TEX, K_KILL, K_LOOP, K_BRK, K_ENDLOOP, K_END };
enum { RGBA8888, RGB565, RGBA5551, RGBA4444, L8, A8, LA88, ROWS = 8 };

struct tex {
    uint32_t base, level[13], face;
    int w, h, levels, fmt, wrap_s, wrap_t, min, mag, bias;
    bool cube, bound;
};
struct fb {
    uint32_t base, stride, depth;
    int w, h;
};
struct state {
    uint32_t r[NREG];
    struct tex tex[8];
    struct fb fb;
};
struct plane {
    int64_t c0, c1, c2;
};
struct rec {
    const struct state *st;
    int clear; /* clear: the mask of a CLEAR, 0 for a triangle */
    int64_t er[3], dx[3], dy[3];
    bool tl[3], front;
    int rx, ry, x0, y0, x1, y1, ew, nvar;
    uint8_t size[8];
    struct plane z, w;
    struct {
        struct plane p;
        int e;
    } var[]; /* the varyings' components one after another */
};
struct operand {
    uint8_t uni, reg, sw[4], neg, abs;
};
struct ins {
    struct operand s[3];
    uint8_t kind, op, dst, mask, u, sat, samp, one, bias;
};
struct program {
    struct program *next;
    uint32_t prog, n, uni, slots;
    bool high;
    f24 u[256][4];
    struct ins i[];
};
struct bin {
    uint32_t *rec;
    uint32_t n, cap;
};
struct tile {
    uint8_t c[TILE * TILE][4];
    uint32_t z[TILE * TILE];
    uint8_t s[TILE * TILE];
};
struct block {
    struct block *next;
    size_t used, size;
    _Alignas(16) char d[];
};

struct pnd_es2 {
    uint8_t *mem;
    size_t size;
    int err;
    struct pnd_es2_stats stats;
    struct state now;
    const struct state *snap; /* snap: the stored copy of `now`, 0 after a change */
    struct rec **rec;
    uint32_t nrec, crec;
    struct bin bin[64 * 64];
    struct program *progs;
    struct block *arena;
    struct tile t;
    uint32_t cmap, cmap_color; /* the clear map: word 1 of SET_CLEAR_MAP (address, bit 0 FORGET), its colour */
};

static int fail(struct pnd_es2 *g, int e)
{
    if (!g->err)
        g->err = e;
    return e;
}

static void *alloc(struct pnd_es2 *g, size_t n)
{
    n = (n + 15) & ~(size_t)15;
    if (!g->arena || g->arena->used + n > g->arena->size) {
        size_t s = n > 1 << 20 ? n : 1 << 20;
        struct block *b = malloc(sizeof *b + s);
        if (!b) {
            fail(g, PND_ES2_NO_MEMORY);
            return NULL;
        }
        b->next = g->arena;
        b->used = 0;
        b->size = s;
        g->arena = b;
    }
    void *p = g->arena->d + g->arena->used;
    g->arena->used += n;
    return p;
}

static bool ok(struct pnd_es2 *g, uint64_t a, size_t n)
{
    if (a + n <= g->size)
        return true;
    fail(g, PND_ES2_BAD_ADDRESS);
    return false;
}
static uint32_t rd32(struct pnd_es2 *g, uint64_t a)
{
    uint32_t v = 0;
    if (ok(g, a, 4))
        memcpy(&v, g->mem + a, 4);
    return v;
}
static uint32_t rd16(struct pnd_es2 *g, uint64_t a)
{
    uint16_t v = 0;
    if (ok(g, a, 2))
        memcpy(&v, g->mem + a, 2);
    return v;
}
static uint32_t rd8(struct pnd_es2 *g, uint64_t a)
{
    return ok(g, a, 1) ? g->mem[a] : 0;
}
static void wr32(struct pnd_es2 *g, uint64_t a, uint32_t v)
{
    if (ok(g, a, 4))
        memcpy(g->mem + a, &v, 4);
}
static int bits(uint64_t x)
{
    return x ? 64 - __builtin_clzll(x) : 0;
}
static int imin(int a, int b)
{
    return a < b ? a : b;
}
static int imax(int a, int b)
{
    return a > b ? a : b;
}
static int64_t clamp(int64_t x, int64_t lo, int64_t hi)
{
    return x < lo ? lo : x > hi ? hi : x;
}

/* ---- f24 (f24.py, scalar.py and conv.py) ---- */
static int ex(f24 v)
{
    return v >> 16 & 127;
}
static f24 flush(f24 v)
{
    return ex(v) ? v : 0;
}

/* The sum of three products, rounded once: half up if it has the first one's sign, else half down */
static f24 dot3(const f24 a[3], const f24 b[3])
{
    int e[3], x = 0;
    uint32_t m[3], s[3];
    int64_t t = 0;
    for (int k = 0; k < 3; k++) {
        const f24 u = flush(a[k]), v = flush(b[k]);
        s[k] = (u ^ v) >> 23 & 1;
        e[k] = 0;
        m[k] = 0;
        if (!ex(u) || !ex(v))
            continue;
        const uint64_t p = (uint64_t)(0x10000 | (u & 0xFFFF)) * (0x10000 | (v & 0xFFFF));
        const int top = p >> 33;
        e[k] = ex(u) + ex(v) + 1 + top;
        m[k] = p >> (13 + top);
        x = imax(x, e[k]);
    }
    for (int k = 0; k < 3; k++) {
        const uint32_t w = x - e[k] > 31 ? 0 : m[k] << 3 >> (x - e[k]);
        t += s[k] != s[0] ? -(int64_t)w : w;
    }
    if (!t)
        return 0;
    const bool neg = t < 0;
    const uint32_t v = (neg ? -t : t) - neg, sign = s[0] ^ neg;
    const int lz = 25 - (v ? bits(v) : 0);
    const uint32_t n = ((v + neg) << lz) - neg;
    uint32_t r = (n >> 8) + (n >> 7 & 1);
    int q = x + 2 - lz - 64;
    if (r >> 17) {
        q++;
        r >>= 1;
    }
    return q <= 0 ? 0 : q > 127 ? sign << 23 | F24_MAX : sign << 23 | (uint32_t)q << 16 | (r & 0xFFFF);
}

static f24 rounded(uint32_t sign, int e, uint32_t n)
{
    uint32_t m = (n >> 8) + (n >> 7 & 1);
    if (m >> 17) {
        e++;
        m >>= 1;
    }
    return e <= 0 ? 0 : e > 127 ? sign << 23 | F24_MAX : sign << 23 | (uint32_t)e << 16 | (m & 0xFFFF);
}

/* a * b + c: its size in 25 bits, 0 if it is 0; its sign, and its exponent with 64 more than the bias */
static uint32_t aligned(f24 a, f24 b, f24 c, uint32_t *sign, int *e)
{
    int ea = ex(a), eb = ex(b), ec = ex(c);
    bool pz = !ea || !eb, cz = !ec;
    if (pz && cz)
        return 0;
    uint64_t p = (uint64_t)(0x10000 | (a & 0xFFFF)) * (0x10000 | (b & 0xFFFF));
    int top = p >> 33, pe = ea + eb + 1 + top, ce = ec + 64;
    uint32_t pm = p >> (13 + top) & 0xFFFFF, cm = (0x10000 | (c & 0xFFFF)) << 3;
    uint32_t ps = (a ^ b) >> 23 & 1, cs = c >> 23 & 1;
    bool big = pz ? false : cz ? true : pe > ce || (pe == ce && pm >= cm);
    uint32_t bs = big ? ps : cs, bm = big ? pm : cm, ss = big ? cs : ps, sm = big ? cm : pm;
    int be = big ? pe : ce, se = big ? ce : pe;
    uint32_t small = pz || cz || be - se > 23 ? 0 : (sm << 4) >> (be - se);
    *sign = bs;
    *e = be;
    return bs != ss ? (bm << 4) - small : (bm << 4) + small;
}

static f24 mad(f24 a, f24 b, f24 c)
{
    uint32_t s = 0, t;
    int e = 0;
    t = aligned(a, b, c, &s, &e);
    if (!t)
        return 0;
    const int lz = 25 - bits(t);
    return rounded(s, e + 1 - lz - 64, t << lz);
}

/* a * b + c less its floor. See f24.py */
static f24 frac(f24 a, f24 b, f24 c)
{
    uint32_t s = 0, t;
    int e = 0;
    t = aligned(a, b, c, &s, &e);
    const int n = 150 - e;
    const uint32_t mask = n <= 0 ? 0 : n >= 25 ? 0x1FFFFFF : (1u << n) - 1;
    t &= mask;
    if (!t)
        return 0;
    if (s && n > 25)
        return rounded(0, 62, (((uint64_t)1 << 50) - 1 - t) << imax(50 - n, 0) >> 25 & 0x1FFFFFF);
    if (s)
        t = ~t & mask;
    const int lz = 25 - (t ? bits(t) : 0);
    return rounded(0, e + 1 - lz - 64, ((t + s) << lz) - s);
}

static bool lt(f24 a, f24 b)
{
    a = flush(a);
    b = flush(b);
    return (a ^ b) >> 23 ? a >> 23 : a >> 23 ? a > b : a < b;
}

static f24 flr(f24 a)
{
    a = flush(a);
    int e = ex(a);
    if (!a || e >= 63 + 16)
        return a;
    if (e < 63)
        return a >> 23 ? SIGN | ONE : 0;
    uint32_t k = 63 + 16 - e, v = a >> k << k;
    return a >> 23 && v != a ? v + (1u << k) : v;
}

static f24 saturate(f24 r)
{
    return r >> 23 ? 0 : r >> 16 >= 63 ? ONE : r;
}

static f24 lane(int op, bool sat, f24 a, f24 b, f24 c)
{
    f24 r;
    switch (op) {
    case 0: r = mad(a, b, c); break;
    case 1: r = flush(lt(a, b) ? a : b); break;
    case 2: r = flush(lt(a, b) ? b : a); break;
    case 3: r = flush(flush(a) >> 23 ? b : c); break;
    case 4: r = lt(a, b) ? ONE : 0; break;
    case 5: r = lt(a, b) ? 0 : ONE; break;
    case 6: r = flr(a); break;
    default: r = mad(a, b, 0);
    }
    return sat ? saturate(r) : r;
}

static f24 scalar(int op, f24 x)
{
    static const f24 zero[4] = {F24_MAX, F24_MAX, ONE, SIGN | F24_MAX};
    int e = ex(x), E = e - 63, sc, idx, rem;
    uint32_t m = x & 0xFFFF, s = x >> 23, sign = 0;
    if (!e)
        return zero[op];
    if (op == 0) {
        idx = m >> 8;
        rem = m & 255;
        sc = -E - 1;
        sign = s;
    } else if (op == 1) {
        int odd = E & 1;
        idx = odd << 7 | m >> 9;
        rem = m & 511;
        sc = -((E - odd) / 2) - 1;
    } else if (op == 2) {
        if (e >= 70)
            return s ? 0 : F24_MAX;
        int sh = 69 - e, mag = sh > 31 ? 0 : ((0x10000 | m) << 6) >> sh, fix = s ? -mag : mag;
        idx = fix >> 8 & 255;
        rem = fix & 255;
        sc = fix >> 16;
    } else {
        idx = m >> 8;
        rem = m & 255;
        sc = 0;
    }
    int base = scalar_tab[op << 8 | idx][0], d = scalar_tab[op << 8 | idx][1] * (uint32_t)rem >> 10,
        y = op < 2 ? base - d : base + d;
    if (op == 3) {
        y += E * (1 << 20);
        if (y < 0) {
            sign = 1;
            y = -y;
        }
        if (!y)
            return 0;
    }
    int lz = 28 - bits(y);
    uint32_t n = (uint32_t)y << lz, r = (n >> 11) + (n >> 10 & 1);
    e = 70 - lz + sc;
    if (r >> 17) {
        e++;
        r = 0x10000;
    }
    return e <= 0 ? 0 : e > 127 ? sign << 23 | F24_MAX : sign << 23 | (uint32_t)e << 16 | (r & 0xFFFF);
}

static f24 u8_to_f24(uint32_t u)
{
    if (!u)
        return 0;
    int lz = 8 - bits(u);
    uint32_t n = u * 0x01010101u << lz, m = (n >> 15) + (n >> 14 & 1);
    return m >> 17 ? (f24)(63 - lz) << 16 : (f24)(62 - lz) << 16 | (m & 0xFFFF);
}

static uint8_t f24_to_u8(f24 f)
{
    int e = ex(f);
    uint32_t x = f >> 23 || e < 47 ? 0 : e >= 63 ? 0x10000 : (0x10000 | (f & 0xFFFF)) >> (63 - e);
    return (x * 255 + 0x8000) >> 16;
}

static int32_t f24_to_s18(f24 f)
{
    int e = ex(f);
    int32_t m = e >= 76 ? 0x7FFFFFFF : e < 45 ? 0 : (int32_t)((uint32_t)(0x10000 | (f & 0xFFFF)) << 14 >> (75 - e));
    return f >> 23 ? -m : m;
}

/* a whole number of 2^-frac, a half away from zero, its size at most top */
static int32_t f24_to_fixed(f24 f, int frac, uint32_t top)
{
    int e = ex(f), s = 79 - frac - e;
    uint32_t m = 0x10000 | (f & 0xFFFF);
    m = !e || s > 17 ? 0 : s < -14 ? top : s > 0 ? ((m >> (s - 1)) + 1) >> 1 : m << -s;
    m = m > top ? top : m;
    return f >> 23 ? -(int32_t)m : (int32_t)m;
}

static uint32_t f24_to_f32(f24 f)
{
    return !ex(f) ? 0 : (f >> 23) << 31 | (uint32_t)(ex(f) + 64) << 23 | (f & 0xFFFF) << 7;
}

/* m * 2^e with the mantissa rounded to 17 bits */
static f24 to_f24(uint64_t m, int e, bool neg)
{
    if (!m)
        return 0;
    int n = bits(m);
    uint32_t f = (uint32_t)(((n > 18 ? m >> (n - 18) : m << (18 - n)) + 1) >> 1);
    int x = n - 1 + e + 63 + (f >> 17);
    return x <= 0 ? 0 : (f24)neg << 23 | (x > 127 ? (f24)F24_MAX : (f24)x << 16 | (f & 0xFFFF));
}

/* ---- binary32 with zero for subnormals and NaN (model/pinedra/f32.py) ---- */
static double f32(double x)
{
    float r = (float)x;
    return x != x || fabsf(r) < 0x1p-126f ? 0.0 : (double)r;
}
static double word_f32(uint32_t w)
{
    float f;
    memcpy(&f, &w, 4);
    return f32(f);
}
static double add(double a, double b)
{
    return f32(a + b);
}
static double sub(double a, double b)
{
    return f32(a - b);
}
static double mul(double a, double b)
{
    return f32(a * b);
}
static int expo(double v)
{
    int e;
    frexp(v, &e);
    return e;
}
static int64_t quantize(double c, int frac)
{
    const int64_t hi = ((int64_t)1 << 47) - 1;
    double v = ldexp(c, frac);
    return v != v ? 0 : v >= (double)hi ? hi : v <= -(double)hi - 1 ? -hi - 1 : (int64_t)nearbyint(v);
}

/* ---- triangle setup (setup.py) ---- */
struct vert {
    int32_t x, y;
    uint32_t z;
    double rhw, v[32];
};
struct basis {
    double p[3], q[3], inv;
};

static void plane32(const double u[3], const struct basis *b, double c[3])
{
    double du1 = sub(u[1], u[0]), du2 = sub(u[2], u[0]), dq1 = sub(b->q[1], b->q[0]), dq2 = sub(b->q[2], b->q[0]),
           dp1 = sub(b->p[1], b->p[0]), dp2 = sub(b->p[2], b->p[0]);
    c[1] = mul(sub(mul(du1, dq2), mul(du2, dq1)), b->inv);
    c[2] = mul(sub(mul(du2, dp1), mul(du1, dp2)), b->inv);
    c[0] = sub(u[0], add(mul(c[1], b->p[0]), mul(c[2], b->q[0])));
}

static struct plane make_plane(const double u[3], const struct basis *b, int frac)
{
    double c[3];
    plane32(u, b, c);
    return (struct plane){quantize(c[0], frac), quantize(c[1], frac), quantize(c[2], frac)};
}

static int64_t eval(const struct plane *p, int dx, int dy)
{
    i128 v = p->c0 + (i128)p->c1 * dx + (i128)p->c2 * dy;
    return v < INT64_MIN ? INT64_MIN : v > INT64_MAX ? INT64_MAX : (int64_t)v;
}

static struct rec *setup(struct pnd_es2 *g, const struct vert *v[3], const struct state *s, int nvar,
                         const uint8_t *size)
{
    int64_t a2 = (int64_t)(v[1]->x - (int64_t)v[0]->x) * (v[2]->y - (int64_t)v[0]->y) -
                 (int64_t)(v[2]->x - (int64_t)v[0]->x) * (v[1]->y - (int64_t)v[0]->y);
    if (!a2)
        return NULL;
    bool ccw = a2 < 0;
    if (ccw) {
        const struct vert *t = v[1];
        v[1] = v[2];
        v[2] = t;
        a2 = -a2;
    }
    int mode = s->r[CULL] & 3;
    bool front = ccw != !!(s->r[CULL] & 4);
    if (mode == 3 || (mode == 1 && !front) || (mode == 2 && front))
        return NULL;
    int64_t x[3], y[3];
    for (int i = 0; i < 3; i++) {
        x[i] = v[i]->x;
        y[i] = v[i]->y;
    }
    int x0 = imax(imin(imin(x[0], x[1]), x[2]) >> 8, s->r[SCISSOR_MIN] & 0xFFFF),
        y0 = imax(imin(imin(y[0], y[1]), y[2]) >> 8, s->r[SCISSOR_MIN] >> 16);
    int x1 = imin(imin((imax(imax(x[0], x[1]), x[2]) + (int64_t)256) >> 8, s->r[SCISSOR_MAX] & 0xFFFF), s->fb.w);
    int y1 = imin(imin((imax(imax(y[0], y[1]), y[2]) + (int64_t)256) >> 8, s->r[SCISSOR_MAX] >> 16), s->fb.h);
    if (x1 <= x0 || y1 <= y0)
        return NULL;
    int nc = 0;
    for (int i = 0; i < nvar; i++)
        nc += size[i];
    struct rec *r = alloc(g, sizeof *r + nc * sizeof r->var[0]);
    if (!r)
        return NULL;
    r->st = s;
    r->clear = 0;
    r->front = front;
    r->rx = x0 << 8;
    r->ry = y0 << 8;
    r->x0 = x0;
    r->y0 = y0;
    r->x1 = x1;
    r->y1 = y1;
    r->nvar = nvar;
    memcpy(r->size, size, 8);
    for (int e = 0; e < 3; e++) {
        int a = (e + 1) % 3, b = (e + 2) % 3;
        int64_t dx = x[b] - x[a], dy = y[b] - y[a];
        r->er[e] = dx * (r->ry - y[a]) - dy * (r->rx - x[a]);
        r->dx[e] = -dy;
        r->dy[e] = dx;
        r->tl[e] = (!dy && dx > 0) || dy < 0;
    }
    struct basis b;
    double u[3];
    for (int i = 0; i < 3; i++) {
        b.p[i] = f32((x[i] - r->rx) / 16.0);
        b.q[i] = f32((y[i] - r->ry) / 16.0);
        u[i] = f32(v[i]->z);
    }
    b.inv = f32(1.0 / f32(ldexp(f32((double)a2), -8)));
    if (s->r[OFFSET_FACTOR] || s->r[OFFSET_UNITS]) {
        double c[3];
        plane32(u, &b, c);
        double m = mul(fmax(fabs(c[1]), fabs(c[2])), 16.0),
               o = add(mul(word_f32(s->r[OFFSET_FACTOR]), m), word_f32(s->r[OFFSET_UNITS]));
        for (int i = 0; i < 3; i++)
            u[i] = add(u[i], o);
    }
    r->z = make_plane(u, &b, 8);
    double w = fmax(fmax(v[0]->rhw, v[1]->rhw), v[2]->rhw);
    r->ew = w > 0 ? expo(w) : 0;
    for (int i = 0; i < 3; i++)
        u[i] = f32(ldexp(v[i]->rhw, -r->ew));
    r->w = make_plane(u, &b, 31);
    for (int c = 0; c < nc; c++) {
        double mag = 0;
        for (int i = 0; i < 3; i++) {
            u[i] = mul(v[i]->v[c], v[i]->rhw);
            mag = fmax(mag, fabs(u[i]));
        }
        int e = mag > 0 ? expo(mag) : 0;
        for (int i = 0; i < 3; i++)
            u[i] = f32(ldexp(u[i], -e));
        r->var[c].p = make_plane(u, &b, 31);
        r->var[c].e = e;
    }
    return r;
}

/* ---- interpolation (interp.py) ---- */
static uint32_t recip(uint32_t m)
{
    uint64_t r0 = recip_tab[m >> 18 & 255], e = (uint64_t)m * r0 >> 16, r1 = r0 * ((1 << 27) - e) >> 16,
             e2 = (uint64_t)m * r1 >> 26, r = r1 * ((1 << 27) - e2) >> 26;
    return r > (1 << 27) - 1 ? (1 << 27) - 1 : r;
}

static uint32_t depth_at(const struct rec *r, int dx, int dy)
{
    i128 v = ((i128)eval(&r->z, dx, dy) + 128) >> 8;
    return v < 0 ? 0 : v > 0xFFFFFF ? 0xFFFFFF : (uint32_t)v;
}

static void inputs(const struct rec *r, int px, int py, uint32_t window, uint32_t flags, f24 reg[16][4])
{
    const int64_t lim = (1 << 27) - 1;
    int dx = ((px << 8) + 128 - r->rx) >> 4, dy = ((py << 8) + 128 - r->ry) >> 4, n = 0;
    uint32_t w = clamp(eval(&r->w, dx, dy) >> 5, 0, lim);
    int k = 27 - bits(w);
    uint64_t rc = w ? recip(w << k) : 0;
    memset(reg, 0, 16 * 4 * sizeof(f24));
    for (int c = 0; n < r->nvar; n++) {
        reg[n][3] = ONE;
        for (int i = 0; i < r->size[n]; i++, c++) {
            int64_t a = clamp(eval(&r->var[c].p, dx, dy) >> 5, -lim, lim);
            reg[n][i] = w ? to_f24((a < 0 ? -a : a) * rc, k - 52 + r->var[c].e - r->ew, a < 0) : 0;
        }
    }
    if (flags >> 22 & 1) {
        uint32_t z = depth_at(r, dx, dy);
        reg[n][0] = to_f24(2 * (px + (window & 0xFFFF)) + 1, -1, 0);
        reg[n][1] = to_f24(2 * (py + (window >> 16)) + 1, -1, 0);
        reg[n][2] = to_f24(z, -24, 0);
        reg[n][3] = to_f24(w, r->ew - 26, 0);
        n++;
    }
    if (flags >> 23 & 1) {
        reg[n][0] = r->front ? ONE : SIGN | ONE;
        reg[n][1] = reg[n][2] = 0;
        reg[n][3] = ONE;
    }
}

/* ---- textures (texture.py) ---- */
static const uint8_t bpp[16] = {32, 16, 16, 16, 8, 8, 16, 0, 32};
static void block(int fmt, int *w, int *h)
{
    *w = fmt == ROWS ? 16 : bpp[fmt] == 8 ? 8 : bpp[fmt] == 16 ? 8 : 4;
    *h = fmt == ROWS ? 1 : bpp[fmt] == 8 ? 8 : 4;
}

static void texture_words(struct pnd_es2 *g, struct tex *t, const uint32_t *w)
{
    uint32_t a = w[1], e = w[4];
    int bw, bh;
    uint32_t at = 0;
    memset(t, 0, sizeof *t);
    t->base = w[0];
    t->cube = e >> 30 & 1;
    t->levels = (a >> 8 & 15) + 1;
    t->fmt = a >> 12 & 15;
    t->wrap_s = a >> 16 & 3;
    t->wrap_t = a >> 18 & 3;
    t->min = a >> 20 & 7;
    t->mag = a >> 23 & 1;
    t->bias = (int16_t)(w[3] & 0xFFFF);
    t->w = e >> 31 ? (int)(e & 0xFFF) + 1 : 1 << (a & 15);
    t->h = e >> 31 ? (int)(e >> 16 & 0xFFF) + 1 : 1 << (a >> 4 & 15);
    if (!bpp[t->fmt] || t->levels > 13 || t->w > 4096 || t->h > 4096) {
        fail(g, PND_ES2_BAD_PACKET);
        return;
    }
    block(t->fmt, &bw, &bh);
    t->bound = true;
    for (int l = 0; l < t->levels; l++) {
        t->level[l] = at;
        at += (imax(1, t->w >> l) + bw - 1) / bw * ((imax(1, t->h >> l) + bh - 1) / bh) * 64;
    }
    t->face = at;
}

static int wrap(int i, int n, int mode)
{
    if (mode == 1)
        return i < 0 ? 0 : i >= n ? n - 1 : i;
    if (mode == 2) {
        int j = i & (2 * n - 1);
        return j < n ? j : 2 * n - 1 - j;
    }
    return i & (n - 1);
}

static uint32_t x5(uint32_t v)
{
    return v << 3 | v >> 2;
}
static uint32_t rgba(uint32_t r, uint32_t g, uint32_t b, uint32_t a)
{
    return r | g << 8 | b << 16 | a << 24;
}

static uint32_t fetch(struct pnd_es2 *g, const struct tex *t, int l, int i, int j, int face)
{
    int w = imax(1, t->w >> l), h = imax(1, t->h >> l), bw, bh;
    uint32_t v;
    i = wrap(i, w, t->cube ? 1 : t->wrap_s);
    j = wrap(j, h, t->cube ? 1 : t->wrap_t);
    block(t->fmt, &bw, &bh);
    uint64_t a = (uint64_t)t->base + (uint64_t)face * t->face + t->level[l] +
                 (uint64_t)(j / bh * ((w + bw - 1) / bw) + i / bw) * 64 + (j % bh * bw + i % bw) * bpp[t->fmt] / 8;
    switch (t->fmt) {
    case RGBA8888: return rd32(g, a);
    case ROWS: v = rd32(g, a); return rgba(v >> 16 & 255, v >> 8 & 255, v & 255, v >> 24);
    case RGB565: v = rd16(g, a); return rgba(x5(v >> 11), (v >> 5 & 63) << 2 | (v >> 5 & 63) >> 4, x5(v & 31), 255);
    case RGBA5551: v = rd16(g, a); return rgba(x5(v >> 11), x5(v >> 6 & 31), x5(v >> 1 & 31), v & 1 ? 255 : 0);
    case RGBA4444: v = rd16(g, a); return rgba((v >> 12) * 17, (v >> 8 & 15) * 17, (v >> 4 & 15) * 17, (v & 15) * 17);
    case L8: v = rd8(g, a); return rgba(v, v, v, 255);
    case A8: return rd8(g, a) << 24;
    default: v = rd16(g, a); return rgba(v & 255, v & 255, v & 255, v >> 8);
    }
}

static int mix(int a, int b, int f)
{
    return a + (((b - a) * f + 128) >> 8);
}
static uint32_t mix4(uint32_t a, uint32_t b, int f)
{
    uint32_t r = 0;
    for (int s = 0; s < 32; s += 8)
        r |= (uint32_t)mix(a >> s & 255, b >> s & 255, f) << s;
    return r;
}

static uint32_t sample_level(struct pnd_es2 *g, const struct tex *t, int l, int64_t u, int64_t v, bool linear, int face)
{
    if (!linear)
        return fetch(g, t, l, (int)((u + (t->w >> 1)) >> (16 + l)), (int)((v + (t->h >> 1)) >> (16 + l)),
                     face); /* a tie takes the right texel */
    u >>= l;
    v >>= l;
    u -= 1 << 15;
    v -= 1 << 15;
    int i = (int)(u >> 16), j = (int)(v >> 16), f = u >> 8 & 255;
    uint32_t a = mix4(fetch(g, t, l, i, j, face), fetch(g, t, l, i + 1, j, face), f),
             b = mix4(fetch(g, t, l, i, j + 1, face), fetch(g, t, l, i + 1, j + 1, face), f);
    return mix4(a, b, v >> 8 & 255);
}

static uint32_t sample(struct pnd_es2 *g, const struct tex *t, int64_t u, int64_t v, int lam, int face)
{
    int top = t->levels - 1;
    if (lam <= 0)
        return sample_level(g, t, 0, u, v, t->mag, face);
    if (t->min < 2)
        return sample_level(g, t, 0, u, v, t->min == 1, face);
    bool linear = t->min == 3 || t->min == 5;
    if (t->min < 4)
        return sample_level(g, t, imin((lam + 128) >> 8, top), u, v, linear, face);
    int l = imin(lam >> 8, top), f = l == top ? 0 : lam & 255;
    uint32_t a = sample_level(g, t, l, u, v, linear, face);
    return f ? mix4(a, sample_level(g, t, l + 1, u, v, linear, face), f) : a;
}

/* rho: texels a pixel with 16 fraction bits */
static int rho_lod(const struct tex *t, uint64_t rho)
{
    int lam = -32768;
    if (rho) {
        int n = bits(rho) - 1, f = (n >= 8 ? rho >> (n - 8) : rho << (8 - n)) & 255;
        lam = (n - 16) * 256 + f + log2_fix[f >> 2];
    }
    return clamp(lam + t->bias, -32768, 32512);
}

static int lod(const struct tex *t, int64_t uv[4][2])
{
    uint64_t rho = 0;
    for (int k = 1; k < 3; k++) {
        uint64_t a = llabs(uv[k][0] - uv[0][0]), b = llabs(uv[k][1] - uv[0][1]),
                 r = (a > b ? a : b) + ((a > b ? b : a) >> 1);
        if (r > rho)
            rho = r;
    }
    return rho_lod(t, rho);
}

static int cube_face(const f24 r[4], int32_t st[2])
{
    f24 m[3];
    for (int i = 0; i < 3; i++)
        m[i] = flush(r[i] & F24_MAX);
    int ax = m[0] >= m[1] && m[0] >= m[2] ? 0 : m[1] >= m[2] ? 1 : 2;
    bool neg = r[ax] >> 23 && m[ax];
    f24 s, t, h = mad(scalar(0, m[ax]), 0x3E0000, 0), f = neg ? SIGN : 0;
    if (ax == 0) {
        s = r[2] ^ f ^ SIGN;
        t = r[1] ^ SIGN;
    } else if (ax == 1) {
        s = r[0];
        t = r[2] ^ f;
    } else {
        s = r[0] ^ f;
        t = r[1] ^ SIGN;
    }
    st[0] = clamp(f24_to_s18(mad(s, h, 0x3E0000)), 0, 0x40000);
    st[1] = clamp(f24_to_s18(mad(t, h, 0x3E0000)), 0, 0x40000);
    return 2 * ax + neg;
}

/* a quad on two or three faces: the largest step of x, y or z */
static int edge_lod(const struct tex *t, f24 r[4][4])
{
    f24 m = 0, h;
    int32_t q[3][3];
    int64_t rho = 0;
    for (int i = 0; i < 3; i++) {
        f24 x = flush(r[0][i] & F24_MAX);
        if (x > m)
            m = x;
    }
    h = mad(scalar(0, m), 0x3E0000, 0);
    for (int k = 0; k < 3; k++)
        for (int i = 0; i < 3; i++)
            q[k][i] = f24_to_s18(mad(r[k][i], h, 0));
    for (int k = 1; k < 3; k++)
        for (int i = 0; i < 3; i++) {
            int64_t d = llabs((int64_t)q[k][i] - q[0][i]);
            if (d > rho)
                rho = d;
        }
    return rho_lod(t, rho * t->w >> 2);
}

static int64_t texel(int32_t s, int size)
{
    return (int64_t)s * size >> 2;
} /* S14.18 to texels with 16 fraction bits */

static void sample_quad(struct pnd_es2 *g, const struct tex *t, f24 res[4][4], bool bias)
{
    int64_t uv[4][2];
    int face[4] = {0}, lam;
    if (!t->bound) {
        fail(g, PND_ES2_BAD_PROGRAM);
        memset(res, 0, 16 * sizeof(f24));
        return;
    }
    for (int i = 0; i < 4; i++) {
        int32_t st[2] = {0, 0};
        if (t->cube)
            face[i] = cube_face(res[i], st);
        else {
            st[0] = f24_to_s18(res[i][0]);
            st[1] = f24_to_s18(res[i][1]);
        }
        uv[i][0] = texel(st[0], t->w);
        uv[i][1] = texel(st[1], t->h);
    }
    lam = t->cube && (face[0] != face[1] || face[0] != face[2]) ? edge_lod(t, res) : lod(t, uv);
    for (int i = 0; i < 4; i++) {
        uint32_t c =
            sample(g, t, uv[i][0], uv[i][1],
                   bias ? (int)clamp((int64_t)lam + (f24_to_s18(res[i][3]) >> 10), -32768, 32512) : lam, face[i]);
        for (int k = 0; k < 4; k++)
            res[i][k] = u8_to_f24(c >> 8 * k & 255);
    }
}

/* ---- programs (core.py) ---- */
/* again: read it from memory though it is known. A VERTS runs when it comes, and the memory may have changed since the
 * last one with these addresses; a draw's program is read once for the frame */
static const struct program *program(struct pnd_es2 *g, uint32_t a, uint32_t z, uint32_t u, int again)
{
    uint32_t n = (z & 1023) + 1, slots = z >> 10 & 127;
    struct program *p;
    for (p = g->progs; p; p = p->next)
        if (p->prog == a && p->n == n && p->uni == u && p->slots == slots) {
            if (!again)
                return p;
            goto read;
        }
    if (!(p = alloc(g, sizeof *p + n * sizeof p->i[0])))
        return NULL;
    memset(p, 0, sizeof *p + n * sizeof p->i[0]);
    p->prog = a;
    p->n = n;
    p->uni = u;
    p->slots = slots;
    p->next = g->progs;
    g->progs = p;
read:
    p->high = false;
    for (uint32_t k = 0; k < slots * 4; k++)
        p->u[k / 4][k % 4] = rd32(g, (uint64_t)u + 4 * k) & 0xFFFFFF;
    for (uint32_t k = 0; k < n; k++) {
        unsigned __int128 w = 0;
        struct ins *i = &p->i[k];
        for (int q = 0; q < 4; q++)
            w |= (unsigned __int128)rd32(g, (uint64_t)a + 16 * k + 4 * q) << 32 * q;
#define F(at, n) ((uint32_t)(w >> (at)) & ((1u << (n)) - 1))
        for (int q = 0; q < 3; q++) {
            struct operand *o = &i->s[q];
            int at = 15 * q;
            o->abs = F(at, 1);
            o->neg = F(at + 1, 1);
            o->reg = F(at + 10, 4);
            o->uni = F(at + 14, 1);
            for (int c = 0; c < 4; c++)
                o->sw[c] = F(at + 2 + 2 * c, 2);
        }
        i->u = F(45, 8);
        i->mask = F(53, 4);
        i->dst = F(57, 4);
        i->sat = F(61, 1);
        i->op = F(62, 3);
        i->samp = F(65, 3);
        i->one = F(68, 1);
        i->kind = F(69, 3);
        i->bias = F(72, 1);
#undef F
        if (i->kind <= K_TEX && i->dst > 7)
            p->high = true;
        for (int q = 0; q < 3; q++)
            if (!i->s[q].uni && i->s[q].reg > 7)
                p->high = true;
    }
    return p;
}

/* A quad through its program: kept pixels, and their colours. out: four vertices through theirs instead, what they
   write (SPEC_ES2 §4.1) */
static int quad(struct pnd_es2 *g, const struct program *p, const struct state *s, f24 reg[4][16][4], int alive,
                uint8_t color[4][4], f24 (*out)[16][4])
{
    int run = 15;
    uint32_t pc = 0, loop = 0, steps = 0;
    uint8_t cnt = 0;
    f24 res[4][4];
    for (;;) {
        if (pc >= p->n || ++steps > 1024 * 256) {
            fail(g, PND_ES2_BAD_PROGRAM);
            return 0;
        }
        const struct ins *i = &p->i[pc++];
        g->stats.instructions++;
        if (i->kind == K_LOOP) {
            cnt = i->u - 1;
            loop = pc;
            continue;
        }
        if (i->kind == K_ENDLOOP) {
            if (cnt && run)
                pc = loop;
            else
                run = 15;
            cnt--;
            continue;
        }
        const int deriv = i->kind == K_SCL && (i->op == 4 || i->op == 5)
                              ? 1 << (i->op & 1)
                              : 0; /* a of the right or lower pixel, c of the left or upper one */
        for (int q = 0; q < 4; q++) {
            f24 o[3][4];
            for (int k = 0; k < 3; k++) {
                const struct operand *a = &i->s[k];
                const int from = !deriv || k == 1 ? q : k == 0 ? q | deriv : q & ~deriv;
                const f24 *v = a->uni ? p->u[i->u] : reg[from][a->reg];
                for (int c = 0; c < 4; c++) {
                    f24 x = v[a->sw[c]];
                    o[k][c] = (a->abs ? x & F24_MAX : x) ^ (f24)a->neg << 23;
                }
            }
            if (i->one)
                for (int c = 0; c < 4; c++)
                    o[1][c] = ONE;
            if (i->kind == K_SCL && !deriv) {
                f24 r = i->op == 7 ? frac(o[0][0], o[1][0], o[2][0]) : i->op == 6 ? dot3(o[0], o[1]) : scalar(i->op, o[0][0]);
                if (i->sat)
                    r = saturate(r);
                for (int c = 0; c < 4; c++)
                    res[q][c] = r;
            } else
                for (int c = 0; c < 4; c++)
                    res[q][c] = lane(deriv ? 0 : i->op, i->sat, o[0][c], o[1][c], o[2][c]);
        }
        if (out && (i->kind == K_TEX || i->kind == K_KILL)) {
            fail(g, PND_ES2_BAD_PROGRAM);
            return 0;
        }
        if (out && (i->kind == K_END || (i->kind == K_ALU && !i->mask)))
            for (int q = 0; q < 4; q++)
                if (run >> q & 1)
                    memcpy(out[q][i->dst], res[q], sizeof res[q]);
        switch (i->kind) {
        case K_TEX: sample_quad(g, &s->tex[i->samp], res, i->bias); /* fall through */
        case K_ALU:
        case K_SCL:
            for (int q = 0; q < 4; q++)
                if (run >> q & 1)
                    for (int c = 0; c < 4; c++)
                        if (i->mask >> c & 1)
                            reg[q][i->dst][c] = res[q][c];
            break;
        case K_KILL:
            for (int q = 0; q < 4; q++)
                if (run >> q & 1 && ex(res[q][0]))
                    alive &= ~(1 << q);
            break;
        case K_BRK:
            for (int q = 0; q < 4; q++)
                if (ex(res[q][0]))
                    run &= ~(1 << q);
            break;
        default:
            for (int q = 0; q < 4; q++)
                for (int c = 0; c < 4; c++)
                    color[q][c] = f24_to_u8(res[q][c]);
            return alive;
        }
    }
}

/* ---- tiles (tilebuf.py) ---- */
static bool compare(int f, uint32_t a, uint32_t b)
{
    return (a < b && f & 1) || (a == b && f & 2) || (a > b && f & 4);
}

static uint8_t stencil_op(int op, uint8_t s, uint8_t ref)
{
    switch (op) {
    case 0: return s;
    case 1: return 0;
    case 2: return ref;
    case 3: return s == 255 ? 255 : s + 1;
    case 4: return s ? s - 1 : 0;
    case 5: return ~s;
    case 6: return s + 1;
    default: return s - 1;
    }
}

static int factor(int k, const uint8_t *s, const uint8_t *d, const uint8_t *c, int i)
{
    switch (k) {
    case 0: return 0;
    case 1: return 255;
    case 2: return s[i];
    case 3: return 255 - s[i];
    case 4: return d[i];
    case 5: return 255 - d[i];
    case 6: return s[3];
    case 7: return 255 - s[3];
    case 8: return d[3];
    case 9: return 255 - d[3];
    case 10: return i == 3 ? 255 : imin(s[3], 255 - d[3]);
    case 11: return c[i];
    case 12: return 255 - c[i];
    case 13: return c[3];
    case 14: return 255 - c[3];
    default: return 0;
    }
}

static void write_pixel(struct tile *t, const struct state *s, int k, const uint8_t *c, uint32_t z, bool front)
{
    uint32_t f = s->r[front ? STENCIL_FUNC : STENCIL_FUNC_BACK], o = s->r[front ? STENCIL_OP : STENCIL_OP_BACK],
             d = s->r[DEPTH], b = s->r[BLEND], ba = s->r[BLEND_ALPHA] & 1 ? s->r[BLEND_ALPHA] : b, m = s->r[COLOR_MASK];
    uint8_t ref = f >> 8, cm = f >> 16, wm = f >> 24, old = t->s[k];
#define STENCIL(sh)                                                                                                    \
    do {                                                                                                               \
        if (f & 1)                                                                                                     \
            t->s[k] = (old & ~wm) | (stencil_op(o >> (sh) & 7, old, ref) & wm);                                        \
    } while (0)
    if (f & 1 && !compare(f >> 1 & 7, old & cm, ref & cm)) {
        STENCIL(0);
        return;
    }
    if (d & 1) {
        if (!compare(d >> 1 & 7, z, t->z[k])) {
            STENCIL(3);
            return;
        }
        if (d >> 4 & 1)
            t->z[k] = z;
    }
    STENCIL(6);
#undef STENCIL
    uint8_t r[4];
    const uint8_t *dst = t->c[k];
    memcpy(r, c, 4);
    if (b & 1) {
        uint32_t cw = s->r[BLEND_COLOR];
        const uint8_t con[4] = {cw, cw >> 8, cw >> 16, cw >> 24};
        for (int i = 0; i < 4; i++) {
            uint32_t w = (i == 3 ? ba : b) >> 1;
            int x = c[i] * factor(w & 15, c, dst, con, i), y = dst[i] * factor(w >> 4 & 15, c, dst, con, i),
                eq = w >> 8 & 3;
            int v = eq == 0 ? x + y : eq == 1 ? x - y : y - x;
            r[i] = v < 0 ? 0 : imin((v + 127) / 255, 255);
            if (eq == 3)
                r[i] = (c[i] < dst[i]) != (w & 1) ? c[i]
                                                  : dst[i]; /* MIN or MAX, by the source factor's low bit (level 4) */
        }
    }
    for (int i = 0; i < 4; i++)
        if (m >> i & 1)
            t->c[k][i] = r[i];
}

static void clear_tile(struct tile *t, const struct rec *r, int tx, int ty)
{
    const uint32_t *s = r->st->r;
    uint8_t wm = s[STENCIL_FUNC] >> 24;
    int x0 = imax(r->x0, tx * TILE), y0 = imax(r->y0, ty * TILE), x1 = imin(s[SCISSOR_MAX] & 0xFFFF, (tx + 1) * TILE),
        y1 = imin(s[SCISSOR_MAX] >> 16, (ty + 1) * TILE);
    for (int y = y0; y < y1; y++)
        for (int x = x0; x < x1; x++) {
            int k = (y - ty * TILE) * TILE + x - tx * TILE;
            if (r->clear & 1)
                for (int c = 0; c < 4; c++)
                    if (s[COLOR_MASK] >> c & 1)
                        t->c[k][c] = s[CLEAR_COLOR] >> 8 * c;
            if (r->clear & 2 && s[DEPTH] >> 4 & 1)
                t->z[k] = s[CLEAR_DEPTH] & 0xFFFFFF;
            if (r->clear & 4)
                t->s[k] = (t->s[k] & ~wm) | (s[CLEAR_STENCIL] & wm);
        }
}

static void draw_tile(struct pnd_es2 *g, const struct rec *r, int tx, int ty)
{
    const struct state *s = r->st;
    const struct program *p = NULL;
    uint32_t flags = s->r[SHADER_SIZE];
    int n = r->nvar + (flags >> 22 & 1) + (flags >> 23 & 1);
    if (n > 16)
        return;
    int x0 = imax(r->x0, tx * TILE) & ~1, y0 = imax(r->y0, ty * TILE) & ~1, x1 = imin(r->x1, (tx + 1) * TILE),
        y1 = imin(r->y1, (ty + 1) * TILE);
    for (int qy = y0; qy < y1; qy += 2)
        for (int qx = x0; qx < x1; qx += 2) {
            int cov = 0;
            f24 reg[4][16][4];
            uint8_t color[4][4];
            for (int i = 0; i < 4; i++) {
                int px = qx + (i & 1), py = qy + (i >> 1);
                bool in = px >= r->x0 && px < r->x1 && py >= r->y0 && py < r->y1;
                int64_t xs = (px << 8) + 128 - r->rx, ys = (py << 8) + 128 - r->ry;
                for (int e = 0; in && e < 3; e++) {
                    int64_t v = r->er[e] + r->dx[e] * xs + r->dy[e] * ys;
                    in = v > 0 || (!v && r->tl[e]);
                }
                cov |= in << i;
            }
            if (!cov)
                continue;
            if (!p && !(p = program(g, s->r[SHADER_PROG], s->r[SHADER_SIZE], s->r[SHADER_UNI], 0)))
                return;
            if (flags >> 24 & 1 && (p->high || n > 8)) {
                fail(g, PND_ES2_BAD_PROGRAM);
                return;
            } /* it says that it uses registers 0 to 7 only */
            g->stats.quads++;
            for (int i = 0; i < 4; i++)
                inputs(r, qx + (i & 1), qy + (i >> 1), s->r[WINDOW], flags, reg[i]);
            for (int k = 0; k < 2; k++) { /* texels in place of a varying, or behind the inputs (SPEC_ES2 3.4) */
                const uint32_t e = s->r[VARYING_SIZE] >> (16 + 8 * k) & 255, v = e & 7, to = e >> 7 ? n + k : v;
                f24 res[4][4];
                if (!(e >> 6 & 1) || (int)v >= r->nvar)
                    continue;
                if (to > 15 || (flags >> 24 & 1 && to > 7)) {
                    fail(g, PND_ES2_BAD_PROGRAM);
                    return;
                }
                for (int i = 0; i < 4; i++)
                    for (int c = 0; c < 4; c++)
                        res[i][c] = c < 3 ? reg[i][v][c] : 0;
                sample_quad(g, &s->tex[e >> 3 & 7], res, false);
                for (int i = 0; i < 4; i++)
                    memcpy(reg[i][to], res[i], sizeof res[i]);
            }
            int alive = quad(g, p, s, reg, cov, color, NULL);
            g->stats.killed += __builtin_popcount(cov & ~alive);
            g->stats.pixels += __builtin_popcount(alive);
            for (int i = 0; i < 4; i++)
                if (alive >> i & 1) {
                    int px = qx + (i & 1), py = qy + (i >> 1);
                    write_pixel(&g->t, s, (py - ty * TILE) * TILE + px - tx * TILE, color[i],
                                depth_at(r, ((px << 8) + 128 - r->rx) >> 4, ((py << 8) + 128 - r->ry) >> 4), r->front);
                }
        }
}

/* ---- commands (gpu.py) ---- */
/* a clear of the whole tile (its part inside the target: w x h) */
static bool whole(const struct rec *r, int tx, int ty, int w, int h)
{
    const uint32_t *s = r->st->r;
    return r->clear && (s[SCISSOR_MIN] & 0xFFFF) <= (uint32_t)(tx * TILE) && s[SCISSOR_MIN] >> 16 <= (uint32_t)(ty * TILE) &&
           (s[SCISSOR_MAX] & 0xFFFF) >= (uint32_t)(tx * TILE + w) && s[SCISSOR_MAX] >> 16 >= (uint32_t)(ty * TILE + h);
}

/* the tile starts without a load and has nothing but clears of the whole tile (gpu.py plain) */
/* CRC-32C (reflected, 0x82F63B78) of one byte, without the final inversion */
static uint32_t crc_byte(uint32_t c, uint8_t v)
{
    c ^= v;
    for (int i = 0; i < 8; i++)
        c = c >> 1 ^ (c & 1 ? 0x82F63B78u : 0);
    return c;
}

static uint32_t crc_word(uint32_t c, uint32_t v)
{
    for (int i = 0; i < 4; i++)
        c = crc_byte(c, v >> 8 * i);
    return c;
}

static bool plain(const struct pnd_es2 *g, const struct bin *b, int tx, int ty, int w, int h, int flags, bool kept)
{
    const struct rec *first = g->rec[b->rec[0]];
    const uint32_t *s = first->st->r;
    bool fw = whole(first, tx, ty, w, h);
    if (!(flags & DISCARD) && !kept && !(fw && first->clear & 1 && (s[COLOR_MASK] & 15) == 15))
        return false;
    if (flags & LOAD_DEPTH && !(fw && (first->clear & 6) == 6 && s[DEPTH] >> 4 & 1 && s[STENCIL_FUNC] >> 24 == 0xFF))
        return false;
    for (uint32_t k = 0; k < b->n; k++)
        if (!whole(g->rec[b->rec[k]], tx, ty, w, h))
            return false;
    return true;
}

static void frame_end(struct pnd_es2 *g, int flags)
{
    const struct fb *f = &g->now.fb;
    struct tile *t = &g->t;
    uint32_t map = g->cmap & ~7u, bits[64] = {0};
    int nx = (f->w + TILE - 1) / TILE, ny = (f->h + TILE - 1) / TILE;
    /* the signatures (level 6): after the bits, whole 64-bit words of them */
    const bool sigs = map && g->cmap & 2;
    const int nsig = sigs ? (imin(nx * ny, 2048) + 1) & ~1 : 0;
    static uint32_t sig[2048];
    g->stats.frames++;
    if (map && !(g->cmap & 1))
        for (int k = 0; k < 64; k++)
            bits[k] = rd32(g, map + 4 * k);
    for (int k = 0; k < nsig; k++)
        sig[k] = g->cmap & 1 ? 0 : rd32(g, map + 256 + 4 * k);
    g->cmap &= ~1u;
    for (int tx = 0; tx < 64; tx++)
        for (int ty = 0; ty < 64; ty++) {
            struct bin *b = &g->bin[ty * 64 + tx];
            int w = imin(TILE, f->w - tx * TILE), h = imin(TILE, f->h - ty * TILE);
            if (!b->n)
                continue;
            memset(t->c, 0, sizeof t->c);
            memset(t->s, 0, sizeof t->s);
            for (int k = 0; k < TILE * TILE; k++)
                t->z[k] = 0xFFFFFF;
#define EACH                                                                                                           \
    for (int y = 0; y < h; y++)                                                                                        \
        for (int x = 0; x < w; x++)
#define AT ((uint64_t)(ty * TILE + y) * f->stride + (tx * TILE + x) * 4)
            const int n = ty * nx + tx;
            const bool kept = map && bits[n >> 5] >> (n & 31) & 1; /* memory holds the map's colour */
            if (!(flags & DISCARD) && kept)
                EACH
                {
                    uint8_t *c = t->c[y * TILE + x];
                    c[0] = g->cmap_color >> 16;
                    c[1] = g->cmap_color >> 8;
                    c[2] = g->cmap_color;
                    c[3] = g->cmap_color >> 24;
                }
            else if (!(flags & DISCARD))
                EACH
                {
                    uint32_t v = rd32(g, f->base + AT);
                    uint8_t *c = t->c[y * TILE + x];
                    c[0] = v >> 16;
                    c[1] = v >> 8;
                    c[2] = v;
                    c[3] = v >> 24;
                }
            if (flags & LOAD_DEPTH)
                EACH
                {
                    uint32_t v = rd32(g, f->depth + AT);
                    t->z[y * TILE + x] = v & 0xFFFFFF;
                    t->s[y * TILE + x] = v >> 24;
                }
            bool pl = plain(g, b, tx, ty, w, h, flags, kept);
            for (uint32_t k = 0; k < b->n; k++) {
                const struct rec *r = g->rec[b->rec[k]];
                if (r->clear)
                    clear_tile(t, r, tx, ty);
                else
                    draw_tile(g, r, tx, ty);
            }
            if (map) {
                const uint8_t *c = t->c[0];
                bool was = bits[n >> 5] >> (n & 31) & 1;
                pl = pl && ((uint32_t)c[3] << 24 | c[0] << 16 | c[1] << 8 | c[2]) == g->cmap_color;
                bits[n >> 5] = (bits[n >> 5] & ~(1u << (n & 31))) | (uint32_t)pl << (n & 31);
                if (pl && was && !(flags & KEEP_DEPTH)) {
                    g->stats.kept++; /* its colour is in memory already */
                    b->n = 0;
                    continue;
                }
            }
            bool same = false;
            if (sigs) {
                uint32_t crc = 0xFFFFFFFFu;
                for (int y = 0; y < h; y++)
                    for (int x = 0; x < ((w + 1) & ~1); x++) {
                        const uint8_t *c = t->c[y * TILE + x];
                        crc = crc_word(crc, x < w ? (uint32_t)c[3] << 24 | c[0] << 16 | c[1] << 8 | c[2] : 0);
                    }
                crc |= 1;
                same = sig[n] == crc;
                sig[n] = crc;
                if (same)
                    g->stats.same++; /* memory holds this already */
            }
            if (!same)
                EACH
                {
                    const uint8_t *c = t->c[y * TILE + x];
                    wr32(g, f->base + AT, (uint32_t)c[3] << 24 | c[0] << 16 | c[1] << 8 | c[2]);
                }
            if (flags & KEEP_DEPTH)
                EACH wr32(g, f->depth + AT, (uint32_t)t->s[y * TILE + x] << 24 | t->z[y * TILE + x]);
            b->n = 0;
        }
    if (map)
        for (int k = 0; k < 64; k++)
            wr32(g, map + 4 * k, bits[k]);
    for (int k = 0; k < nsig; k++)
        wr32(g, map + 256 + 4 * k, sig[k]);
    while (g->arena && g->arena->next) {
        struct block *b = g->arena;
        g->arena = b->next;
        free(b);
    }
    if (g->arena)
        g->arena->used = 0;
    g->nrec = 0;
    g->progs = NULL;
    g->snap = NULL;
}

static const struct state *snapshot(struct pnd_es2 *g)
{
    if (!g->snap) {
        struct state *s = alloc(g, sizeof *s);
        if (s)
            *s = g->now;
        g->snap = s;
    }
    return g->snap;
}

static void bin(struct pnd_es2 *g, struct rec *r)
{
    if (g->nrec == g->crec) {
        uint32_t n = g->crec ? 2 * g->crec : 4096;
        void *p = realloc(g->rec, n * sizeof *g->rec);
        if (!p) {
            fail(g, PND_ES2_NO_MEMORY);
            return;
        }
        g->rec = p;
        g->crec = n;
    }
    for (int ty = r->y0 / TILE; ty <= (r->y1 - 1) / TILE; ty++)
        for (int tx = r->x0 / TILE; tx <= (r->x1 - 1) / TILE; tx++) {
            struct bin *b = &g->bin[ty * 64 + tx];
            if (b->n == b->cap) {
                uint32_t n = b->cap ? 2 * b->cap : 64;
                void *p = realloc(b->rec, n * sizeof *b->rec);
                if (!p) {
                    fail(g, PND_ES2_NO_MEMORY);
                    return;
                }
                b->rec = p;
                b->cap = n;
            }
            b->rec[b->n++] = g->nrec;
        }
    g->rec[g->nrec++] = r;
}

static void clear(struct pnd_es2 *g, int mask)
{
    const struct state *s = snapshot(g);
    struct rec *r;
    if (!s)
        return;
    int x0 = s->r[SCISSOR_MIN] & 0xFFFF, y0 = s->r[SCISSOR_MIN] >> 16, x1 = imin(s->r[SCISSOR_MAX] & 0xFFFF, s->fb.w),
        y1 = imin(s->r[SCISSOR_MAX] >> 16, s->fb.h);
    if (x1 <= x0 || y1 <= y0 || !(r = alloc(g, sizeof *r)))
        return;
    memset(r, 0, sizeof *r);
    r->st = s;
    r->clear = mask & 7 ? mask & 7 : 8;
    r->x0 = x0;
    r->y0 = y0;
    r->x1 = x1;
    r->y1 = y1;
    bin(g, r);
}

static void draw(struct pnd_es2 *g, int nvar, uint32_t vb, uint32_t count, uint32_t ib)
{
    const struct state *s = snapshot(g);
    uint8_t size[8] = {0};
    int nc = 0;
    struct vert v[3];
    if (!s)
        return;
    if (nvar < 0 || nvar > 8) {
        fail(g, PND_ES2_BAD_PACKET);
        return;
    }
    for (int i = 0; i < nvar; i++)
        nc += size[i] = (s->r[VARYING_SIZE] >> 2 * i & 3) + 1;
    uint32_t stride = 16 + ((4 * nc + 7) & ~7);
    for (uint32_t t = 0; t + 3 <= count && !g->err; t += 3) {
        const struct vert *p[3] = {&v[0], &v[1], &v[2]};
        for (int i = 0; i < 3; i++) {
            uint64_t a = vb + (uint64_t)(ib ? rd16(g, ib + 2 * ((uint64_t)t + i)) : t + i) * stride;
            v[i].x = rd32(g, a);
            v[i].y = rd32(g, a + 4);
            v[i].z = rd32(g, a + 8) & 0xFFFFFF;
            v[i].rhw = word_f32(rd32(g, a + 12));
            for (int c = 0; c < nc; c++)
                v[i].v[c] = word_f32(rd32(g, a + 16 + 4 * c));
        }
        g->stats.triangles++;
        enum { LIM = 8192 << 8 };
        bool far = false;
        for (int i = 0; i < 3; i++)
            far |= v[i].x >= LIM || v[i].x < -LIM || v[i].y >= LIM || v[i].y < -LIM;
        if (far) {
            fail(g, PND_ES2_BAD_PACKET);
            return;
        } /* past the guard band (P, D2): the driver has to clip */
        struct rec *r = setup(g, p, s, nvar, size);
        if (r)
            bin(g, r);
        else
            g->stats.culled++;
    }
}

/* Vertices through a program, written as draw() reads them (SPEC_ES2 §4.1). a: the inputs' components, two bits each,
   b: how many inputs and varyings */
static void verts(struct pnd_es2 *g, uint32_t a, uint32_t b, const uint32_t *w)
{
    const struct program *p = program(g, w[1], w[2], w[3], 1);
    const int nin = (b >> 4 & 7) + 1, nvar = b & 15;
    uint32_t in = 0, nc = 0;
    if (!p)
        return;
    if (nvar > 8) {
        fail(g, PND_ES2_BAD_PACKET);
        return;
    }
    for (int k = 0; k < nin; k++)
        in += (a >> 2 * k & 2) + 2; /* a register begins with 8 bytes */
    for (int k = 0; k < nvar; k++)
        nc += (g->now.r[VARYING_SIZE] >> 2 * k & 3) + 1;
    const uint32_t step = 4 * in, stride = 16 + ((4 * nc + 7) & ~7u);
    for (uint32_t first = 0; first < w[6] && !g->err; first += 4) {
        f24 reg[4][16][4] = {0}, out[4][16][4] = {0};
        uint8_t none[4][4];
        const int have = w[6] - first < 4 ? (int)(w[6] - first) : 4;
        for (int q = 0; q < have; q++) {
            uint64_t at = w[4] + (uint64_t)(first + q) * step;
            for (int k = 0; k < nin; k++) {
                reg[q][k][3] = ONE;
                for (uint32_t c = 0; c <= (a >> 2 * k & 3); c++)
                    reg[q][k][c] = rd32(g, at + 4 * c) & 0xFFFFFF;
                at += 4 * ((a >> 2 * k & 2) + 2);
            }
        }
        quad(g, p, NULL, reg, 15, none, out);
        for (int q = 0; q < have; q++) {
            uint64_t at = w[5] + (uint64_t)(first + q) * stride;
            const f24 *o = out[q][0];
            const int32_t z = f24_to_fixed(o[2], 0, 0xFFFFFF);
            wr32(g, at, f24_to_fixed(o[0], 8, 0x1FFFFF));
            wr32(g, at + 4, f24_to_fixed(o[1], 8, 0x1FFFFF));
            wr32(g, at + 8, z < 0 ? 0 : z);
            wr32(g, at + 12, f24_to_f32(o[3]));
            at += 16;
            for (int k = 0; k < nvar; k++)
                for (uint32_t c = 0; c <= (g->now.r[VARYING_SIZE] >> 2 * k & 3); c++, at += 4)
                    wr32(g, at, f24_to_f32(out[q][1 + k][c]));
            if (nc & 1)
                wr32(g, at, 0);
            g->stats.vertices++;
        }
    }
}

struct pnd_es2 *pnd_es2_new(void *mem, size_t size)
{
    struct pnd_es2 *g = calloc(1, sizeof *g);
    if (!g)
        return NULL;
    uint32_t *r = g->now.r;
    g->mem = mem;
    g->size = size;
    r[SCISSOR_MAX] = 0xFFFFFFFF;
    r[DEPTH] = 0x10;
    r[STENCIL_FUNC] = r[STENCIL_FUNC_BACK] = 0xFFFF0000;
    r[BLEND] = 0x22;
    r[COLOR_MASK] = 15;
    r[CLEAR_DEPTH] = 0xFFFFFF;
    return g;
}

void pnd_es2_free(struct pnd_es2 *g)
{
    if (!g)
        return;
    for (struct block *b = g->arena, *n; b; b = n) {
        n = b->next;
        free(b);
    }
    for (int i = 0; i < 64 * 64; i++)
        free(g->bin[i].rec);
    free(g->rec);
    free(g);
}

const struct pnd_es2_stats *pnd_es2_get_stats(const struct pnd_es2 *g)
{
    return &g->stats;
}

int pnd_es2_run(struct pnd_es2 *g, const uint32_t *w, size_t n)
{
    static const uint8_t len[11] = {1, 2, 4, 1, 1, 3, 9, 4, 2, 3, 7};
    for (size_t i = 0; i < n;) {
        uint32_t op = w[i] >> 24, a = w[i] >> 16 & 255, b = w[i] & 0xFFFF;
        const uint32_t *p = w + i;
        if (op > 10 || i + len[op] > n)
            return fail(g, PND_ES2_BAD_PACKET);
        switch (op) {
        case OP_SET_REG:
            if (b >= NREG || (b >= 0x20 && b < 0x40))
                return fail(g, PND_ES2_BAD_PACKET);
            if (g->now.r[b] != p[1]) {
                g->now.r[b] = p[1];
                g->snap = NULL;
            }
            break;
        case OP_DRAW: draw(g, (int)a - 0x10, p[1], p[2], p[3]); break;
        case OP_CLEAR: clear(g, a); break;
        case OP_FRAME_END: frame_end(g, a); break;
        case OP_FENCE: wr32(g, p[1], p[2]); break;
        case OP_BIND_TEXTURE:
            if (a > 7)
                return fail(g, PND_ES2_BAD_PACKET);
            texture_words(g, &g->now.tex[a], p + 1);
            g->snap = NULL;
            break;
        case OP_SET_FB:
            g->now.fb = (struct fb){
                .base = p[1], .w = p[2] & 0xFFFF, .h = p[2] >> 16, .stride = p[3], .depth = g->now.fb.depth};
            g->cmap = 0;
            g->snap = NULL;
            if (g->now.fb.w > 2048 || g->now.fb.h > 2048 ||
                (g->now.fb.w + TILE - 1) / TILE * ((g->now.fb.h + TILE - 1) / TILE) > 2048)
                return fail(g, PND_ES2_BAD_PACKET);
            break;
        case OP_SET_DEPTH:
            g->now.fb.depth = p[1];
            g->snap = NULL;
            break;
        case OP_SET_CLEAR_MAP:
            g->cmap = p[1];
            g->cmap_color = p[2];
            break;
        case OP_VERTS: verts(g, w[i] >> 8 & 0xFFFF, b, p); break;
        }
        i += len[op];
    }
    return g->err;
}
