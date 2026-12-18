/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* Four values at a time for mf_vs.c, and rounding to integers without a call.
 * ARM with NEON only. mesa/math_test.c compares them with the C library. */
#include <math.h>
#include <stdint.h>
#include <arm_neon.h>

/* lrintf and lrint: to the nearest, halves to even, as the FPU is set */
static inline int32_t
mf_round(float x)
{
   float r;
   __asm__("vcvtr.s32.f32 %0, %1" : "=t"(r) : "t"(x));
   int32_t i;
   memcpy(&i, &r, 4);
   return i;
}
static inline int32_t
mf_roundd(double x)
{
   float r;
   __asm__("vcvtr.s32.f64 %0, %P1" : "=t"(r) : "w"(x));
   int32_t i;
   memcpy(&i, &r, 4);
   return i;
}

/* four of them: lrint((double)z[l] * k) for each lane, in registers all the
 * way (a store of single lanes and a load of the four stalls the A9) */
static inline int32x4_t
mf_roundd4(float32x4_t z, double k)
{
   float32x4_t r;
   __asm__("vmov q0, %q1\n\t"
           "vcvt.f64.f32 d16, s0\n\t"
           "vcvt.f64.f32 d17, s1\n\t"
           "vcvt.f64.f32 d18, s2\n\t"
           "vcvt.f64.f32 d19, s3\n\t"
           "vmul.f64 d16, d16, %P2\n\t"
           "vmul.f64 d17, d17, %P2\n\t"
           "vmul.f64 d18, d18, %P2\n\t"
           "vmul.f64 d19, d19, %P2\n\t"
           "vcvtr.s32.f64 s0, d16\n\t"
           "vcvtr.s32.f64 s1, d17\n\t"
           "vcvtr.s32.f64 s2, d18\n\t"
           "vcvtr.s32.f64 s3, d19\n\t"
           "vmov %q0, q0"
           : "=w"(r)
           : "w"(z), "w"(k)
           : "d0", "d1", "d16", "d17", "d18", "d19");
   return vreinterpretq_s32_f32(r);
}

/* truncf and floorf, the sign of a zero too. From 2^23 on all numbers are
 * whole; those and what is not a number stay */
static inline float32x4_t
mf_whole4(float32x4_t a, float32x4_t t)
{
   const uint32x4_t sign =
      vandq_u32(vreinterpretq_u32_f32(a), vdupq_n_u32(0x80000000));
   return vbslq_f32(
      vcltq_f32(vabsq_f32(a), vdupq_n_f32(8388608)),
      vreinterpretq_f32_u32(vorrq_u32(vreinterpretq_u32_f32(t), sign)), a);
}
static inline float32x4_t
mf_trunc4(float32x4_t a)
{
   return mf_whole4(a, vcvtq_f32_s32(vcvtq_s32_f32(a)));
}
static inline float32x4_t
mf_floor4(float32x4_t a)
{
   const float32x4_t t = vcvtq_f32_s32(vcvtq_s32_f32(a));
   return mf_whole4(
      a, vsubq_f32(
            t, vreinterpretq_f32_u32(vandq_u32(
                  vcgtq_f32(t, a), vreinterpretq_u32_f32(vdupq_n_f32(1))))));
}

static inline float32x4_t
mf_rcp4(float32x4_t a)
{
   float32x4_t r = vrecpeq_f32(a);
   r = vmulq_f32(r, vrecpsq_f32(a, r));
   return vmulq_f32(r, vrecpsq_f32(a, r));
}
static inline float32x4_t
mf_rsq4(float32x4_t a)
{
   float32x4_t r = vrsqrteq_f32(a);
   r = vmulq_f32(r, vrsqrtsq_f32(a, vmulq_f32(r, r)));
   return vmulq_f32(
      r,
      vrsqrtsq_f32(
         a, vmulq_f32(r, r))); /* r * r first: 0 and infinity come out right */
}

/* a > 0, finite and normal. m in [sqrt(1/2), sqrt(2)), log2(a) = e + log2(m);
 * the series of cephes' logf */
static inline float32x4_t
mf_log2_4(float32x4_t a)
{
   const float32x4_t one = vdupq_n_f32(1);
   int32x4_t i = vsubq_s32(vreinterpretq_s32_f32(a), vdupq_n_s32(0x3F3504F3)),
             e = vshrq_n_s32(i, 23);
   float32x4_t x = vsubq_f32(vreinterpretq_f32_s32(
                                vaddq_s32(vandq_s32(i, vdupq_n_s32(0x7FFFFF)),
                                          vdupq_n_s32(0x3F3504F3))),
                             one),
               z = vmulq_f32(x, x), y;
   static const float c[12] = {3.3333331174E-1f,
                               -2.4999993993E-1f,
                               2.0000714765E-1f,
                               -1.6668057665E-1f,
                               1.4249322787E-1f,
                               -1.2420140846E-1f,
                               1.1676998740E-1f,
                               -1.1514610310E-1f,
                               7.0376836292E-2f,
                               0.44269504088896340736f,
                               .5f};
   const float32x4_t c0 = vld1q_f32(c), c4 = vld1q_f32(c + 4),
                     c8 = vld1q_f32(c + 8);
#define K(v, k)                                                                \
   vdupq_lane_f32(k < 2 ? vget_low_f32(v) : vget_high_f32(v), k & 1)
   const float32x4_t z2 = vmulq_f32(z, z),
                     p0 = vmlaq_lane_f32(K(c0, 0), x, vget_low_f32(c0), 1),
                     p1 = vmlaq_lane_f32(K(c0, 2), x, vget_high_f32(c0), 1),
                     p2 = vmlaq_lane_f32(K(c4, 0), x, vget_low_f32(c4), 1),
                     p3 = vmlaq_lane_f32(K(c4, 2), x, vget_high_f32(c4), 1),
                     q0 = vmlaq_f32(p0, p1, z), q1 = vmlaq_f32(p2, p3, z),
                     q2 = vmlaq_lane_f32(q1, z2, vget_low_f32(c8), 0);
   y = vmlaq_f32(q0, q2, z2);
   y = vsubq_f32(
      vmulq_f32(vmulq_f32(y, x), z),
      vmulq_lane_f32(z, vget_high_f32(c8), 0)); /* ln(1 + x) = x + y */
   const float32x4_t r = vaddq_f32(
      vaddq_f32(vmulq_lane_f32(vaddq_f32(x, y), vget_low_f32(c8), 1), y), x);
   return vaddq_f32(r, vcvtq_f32_s32(e));
}
static inline float32x4_t
mf_exp2_4(float32x4_t x) /* 0 below -126, infinite from 128 */
{
   const float32x4_t lo = vdupq_n_f32(-126), hi = vdupq_n_f32(128),
                     magic = vdupq_n_f32(12582912);
   const uint32x4_t under = vcltq_f32(x, lo), over = vcgeq_f32(x, hi);
   x = vminq_f32(vmaxq_f32(x, lo), vdupq_n_f32(127.99999f));
   const float32x4_t n = vsubq_f32(vaddq_f32(x, magic), magic),
                     f = vsubq_f32(x, n);
   static const float c[8] = {1,
                              6.931472028550421E-1f,
                              2.402264791363012E-1f,
                              5.550332471162809E-2f,
                              9.618437357674640E-3f,
                              1.339887440266574E-3f,
                              1.535336188319500E-4f};
   const float32x4_t c0 = vld1q_f32(c), c4 = vld1q_f32(c + 4),
                     g = vmulq_f32(f, f),
                     p0 = vmlaq_lane_f32(K(c0, 0), f, vget_low_f32(c0), 1),
                     p1 = vmlaq_lane_f32(K(c0, 2), f, vget_high_f32(c0), 1),
                     p2 = vmlaq_lane_f32(
                        vmlaq_lane_f32(K(c4, 0), f, vget_low_f32(c4), 1), g,
                        vget_high_f32(c4), 0);
   float32x4_t y = vmlaq_f32(vmlaq_f32(p0, p1, g), p2, vmulq_f32(g, g));
#undef K
   int32x4_t e = vcvtq_s32_f32(n),
             h = vshrq_n_s32(e, 1); /* 2^128 * y can be finite: in two steps */
#define POW2(i)                                                                \
   vreinterpretq_f32_s32(vshlq_n_s32(vaddq_s32(i, vdupq_n_s32(127)), 23))
   y = vmulq_f32(vmulq_f32(y, POW2(h)), POW2(vsubq_s32(e, h)));
#undef POW2
   return vbslq_f32(
      over, vdupq_n_f32(INFINITY),
      vreinterpretq_f32_u32(vbicq_u32(vreinterpretq_u32_f32(y), under)));
}
static inline bool
mf_any(uint32x4_t m)
{
   uint32x2_t t = vorr_u32(vget_low_u32(m), vget_high_u32(m));
   return vget_lane_u64(vreinterpret_u64_u32(t), 0) != 0;
}
static inline float32x4_t
mf_pow4(float32x4_t a, float32x4_t b)
{
   const float32x4_t zero = vdupq_n_f32(0);
   const uint32x4_t z = vceqq_f32(a, zero), big = vdupq_n_u32(0x7F800000);
   /* a negative, tiny, infinite or not a number, b infinite or not a number, 0
    * to a negative power: the C library */
   const uint32x4_t odd = vorrq_u32(
      vbicq_u32(vorrq_u32(vmvnq_u32(vcgeq_f32(a, vdupq_n_f32(1.17549435e-38f))),
                          vcgeq_u32(vreinterpretq_u32_f32(a), big)),
                z),
      vorrq_u32(vcgeq_u32(vreinterpretq_u32_f32(vabsq_f32(b)), big),
                vandq_u32(z, vcltq_f32(b, zero))));
   if (mf_any(odd)) {
      float p[4], q[4];
      vst1q_f32(p, a);
      vst1q_f32(q, b);
      for (int i = 0; i < 4; i++)
         p[i] = powf(p[i], q[i]);
      return vld1q_f32(p);
   }
   const float32x4_t r =
      mf_exp2_4(vmulq_f32(b, mf_log2_4(vbslq_f32(z, vdupq_n_f32(1), a))));
   return vbslq_f32(
      z,
      vreinterpretq_f32_u32(
         vandq_u32(vceqq_f32(b, zero), vreinterpretq_u32_f32(vdupq_n_f32(1)))),
      r);
}
