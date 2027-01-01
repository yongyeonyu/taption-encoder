"""Audit continuous ProRes RAW HQ camera footage, without rewriting sensor data.

Pass the camera MOV, a directory on the external test volume, and the compiled
RawReference executable to prepare. Then compare that directory to the phone's
HEVC MP4. Requires FFmpeg, ffprobe and NumPy. Compare the sensor-order luma
separately from the display matrix. The reference and phone share a decoder,
so this tests frame identity, timing and muxing, not RAW color accuracy.
"""
import argparse
import json
from fractions import Fraction
from pathlib import Path
import subprocess

import numpy as np


def require(ok, message):
    if not ok:
        raise ValueError(message)


def metadata(path):
    fields = ("stream=index,codec_type,codec_name,width,height,time_base,start_pts,"
              "duration_ts,channels,sample_rate:stream_side_data=rotation:"
              "packet=stream_index,pts,duration")
    info = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-show_entries", fields, "-of", "json", str(path)
    ]))
    v, = [s for s in info["streams"] if s["codec_type"] == "video"]
    a, = [s for s in info["streams"] if s["codec_type"] == "audio"]
    rotation = next((s["rotation"] for s in v.get("side_data_list", []) if "rotation" in s), 0)
    require(a["codec_name"] == "aac" and a["channels"] == 2 and a["sample_rate"] == "48000",
            "Expected 48 kHz stereo AAC")
    for stream in (v, a):
        packets = sorted((p["pts"], p["duration"]) for p in info["packets"]
                         if p["stream_index"] == stream["index"])
        require(packets and all(d > 0 for _, d in packets), "Invalid packets")
        require(all(t+d == u for (t, d), (u, _) in zip(packets, packets[1:])),
                f"Track {stream['index']} has gaps or overlaps")
        if stream is v:
            ticks = [t for t, _ in packets] + [sum(packets[-1])]
    return dict(codec=v["codec_name"], width=v["width"], height=v["height"],
                rotation=rotation % 360, pts=ticks, clock=v["time_base"],
                start=a["start_pts"] * float(Fraction(a["time_base"])),
                duration=a["duration_ts"] * float(Fraction(a["time_base"])))


def sound(path, info):
    raw = subprocess.check_output([
        "ffmpeg", "-v", "error", "-xerror", "-i", str(path), "-map", "0:a:0",
        "-f", "f32le", "-"
    ])
    signal = np.frombuffer(raw, "<f4").reshape(-1, 2)
    samples = round(info["duration"] * 48000)
    require(samples <= len(signal) < samples+1024, f"AAC samples {len(signal)} expected {samples}")
    return signal[:samples]


def prepare(src, directory, decoder):
    info = metadata(src)
    require(info["codec"] == "prores_raw", "Expected original ProRes RAW")
    directory.mkdir(exist_ok=True)
    np.save(directory/"sound.npy", sound(src, info))
    with (directory/"luma.bin").open("wb") as y, (directory/"timeline.log").open("w") as log:
        subprocess.run([str(decoder), str(src)], stdout=y, stderr=log, check=True)
    times = np.loadtxt(directory/"timeline.log")
    ticks = np.array(info["pts"][:-1]) * float(Fraction(info["clock"]))
    require(times.shape == (len(ticks), 2) and np.array_equal(times[:, 0], np.arange(len(ticks)))
            and np.allclose(times[:, 1], ticks, rtol=0, atol=1e-7), "Source decoder PTS mismatch")
    require((directory/"luma.bin").stat().st_size == len(ticks)*info["width"]*info["height"]//32,
            "Source luma truncated")
    (directory/"input.json").write_text(json.dumps(info))
    print("Reference", len(ticks), "frames", info["width"], info["height"], "audio", info["duration"])


def signatures(y, axis):
    # Keep the comparison matrix small. Compute a gradient or motion signature
    # for each picture from the same 8x8 blocks in the reference and export.
    values = np.diff(y, axis=axis)
    values = values.reshape(len(values), -1)
    values -= values.mean(axis=0)
    values -= values.mean(axis=1, keepdims=True)
    return values / np.maximum(1e-7, np.linalg.norm(values, axis=1, keepdims=True))


def confirm_near_match(path, shape, reference, index, other):
    """Resolve a neighboring match at full block density, without seeking by nominal fps."""
    if abs(index-other) != 1 or index == 0 or index == shape[0]-1:
        return False
    start, end = max(0, index-8), min(shape[0]-1, index+8)
    raw = subprocess.check_output([
        "ffmpeg", "-v", "error", "-xerror", "-threads", "2", "-noautorotate", "-i", str(path),
        "-map", "0:v:0", "-vf", f"select='between(n,{start},{end})',extractplanes=y",
        "-frames:v", str(end-start+1), "-fps_mode", "passthrough", "-f", "rawvideo", "-"
    ])
    pixels = np.frombuffer(raw, "u1").reshape(end-start+1, shape[1], 8, shape[2], 8)
    actual = pixels.sum(axis=(2, 4), dtype=np.float32)
    original = reference[start:end+1].astype(np.float32)
    k = index - start
    for axis, indices in ((2, [k]), (0, [k-1, k])):
        scores = signatures(actual, axis) @ signatures(original, axis).T
        for row in indices:
            print("Full grid", index, "axis", axis, "row", row+start,
                  "best", int(scores[row].argmax())+start, "score", scores[row, row])
            if np.count_nonzero(scores[row] >= scores[row, row]) != 1:
                return False
    return True


def compare_audio(x, y):
    print("Presented samples", len(x), len(y))
    require(abs(len(x)-len(y)) <= 1, "Audio length changed")
    n = min(len(x), len(y))
    lags, correlations = [], []
    for indices in np.array_split(np.arange(n), max(1, n//48000)):
        for channel in range(2):
            a, b = x[indices, channel].astype(float), y[indices, channel].astype(float)
            a -= a.mean()
            b -= b.mean()
            scale = np.linalg.norm(a) * np.linalg.norm(b)
            require(scale > 1e-10, "Silent window, sync cannot be confirmed")
            cross = np.fft.rfft(b) * np.fft.rfft(a).conj()
            scores = np.fft.irfft(cross, n=len(a)) / scale
            offset = int(np.argmax(scores))
            lags.append(offset if offset < len(a)//2 else offset-len(a))
            correlations.append(float(scores[offset]))
    print("Audio windows", len(lags), "lag range in samples", min(lags), max(lags),
          "minimum correlation", round(min(correlations), 5))
    require(max(map(abs, lags)) <= 1 and min(correlations) > 0.8, "Audio alignment failed")
    require(np.array_equal(x, y), "Presented audio samples changed during AAC passthrough")
    print("Identical presented AAC samples per channel", n)


def compare(directory, out):
    ref = json.loads((directory/"input.json").read_text())
    info = metadata(out)
    require(info["codec"] == "hevc", "Expected HEVC")
    for key in ("width", "height", "rotation"):
        require(ref[key] == info[key], f"{key} mismatch {ref[key]} vs {info[key]}")
    require(len(ref["pts"]) == len(info["pts"]), "Frame count mismatch")
    times = [np.array(m["pts"]) * float(Fraction(m["clock"])) for m in (ref, info)]
    delta = np.abs(times[1]-times[0])
    print("Max PTS error ms", delta[:-1].max()*1000, "end error ms", delta[-1]*1000,
          "audio start delta ms", (info["start"]-ref["start"])*1000)
    shape = (len(ref["pts"])-1, ref["height"]//8, ref["width"]//8)
    y = np.memmap(directory/"luma.bin", dtype="<u2", mode="r", shape=shape)
    # Both surfaces are video-range NV12 or yuv420p. Downsample without
    # applying a new display transform or converting to full-range RGB.
    raw = subprocess.check_output([
        "ffmpeg", "-v", "error", "-xerror", "-threads", "2", "-noautorotate", "-i", str(out),
        "-map", "0:v:0", "-vf", f"extractplanes=y,scale={shape[2]}:{shape[1]}:flags=area,format=gray16le",
        "-fps_mode", "passthrough", "-f", "rawvideo", "-"
    ])
    z = np.frombuffer(raw, "<u2").reshape(shape)
    issues = []
    for axis, label in ((2, "picture"), (0, "transition")):
        # Even samples bound scratch memory while retaining spatial coverage.
        a = signatures(y[:, ::2, ::2].astype(np.float32), axis)
        b = signatures(z[:, ::2, ::2].astype(np.float32), axis)
        scores = b @ a.T
        best = scores.argmax(axis=1)
        wrong = np.flatnonzero(best != np.arange(len(scores)))
        print(label, len(scores), "minimum score", scores.diagonal().min(),
              "coarse mismatches", len(wrong), "first pairs", list(zip(wrong[:12].tolist(), best[wrong[:12]].tolist())))
        if len(wrong) and (axis != 2 or len(wrong) > 3 or not all(
                confirm_near_match(out, shape, y, int(i), int(best[i])) for i in wrong)):
            issues.append(label)
        del a, b
    compare_audio(np.load(directory/"sound.npy"), sound(out, info))
    require(max(delta) <= 1/90000 + 1e-9 and abs(info["start"]-ref["start"]) <= 1/48000,
            "Timestamp drift")
    require(not issues, f"Unconfirmed frame identities {issues}")
    print("Verified", shape[0], "pictures and", shape[0]-1, "transitions")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("movie", type=Path)
    parser.add_argument("--prepare", type=Path, metavar="RAW_REFERENCE")
    args = parser.parse_args()
    if args.prepare:
        prepare(args.movie, args.directory, args.prepare)
    else:
        compare(args.directory, args.movie)
