// Export 8x8 luma sums in coded order for frame identity checks. The input
// remains untouched. This uses the macOS slice of the app's own decoder.
#include "../Sources/TaptionFFmpegDecodeBridge.h"
#include <stdio.h>
#include <stdlib.h>

typedef TaptionFFmpegDecodeBridgeWritableNV12Frame Frame;
typedef struct {
    uint8_t *pixels;
    int width, height, count;
    uint16_t *row;
} Reference;

static int32_t acquire(Frame *f, void *opaque) {
    Reference *r = opaque;
    if (f->width <= 0 || f->height <= 0 || f->width % 8 || f->height % 8 ||
        f->width > 16384 || f->height > 16384) return 1;
    if (!r->pixels) {
        r->width = f->width;
        r->height = f->height;
        r->pixels = calloc((size_t)r->width * r->height * 3 / 2 + 64, 1);
        r->row = calloc(r->width / 8, sizeof(*r->row));
    }
    if (!r->pixels || !r->row || f->width != r->width || f->height != r->height) return 1;
    f->yBytes = r->pixels;
    f->uvBytes = r->pixels + r->width * r->height;
    f->yBytesPerRow = f->uvBytesPerRow = r->width;
    return 0;
}

static int32_t commit(Frame *f, void *opaque) {
    Reference *r = opaque;
    if (r->count != f->frameIndex) return 1;
    for (int y = 0; y < r->height; y += 8) {
        for (int x = 0; x < r->width; x += 8) {
            unsigned sum = 0;
            for (int j = 0; j < 8; ++j)
                for (int i = 0; i < 8; ++i)
                    sum += f->yBytes[(y+j)*f->yBytesPerRow+x+i];
            r->row[x/8] = (uint16_t)sum;
        }
        size_t n = r->width / 8;
        if (fwrite(r->row, sizeof(*r->row), n, stdout) != n) return 1;
    }
    fprintf(stderr, "%d %.9f\n", r->count++, f->ptsSeconds);
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2 && argc != 3) return 2;
    Reference ref = {0};
    TaptionFFmpegDecodeBridgeProbeResult result = {0};
    char err[512] = {0};
    int status = taption_ffmpeg_decode_bridge_decode_video_to_nv12(
        argv[1], argc == 3 ? 1 : 0, acquire, commit, &ref, &result, err, sizeof(err));
    free(ref.row);
    free(ref.pixels);
    if (status) fprintf(stderr, "%s\n", err);
    return status || ref.count == 0 || ref.count != result.frameCount || fflush(stdout) != 0;
}
