"""Check the 7.12 s Filmplusgear camera original against iPhone HEVC exports.

Usage: python3 scripts/check-raw-camera.py footage.mov output.mov output.mp4
Requires NumPy, ffprobe and FFmpeg with a ProRes RAW decoder.
"""
import argparse
import json
import subprocess
from fractions import Fraction
from pathlib import Path

import numpy as np


def check(condition, message):
    if not condition:
        raise ValueError(message)


def probe(path, original=False):
    data = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-show_packets", "-show_streams", "-show_entries",
        "stream=index,codec_type,codec_name,width,height,channels,sample_rate,time_base,start_pts:"
        "packet=stream_index,pts,duration", "-of", "json", str(path)
    ]))
    video, = [s for s in data["streams"] if s["codec_type"] == "video"]
    audio, = [s for s in data["streams"] if s["codec_type"] == "audio"]
    check(video["codec_name"] == ("prores_raw" if original else "hevc"), "Unexpected video codec")
    check((video["width"], video["height"]) == (4112, 2176), "Changed dimensions")
    pcm = original or path.suffix.lower() == ".mov"
    check(audio["codec_name"] == ("pcm_s24le" if pcm else "aac"), "Unexpected audio codec")
    check((audio["channels"], audio["sample_rate"]) == (4, "48000"), "Changed audio format")
    for stream in (video, audio):
        check(stream["start_pts"] == 0, "Shifted track start")
        packets = sorted((p["pts"], p["duration"]) for p in data["packets"]
                         if p["stream_index"] == stream["index"])
        check(all(t + d == u for (t, d), (u, _) in zip(packets, packets[1:])), "Packet discontinuity")
        if stream is video:
            scale = Fraction(video["time_base"])
            check(len(packets) == 178 and all(t * scale == Fraction(i, 25) and d * scale == Fraction(1, 25)
                                             for i, (t, d) in enumerate(packets)), "Bad video timeline")
    return pcm


def decode(path, sound):
    options = (["-map", "0:a:0", "-f", "s32le"] if sound else
               ["-map", "0:v:0", "-vf", "scale=514:272:flags=area,format=gray16le",
                "-fps_mode", "passthrough", "-f", "rawvideo"])
    raw = subprocess.check_output(["ffmpeg", "-v", "error", "-xerror", "-threads", "2",
                                   "-apply_cropping", "0", "-i", str(path), *options, "-"])
    if sound:
        return np.frombuffer(raw, "<i4").reshape(341760, 4)
    return np.frombuffer(raw, "<u2").reshape(178, 272, 514).astype(np.float32)


def features(frames, axis):
    values = np.diff(frames, axis=axis).reshape(len(frames) - int(axis == 0), -1)
    values -= values.mean(axis=0)
    values -= values.mean(axis=1, keepdims=True)
    return values / np.maximum(1e-6, np.linalg.norm(values, axis=1, keepdims=True))


def check_audio(source, encoded, pcm):
    if pcm:
        check(np.array_equal(source, encoded), "PCM samples changed")
        return

    def correlate(x, y):
        x, y = x.astype(float), y.astype(float)
        spectrum = np.fft.rfft(y) * np.fft.rfft(x).conj()
        # Some of the seven windows contain an odd number of samples.
        scores = np.fft.irfft(spectrum, n=len(x)) / (np.linalg.norm(x) * np.linalg.norm(y))
        check(scores.argmax() == 0 and scores[0] > 0.4, "AAC channel shift or mismatch")
        return scores[0]

    for channel in range(4):
        correlate(source[:, channel], encoded[:, channel])
    # The fourth channel has the strongest signal. Check local drift as well.
    for window in np.array_split(np.arange(len(source)), 7):
        check(correlate(source[window, 3], encoded[window, 3]) > 0.95, "AAC window mismatch")


def verify(reference, outputs):
    probe(reference, original=True)
    source = decode(reference, False)
    audio = decode(reference, True)
    for output in outputs:
        pcm = probe(output)
        frames = decode(output, False)
        for axis, name in [(2, "picture"), (0, "transition")]:
            scores = features(frames, axis) @ features(source, axis).T
            wrong = np.flatnonzero(scores.argmax(axis=1) != np.arange(len(scores)))
            check(not wrong.size, f"{name} mismatch at {wrong}")
        check_audio(audio, decode(output, True), pcm)
        print(f"{output.name} passed 178 pictures, 177 transitions, 25 fps and 4 channels at 48 kHz")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("outputs", nargs="+", type=Path)
    args = parser.parse_args()
    verify(args.reference, args.outputs)
