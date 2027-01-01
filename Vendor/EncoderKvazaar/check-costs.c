// Compare against the actual functions from the pinned upstream release.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "cost-reference.h"
#include "arm-costs.h"

static uint32_t seed = 397;
static uint32_t next_value(void) {
    seed = seed * 1664525u + 1013904223u;
    return seed >> 8;
}

int main(void) {
    uint8_t a[64 * 97 + 16], b[64 * 97 + 16];
    for (int i = 0; i < 4096; ++i) {
        int w = 1 + i % 64, h = 1 + next_value() % 64;
        int sa = 64 + next_value() % 33, sb = 64 + next_value() % 33;
        if (i < 128) {
            memset(a, 0, sizeof(a));
            memset(b, i < 64 ? 255 : 0, sizeof(b));
            h = 64;
        } else {
            for (size_t j = 0; j < sizeof(a); ++j) {
                a[j] = next_value();
                b[j] = next_value();
            }
        }
        const uint8_t *p = a + next_value() % 16, *q = b + next_value() % 16;
        if (encoder_sad(p, q, w, h, sa, sb) != reg_sad_generic(p, q, w, h, sa, sb)
            || encoder_ssd(p, q, sa, sb, w) != pixels_calc_ssd_generic(p, q, sa, sb, w)
            || encoder_satd8(p, sa, q, sb) != satd_8x8_subblock_generic(p, sa, q, sb)) {
            fprintf(stderr, "Mismatch at case %d, size %dx%d, strides %d/%d\n", i,w,h,sa,sb);
            return 1;
        }
    }
    puts("4096 cases passed for each of SAD, SSD and SATD");
    return 0;
}
