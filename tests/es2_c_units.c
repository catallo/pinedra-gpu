/* The C model's inner functions, for tests/test_es2_c.py */
#ifndef SRC
#define SRC "../model/es2_c/pnd_es2.c"
#endif
#include SRC
uint32_t t_lane(int op, int sat, f24 a, f24 b, f24 c) { return lane(op, sat, a, b, c); }
uint32_t t_dot(const f24 *a, const f24 *b) { return dot3(a, b); }
uint32_t t_scalar(int op, f24 x) { return scalar(op, x); }
uint32_t t_u8(f24 x) { return f24_to_u8(x); }
int64_t t_texel(int32_t s, int n) { return texel(s, n); }
int32_t t_s16(f24 x) { return f24_to_s18(x); }
int32_t t_fixed(f24 x, int frac, uint32_t top) { return f24_to_fixed(x, frac, top); }
uint32_t t_tof32(f24 x) { return f24_to_f32(x); }
uint32_t t_from8(uint32_t x) { return u8_to_f24(x); }
uint32_t t_tof(uint64_t m, int e, int neg) { return to_f24(m, e, neg); }
uint32_t t_recip(uint32_t m) { return recip(m); }
double t_f32(double x) { return f32(x); }
int64_t t_quant(double x, int f) { return quantize(x, f); }
int t_mix(int a, int b, int f) { return mix(a, b, f); }
int t_cube(const f24 *r, int32_t *st) { return cube_face(r, st); }
int t_edge(const f24 *r, int w, int bias) { struct tex t = { .w = w, .bias = bias }; f24 v[4][4]; memcpy(v, r, sizeof v); return edge_lod(&t, v); }
int t_lod(const int64_t *uv, int bias) { struct tex t = { .bias = bias }; int64_t v[4][2]; memcpy(v, uv, sizeof v); return lod(&t, v); }
