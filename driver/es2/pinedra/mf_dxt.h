/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* S3TC blocks to R, G, B, A bytes, the results of Mesa's texcompress_s3tc_tmp.h.
 * That one finds a block's colours again for each of its 16 texels: a game that
 * loads a texture while it plays lost a whole picture's time to it. */
#ifndef MF_DXT_H
#define MF_DXT_H
#include <stdint.h>
#include <string.h>

/* kind: 0 DXT1 without alpha, 1 DXT1 with it, 3 DXT3, 5 DXT5 */
static inline void
mf_dxt_block(int kind, const uint8_t *a, uint8_t *o, unsigned stride)
{
   const uint8_t *const s = kind > 1 ? a + 8 : a;
   const unsigned c0 = s[0] | s[1] << 8, c1 = s[2] | s[3] << 8;
   uint32_t bits = s[4] | s[5] << 8 | s[6] << 16 | (uint32_t)s[7] << 24;
   uint8_t p[4][4];
   uint32_t w[4];
   p[0][0] = (c0 >> 8 & 0xF8) | c0 >> 13;
   p[0][1] = (c0 >> 3 & 0xFC) | (c0 >> 9 & 3);
   p[0][2] = (c0 << 3 & 0xF8) | (c0 >> 2 & 7);
   p[1][0] = (c1 >> 8 & 0xF8) | c1 >> 13;
   p[1][1] = (c1 >> 3 & 0xFC) | (c1 >> 9 & 3);
   p[1][2] = (c1 << 3 & 0xF8) | (c1 >> 2 & 7);
   const int four = kind > 1 || c0 > c1;
   for (int k = 0; k < 3; k++) {
      const unsigned x = p[0][k], y = p[1][k];
      p[2][k] = four ? (2 * x + y) / 3 : (x + y) / 2;
      p[3][k] = four ? (x + 2 * y) / 3 : 0;
   }
   /* DXT3 and DXT5 have the alpha of each texel elsewhere */
   p[0][3] = p[1][3] = p[2][3] = kind > 1 ? 0 : 255;
   p[3][3] = kind > 1 || (kind == 1 && !four) ? 0 : 255;
   memcpy(w, p, 16);
   if (kind <= 1) {
      for (int y = 0; y < 4; y++, o += stride, bits >>= 8) {
         const uint32_t t[4] = {w[bits & 3], w[bits >> 2 & 3], w[bits >> 4 & 3],
                                w[bits >> 6 & 3]};
         memcpy(o, t, 16);
      }
      return;
   }
   uint8_t alpha[16];
   if (kind == 3)
      for (int k = 0; k < 16; k++)
         alpha[k] = (a[k / 2] >> 4 * (k & 1) & 15) * 17;
   else {
      const unsigned x = a[0], y = a[1];
      uint8_t v[8] = {x, y};
      for (unsigned k = 2; k < 8; k++)
         v[k] = x > y   ? (x * (8 - k) + y * (k - 1)) / 7
                : k < 6 ? (x * (6 - k) + y * (k - 1)) / 5
                : k < 7 ? 0
                        : 255;
      for (int h = 0; h < 2; h++) {
         uint32_t b = a[2 + 3 * h] | a[3 + 3 * h] << 8 | a[4 + 3 * h] << 16;
         for (int k = 0; k < 8; k++, b >>= 3)
            alpha[8 * h + k] = v[b & 7];
      }
   }
   for (int y = 0; y < 4; y++, o += stride) {
      uint8_t t[16];
      for (int x = 0; x < 4; x++, bits >>= 2) {
         memcpy(t + 4 * x, &w[bits & 3], 4);
         t[4 * x + 3] = alpha[4 * y + x];
      }
      memcpy(o, t, 16);
   }
}

/* whole blocks: o has room for them where w and h are no multiples of 4 */
static inline void
mf_dxt(int kind, uint8_t *o, unsigned stride, const uint8_t *a, unsigned row,
       unsigned w, unsigned h)
{
   for (unsigned y = 0; y < h; y += 4, a += row, o += 4 * stride)
      for (unsigned x = 0; x < w; x += 4)
         mf_dxt_block(kind, a + x / 4 * (kind > 1 ? 16 : 8), o + 4 * x, stride);
}
#endif
