#!/bin/bash
# Run after swift test in Packages/bokki-encoder-kit. No personal media or app sandbox access.
set -euo pipefail
cd "$(dirname "$0")/.."
modules=${1:-Packages/bokki-encoder-kit/.build/debug}
work=$(mktemp -d "${TMPDIR:-/tmp}/bokki-handoff.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cat > "$work/Copy.swift" <<'SWIFT'
import AVFoundation
import Foundation
import BokkiEncoderCore
@main struct Copy {
    static func main() async throws {
        try await LosslessCopy.copy(source: URL(fileURLWithPath: CommandLine.arguments[1]),
            destination: URL(fileURLWithPath: CommandLine.arguments[2]), fileType: CommandLine.arguments[2].hasSuffix(".mp4") ? .mp4 : .mov,
            options: .init(copiesMetadataTracks: true, preservesOriginalContainer: true))
    }
}
SWIFT
swiftc -parse-as-library -I "$modules" -L "$modules" -lBokkiEncoderCore "$work/Copy.swift" -o "$work/copy"
ffmpeg -nostdin -v error -f lavfi -i testsrc2=size=320x180:rate=30000/1001 \
  -f lavfi -i sine=frequency=440:sample_rate=48000 -f lavfi -i sine=frequency=880:sample_rate=48000 \
  -map 0:v -map 1:a -map 2:a -t 1 -c:v libx264 -x264-params "colorprim=bt709:transfer=bt709:colormatrix=bt709" -threads 1 -c:a aac \
  -colorspace bt709 -color_primaries bt709 -color_trc bt709 -movflags use_metadata_tags \
  -metadata com.bokki.look.applied=1 -metadata 'com.bokki.colorreference={"version":1,"matrix":[1,0,0,0,1,0,0,0,1],"appliedToPixels":true}' \
  -metadata 'com.taption.shotguide.capture={"lutRecipeVersion":"1","lutIdentifier":"shotguide-golden_years_film","lutScope":"full_frame","lutApplied":"1","lutIntensity":"0.8","outputRole":"processed"}' "$work/in.mov"
"$work/copy" "$work/in.mov" "$work/out.mov"
python3 -B "../BOKKI Cam/Scripts/check_bokki_video.py" "$work/in.mov" "$work/out.mov"
cmp "$work/in.mov" "$work/out.mov"
for file in in out; do
  ffmpeg -nostdin -v error -i "$work/$file.mov" -map 0:v -map 0:a -c copy -f streamhash -hash sha256 - > "$work/$file.hash"
done
test "$(wc -l < "$work/in.hash")" -eq 3
diff -u "$work/in.hash" "$work/out.hash"
echo "Video and both audio stream hashes match."

# Exercise both common HDR transfers with real 10-bit codec samples, delayed audio,
# portrait rotation and an NTSC clock. Stretch the PQ control to 10 minutes by
# repeating encoded packets, keeping the test practical on a development Mac.
for transfer in arib-std-b67 smpte2084; do
  trc=18
  if [[ "$transfer" == smpte2084 ]]; then trc=16; fi
  ffmpeg -nostdin -v error -f lavfi -i color=size=160x96:rate=30000/1001:duration=1.001 \
    -vf format=yuv420p10le -c:v libx265 -preset ultrafast -threads 1 \
    -x265-params "pools=none:frame-threads=1:log-level=error:bframes=0:colorprim=9:transfer=$trc:colormatrix=9" -tag:v hvc1 \
    -color_primaries bt2020 -colorspace bt2020nc -color_trc "$transfer" "$work/$transfer.mov"
  repeats=1
  if [[ "$transfer" == smpte2084 ]]; then repeats=599; fi
  duration=$(python3 -c 'import sys; print((int(sys.argv[1])+1)*1.001)' "$repeats")
  ffmpeg -nostdin -v error -stream_loop "$repeats" -display_rotation 90 -i "$work/$transfer.mov" \
    -itsoffset 0.125 -f lavfi -i anullsrc=r=48000:cl=stereo -t "$duration" \
    -map 0:v -map 1:a -c:v copy -tag:v hvc1 -c:a aac -threads 1 "$work/$transfer-in.mp4"
  "$work/copy" "$work/$transfer-in.mp4" "$work/$transfer-out.mp4"
  cmp "$work/$transfer-in.mp4" "$work/$transfer-out.mp4"
  ffprobe -v error -show_streams -of json "$work/$transfer-out.mp4" >"$work/tracks.json"
  python3 - "$work/tracks.json" "$transfer" "$repeats" <<'PY'
import json, sys
from fractions import Fraction
with open(sys.argv[1]) as f:
    video, audio = json.load(f)["streams"]
assert video["pix_fmt"] == "yuv420p10le" and video["codec_name"] == "hevc"
assert video["color_transfer"] == sys.argv[2]
assert (video["color_primaries"], video["color_space"]) == ("bt2020", "bt2020nc")
assert any(abs(s.get("rotation", 0)) == 90 for s in video["side_data_list"])
assert Fraction(video["avg_frame_rate"]) == Fraction(30000, 1001)
assert int(video["nb_frames"]) == 30 * (int(sys.argv[3]) + 1)
assert audio["codec_name"] == "aac" and 0.09 < float(audio["start_time"]) < 0.14
drift = abs(float(video["duration"]) - float(audio["duration"]) - float(audio["start_time"]))
assert drift < 0.025, drift
print(sys.argv[2], video["nb_frames"], "frames, A/V end difference", round(drift * 1000, 2), "ms")
PY
done
