"""Verify the 25 fps RAW repeat fixture against its HEVC/PCM export.

Usage: python3 check-raw-repeat.py short28.mov export.mov 288
Requires FFmpeg, ffprobe and NumPy. The first argument is one 26-frame
camera cycle. Identical cycles cannot be distinguished from one another.
"""
import json
from pathlib import Path
import subprocess
import sys

import numpy as np


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def decode(path, audio):
    options = (["-map", "0:a:0", "-f", "s32le"] if audio else
               ["-map", "0:v:0", "-vf", "scale=128:68:flags=area,format=gray16le",
                "-fps_mode", "passthrough", "-f", "rawvideo"])
    return ["ffmpeg", "-v", "error", "-xerror", "-threads", "3", "-apply_cropping",
            "0", "-i", str(path), *options, "-"]


def normalize(frames, center):
    values = frames.astype(np.float32) - center
    values -= values.mean(axis=1, keepdims=True)
    return values / np.maximum(1e-6, np.linalg.norm(values, axis=1, keepdims=True))


def check(reference, output, cycles):
    require(cycles > 0, "Expected a positive cycle count")
    info = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-show_streams", "-show_packets",
        "-show_entries", "stream=index,codec_name,channels,width,height,sample_rate:"
        "packet=stream_index,pts_time,duration_time", "-of", "json", str(output)]))
    streams = {s["codec_name"]: s for s in info["streams"]}
    video, audio = streams["hevc"], streams["pcm_s24le"]
    require((video["width"], video["height"]) == (4112, 2176), "Resolution changed")
    require((audio["channels"], audio["sample_rate"]) == (4, "48000"), "PCM format changed")
    for stream in (video, audio):
        packets = sorted((float(p["pts_time"]), float(p["duration_time"]))
                         for p in info["packets"] if p["stream_index"] == stream["index"])
        if stream is video:
            require(len(packets) == cycles * 26, "Video count mismatch")
            require(all(abs(t - i / 25) < 2e-6 for i, (t, _) in enumerate(packets)),
                    "Video timestamp mismatch")
        end = 0
        for t, duration in packets:
            require(abs(t - end) < 2e-6 and duration > 0, f"Gap or overlap at {t}s")
            end = t + duration
        require(abs(end - cycles * 1.04) < 2e-6, f"Unexpected end {end}s")

    for is_audio in (True, False):
        sample = subprocess.check_output(decode(reference, is_audio))
        require(len(sample) == (49920 * 4 * 4 if is_audio else 26 * 128 * 68 * 2),
                "Invalid reference cycle")
        if not is_audio:
            frames = np.frombuffer(sample, "<u2").reshape(26, -1)
            center = frames.mean(axis=0, dtype=np.float32)
            template = normalize(frames, center)
        with subprocess.Popen(decode(output, is_audio), stdout=subprocess.PIPE) as proc:
            try:
                for i in range(cycles):
                    block = proc.stdout.read(len(sample))
                    require(len(block) == len(sample), f"Truncated cycle {i}")
                    if is_audio:
                        require(block == sample, f"PCM mismatch in cycle {i}")
                    else:
                        pixels = np.frombuffer(block, "<u2").reshape(26, -1)
                        scores = normalize(pixels, pixels.mean(axis=0, dtype=np.float32)) @ template.T
                        bad = np.flatnonzero(scores.argmax(axis=1) != np.arange(26))
                        require(not bad.size, f"Unexpected frame IDs at {bad + i * 26}")
                require(not proc.stdout.read(1), "Extra decoded data")
                require(proc.wait() == 0, "Decoder error")
            finally:
                if proc.poll() is None:
                    proc.kill()
    print(f"Matched {cycles * 26} frames and {cycles * 49920} four-channel PCM sample frames")


if __name__ == "__main__":
    check(Path(sys.argv[1]), Path(sys.argv[2]), int(sys.argv[3]))
