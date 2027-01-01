"""Run the isolated settingscheck app on the short, synthetic media regression fixtures."""
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile


def streams(path):
    data = sp.check_output([
        "ffprobe", "-v", "error", "-count_frames", "-show_streams", "-of", "json", path
    ])
    return json.loads(data)["streams"]


def luma(path):
    # FFmpeg applies the original display matrix while decoding. Compare actual
    # pixels because a sideways frame stretched to portrait also has the right size.
    return sp.check_output([
        "ffmpeg", "-nostdin", "-v", "error", "-threads", "1", "-i", path, "-an",
        "-pix_fmt", "gray", "-fps_mode", "passthrough", "-f", "rawvideo", "-"
    ])


def check(source, output):
    tracks = streams(output)
    video, = [s for s in tracks if s["codec_type"] == "video"]
    audio = [s for s in tracks if s["codec_type"] == "audio"]
    if video["codec_name"] != "hevc" or int(video["nb_read_frames"]) != 30 or abs(float(video["duration"]) - 3) > .01:
        raise ValueError(f"Unexpected picture duration or frame count for {source.name}")
    if source.name == "Narrowband.3gp":
        sound, = audio
        if sound["codec_name"] != "aac" or int(sound["sample_rate"]) != 48000 or abs(float(sound["duration"]) - 3) > .05:
            raise ValueError("Expected three seconds of 48 kHz AAC")
    elif audio:
        raise ValueError("Unexpected audio in silent Matroska output")
    if source.name == "Rotation Tags.mkv":
        if (video["width"], video["height"], video.get("color_primaries"), video.get("color_transfer")) != (
            96, 160, "bt2020", "smpte2084"
        ):
            raise ValueError("Portrait dimensions or colour metadata lost")
        before, after = luma(source), luma(output)
        size = 96 * 160
        if len(before) != size * 30 or len(after) != len(before):
            raise ValueError("Unexpected decoded length")
        worst = max(sum(abs(a-b) for a, b in zip(before[i:i+size], after[i:i+size])) / size
                    for i in range(0, len(before), size))
        print(f"Maximum frame mean luma difference {worst:.2f}")
        if worst > 20:
            raise ValueError("Decoded picture does not match the source orientation")
    print("PASS", source.name, output)


def main(app, work):
    bundle = sp.check_output(["plutil", "-extract", "CFBundleIdentifier", "raw", app/"Contents/Info.plist"], text=True)
    if bundle.strip() != "com.bokki.encoder.settingscheck":
        raise SystemExit("Requires the isolated settingscheck app")
    fixtures = Path(__file__).resolve().parents[2]/"TaptionEncoderTests/Fixtures"
    for name in ["Long Subtitles.mkv", "Rotation Tags.mkv", "Narrowband.3gp"]:
        test = Path(tempfile.mkdtemp(prefix="media-check.", dir=work))
        print("Testing", name, test, flush=True)
        (test/"inputs").mkdir()
        (test/"out").mkdir()
        source = fixtures/name
        shutil.copyfile(source, test/"inputs"/name)
        with (test/"run.log").open("w") as log:
            sp.run([app/"Contents/MacOS/BOKKI Encoder", "--bokki-output-folder", test/"out"],
                   env=dict(os.environ, TMPDIR=str(test)+"/", BOKKI_SETTINGS_CHECK=str(test), BOKKI_FRAME_CHECK="hevc"),
                   stdout=log, stderr=sp.STDOUT, check=True, timeout=180)
        output, = (test/"out").glob("*.mp4")
        check(source, output)


if __name__ == "__main__":
    main(*(Path(arg).resolve() for arg in sys.argv[1:]))
