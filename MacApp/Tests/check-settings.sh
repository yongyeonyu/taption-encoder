#!/bin/bash
# Run a separately built Debug app with a fake wallet and generated clips only.
set -euo pipefail
app=${1:?"Pass the isolated BOKKI Encoder.app path"}
work=${2:?"Pass an external work directory"}
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = com.bokki.encoder.settingscheck
root=$(mktemp -d "$work/mac-check.XXXXXX")
echo "$root"
mkdir "$root/inputs" "$root/out"
export TMPDIR="$root/"
ffmpeg -nostdin -v error -filter_threads 1 -f lavfi -i testsrc2=size=1920x1080:rate=30000/1001 \
  -f lavfi -i sine=frequency=440:sample_rate=48000 -t 1 -c:v libx264 -threads 1 -preset ultrafast \
  -crf 23 -pix_fmt yuv420p -c:a aac "$root/inputs/clip.mov"
ffmpeg -nostdin -v error -display_rotation 90 -i "$root/inputs/clip.mov" -c copy "$root/inputs/portrait.mov"
touch "$root/inputs/skip.txt" "$root/broken.mp4"
BOKKI_SETTINGS_CHECK="$root" "$app/Contents/MacOS/BOKKI Encoder" --bokki-output-folder "$root/out" -AppleLanguages '(ko)' \
    > "$root/check.log" 2>&1 || { tail -30 "$root/check.log"; exit 1; }
grep -E '^(DISCLOSURE|POPOVER|BATCH|OUTPUT|CANCEL|ERROR|MAC_SETTINGS)' "$root/check.log"
grep -q '^MAC_SETTINGS_OK' "$root/check.log"
if [[ -n "$(find "$root" -type f -name '.bokki-*' -print -quit)" ]]; then
    echo 'A partial conversion was left in the destination' >&2
    exit 1
fi
python3 -E - "$root/out" <<'PY'
import json, pathlib, subprocess, sys
files = sorted(pathlib.Path(sys.argv[1]).glob('*_BOKKI*'))
assert len(files) == 11, files
for path in files:
    media = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-show_streams',
        '-show_format', '-of', 'json', str(path)]))
    video, = [s for s in media['streams'] if s['codec_type'] == 'video']
    audio, = [s for s in media['streams'] if s['codec_type'] == 'audio']
    rotation = next((s['rotation'] for s in video.get('side_data_list', []) if 'rotation' in s), 0)
    dimensions = (video['width'], video['height'])
    if rotation % 180:
        dimensions = dimensions[::-1]
    brand = media['format']['tags']['major_brand'].strip()
    print(path.name, video['codec_name'], dimensions, brand, video['avg_frame_rate'], audio['codec_name'])
    assert (brand == 'qt') == (path.suffix == '.mov')
    assert video['avg_frame_rate'] == "30000/1001"
    assert video['nb_frames'] == '30' and audio['codec_name'] == 'aac'
    assert abs(float(video['duration']) - float(audio['duration'])) < 0.05
    assert abs(float(video['duration']) - 1.001) < 0.01
PY
