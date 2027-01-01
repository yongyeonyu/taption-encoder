// Motion search on arm64. Keep the same 8-bit costs as Kvazaar 2.3.1,
// including SATD rounding per 8x8 subblock. No vector load crosses a row.
#pragma once
#include <arm_neon.h>
#include <stdint.h>

static inline unsigned encoder_sad(const uint8_t *a, const uint8_t *b,
                                   int width, int height, unsigned sa, unsigned sb) {
    uint32x4_t sums = vdupq_n_u32(0);
    unsigned tail = 0;
    for (int y = 0; y < height; ++y) {
        const uint8_t *p = a + y * sa, *q = b + y * sb;
        int x = 0;
        for (; x + 16 <= width; x += 16) {
            uint8x16_t d = vabdq_u8(vld1q_u8(p+x), vld1q_u8(q+x));
            sums = vpadalq_u16(sums, vpaddlq_u8(d));
        }
        if (x + 8 <= width) {
            sums = vpadalq_u16(sums, vabdl_u8(vld1_u8(p+x), vld1_u8(q+x)));
            x += 8;
        }
        for (; x < width; ++x)
            tail += p[x] > q[x] ? p[x] - q[x] : q[x] - p[x];
    }
    return vaddvq_u32(sums) + tail;
}

static inline unsigned encoder_ssd(const uint8_t *a, const uint8_t *b,
                                   int sa, int sb, int width) {
    uint32x4_t sums = vdupq_n_u32(0);
    unsigned tail = 0;
    for (int y = 0; y < width; ++y) {
        const uint8_t *p = a + y * sa, *q = b + y * sb;
        int x = 0;
        for (; x + 8 <= width; x += 8) {
            uint8x8_t d = vabd_u8(vld1_u8(p+x), vld1_u8(q+x));
            sums = vpadalq_u16(sums, vmull_u8(d, d));
        }
        for (; x < width; ++x) {
            int d = p[x] - q[x];
            tail += d * d;
        }
    }
    return vaddvq_u32(sums) + tail;
}

static inline void encoder_butterfly(int16x8_t *a, int16x8_t *b) {
    int16x8_t left = *a;
    *a = vaddq_s16(left, *b);
    *b = vsubq_s16(left, *b);
}

static inline void encoder_hadamard(int16x8_t r[8]) {
    for (int i = 0; i < 4; ++i)
        encoder_butterfly(&r[i], &r[i+4]);
    for (int i = 0; i < 8; i += 4) {
        encoder_butterfly(&r[i], &r[i+2]);
        encoder_butterfly(&r[i+1], &r[i+3]);
    }
    for (int i = 0; i < 8; i += 2)
        encoder_butterfly(&r[i], &r[i+1]);
}

// Transpose between two identical 1D transforms. Each coefficient is
// bounded by 64 * 255, so signed 16-bit lanes suffice until reduction.
static inline void encoder_transpose(int16x8_t r[8]) {
    for (int i = 0; i < 8; i += 2) {
        int16x8x2_t t = vtrnq_s16(r[i], r[i+1]);
        r[i] = t.val[0];
        r[i+1] = t.val[1];
    }
    for (int i = 0; i < 8; i += 4) {
        for (int j = i; j < i+2; ++j) {
            int32x4x2_t t = vtrnq_s32(vreinterpretq_s32_s16(r[j]),
                                        vreinterpretq_s32_s16(r[j+2]));
            r[j] = vreinterpretq_s16_s32(t.val[0]);
            r[j+2] = vreinterpretq_s16_s32(t.val[1]);
        }
    }
    for (int i = 0; i < 4; ++i) {
        int16x8_t a = r[i], b = r[i+4];
        r[i] = vcombine_s16(vget_low_s16(a), vget_low_s16(b));
        r[i+4] = vcombine_s16(vget_high_s16(a), vget_high_s16(b));
    }
}

static inline unsigned encoder_satd8(const uint8_t *a, int sa, const uint8_t *b, int sb) {
    int16x8_t r[8];
    for (int y = 0; y < 8; ++y) {
        r[y] = vreinterpretq_s16_u16(vsubl_u8(vld1_u8(a+y*sa), vld1_u8(b+y*sb)));
    }
    encoder_hadamard(r);
    encoder_transpose(r);
    encoder_hadamard(r);
    int32x4_t sums = vdupq_n_s32(0);
    for (int i = 0; i < 8; ++i)
        sums = vpadalq_s16(sums, vabsq_s16(r[i]));
    return (vaddvq_s32(sums) + 2) >> 2;
}
