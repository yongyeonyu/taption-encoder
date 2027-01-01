// Link with the macOS bridge slice and pass the bundled VC-1 Raw.vc1 and Y41P.avi fixtures.
// Optional: pass the raw sample with uppercase .VC1, then Interlaced MPEG-2.mpg.
#include "../Sources/TaptionFFmpegDecodeBridge.h"
#include <stdio.h>

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "Line %d failed (%s) %s\n", __LINE__, #condition, error); \
    return 1; \
} } while (0)

static int32_t count_frame(const TaptionFFmpegDecodeBridgeFrame *frame, void *opaque) {
    int *count = opaque;
    if (!frame->bgraBytes || frame->frameIndex != *count || frame->bytesPerRow != 4 * frame->width) {
        return -1;
    }
    ++*count;
    return 0;
}

int main(int argc, char **argv) {
    char error[512] = {0};
    CHECK((argc >= 3 && argc <= 5) || argc == 7);
    TaptionFFmpegVideoHeader header;
    CHECK(taption_ffmpeg_read_video_header(NULL, &header) == TaptionFFmpegDecodeBridgeStatusInvalidArgument);
    CHECK(taption_ffmpeg_read_video_header(argv[1], NULL) == TaptionFFmpegDecodeBridgeStatusInvalidArgument);
    if (argc == 7) {
        // Rotation Tags.mkv and Long Subtitles.mkv use video codecs absent from this decoder.
        CHECK(taption_ffmpeg_read_video_header(argv[5], &header) == 0);
        CHECK(header.width == 160 && header.height == 96 && header.clockwiseDegrees == 270);
        CHECK(header.colorPrimaries == 9 && header.colorTransfer == 16 && header.colorMatrix == 9);
        CHECK(header.videoEndSeconds == 3.0);
        CHECK(taption_ffmpeg_read_video_header(argv[6], &header) == 0);
        CHECK(header.width == 64 && header.height == 48 && header.clockwiseDegrees == 0);
        CHECK(header.videoEndSeconds == 3.0);
    }
    for (int i = 1; i < argc && i <= 3; ++i) {
        TaptionFFmpegDecodeBridgeProbeResult video = {0};
        CHECK(taption_ffmpeg_decode_bridge_probe_video(argv[i], &video, error, sizeof(error)) == 0);
        CHECK(video.frameCount == 1);
        CHECK(video.width == (i == 2 ? 160 : 720));
        CHECK(video.height == (i == 2 ? 120 : 480));
        for (int limit = 1; limit <= 3; ++limit) {
            int count = 0;
            CHECK(taption_ffmpeg_decode_bridge_decode_video_to_bgra(
                argv[i], limit, count_frame, &count, &video, error, sizeof(error)) == 0);
            CHECK(count == limit && video.frameCount == limit);
        }
    }
    TaptionFFmpegDecodeBridgeAudioProbeResult audio = {0};
    CHECK(taption_ffmpeg_decode_bridge_decode_audio_s16(
        argv[2], NULL, NULL, &audio, error, sizeof(error)) == 0);
    CHECK(audio.sampleCount > 0);
    CHECK(taption_ffmpeg_decode_bridge_probe_audio_s16(
        argv[1], &audio, error, sizeof(error)) == TaptionFFmpegDecodeBridgeStatusAudioStreamMissing);
    CHECK(taption_ffmpeg_decode_bridge_probe_video(
        NULL, NULL, error, sizeof(error)) == TaptionFFmpegDecodeBridgeStatusInvalidArgument);
    CHECK(taption_ffmpeg_decode_bridge_probe_audio_s16(
        NULL, NULL, error, sizeof(error)) == TaptionFFmpegDecodeBridgeStatusInvalidArgument);
    CHECK(taption_ffmpeg_decode_bridge_decode_audio_s16(
        NULL, NULL, NULL, NULL, error, sizeof(error)) == TaptionFFmpegDecodeBridgeStatusInvalidArgument);
    if (argc >= 5) {
        TaptionFFmpegDecodeBridgeProbeResult video = {0};
        int count = 0;
        CHECK(taption_ffmpeg_decode_bridge_decode_video_to_bgra(
            argv[4], 0, count_frame, &count, &video, error, sizeof(error)) == 0);
        CHECK(count == 45 && video.frameCount == 45);
        CHECK(video.averageFrameRate > 29.969 && video.averageFrameRate < 29.971);
        CHECK(taption_ffmpeg_decode_bridge_decode_audio_s16(
            argv[4], NULL, NULL, &audio, error, sizeof(error)) == 0);
        CHECK(audio.sampleCount > 0);
    }
    return 0;
}
