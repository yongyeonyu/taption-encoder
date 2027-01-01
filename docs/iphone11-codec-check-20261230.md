# iPhone 11 Pro codec checks, 2026-12-30 KST

The [per-output results](iphone11-codec-check-20261230.csv) cover all 63 named
input codecs in `TaptionVideoCodec`, excluding `unknown`. The isolated Debug host
used 1.2.3 (74), BYOA Swift SDK 1.0.1 and the working changes on `8c8e609`.
The host registered no customer URL schemes. The installed app and the older
test host's pending save were left in place. No iPad run took place.

## Frame and timing checks

The device called the live mixed transcoding registry with a known source codec
and a 2 Mbps HEVC target. The 66 fixtures include two VP8 containers, two PNG
containers and a PNG clip with audio. Each produced MP4 and MOV. The registry
reported four hardware routes and 128 software routes. The test supplied the
codec directly, so this does not cover file discovery for every format.

After export from XCTest, all 132 outputs decoded as HEVC. All 6,168 pictures
matched in order, with strictly increasing presentation times. Checks used
picture numbers on 126 outputs, the generated number sequence for two JPEG XL
outputs and luminance patterns for four Sorenson Video 3 and VC-1 outputs.
The 126 outputs with complete source timing differed by at most 0.667 ms
relative to the first picture. The other six used fixture rates because of
missing source timestamps (MPEG-1 and MPEG-2 AVI at 30 fps, VC-1 at 25 fps).
The largest difference from those rates was 0.00033 ms.

- Theora and VP8 in Ogg retained 360 of 360 pictures in each container.
  MPEG-1 and every PNG variant retained 32 of 32. Both PNG audio outputs
  matched the source's 102,400 decoded PCM bytes.
- Hardware-only AV1 decoding returned AVFoundation -11838 on this phone.
  That test now checks decoder availability before running. Software AV1
  passed both containers. Forced hardware still needs a capable device.
- Synthetic checks covered 29.97 fps resize and sync, rotated Matroska
  pictures (maximum mean luma difference 5.76), subtitle overhang, interlaced
  video, HDR tags, merge timing and repeated temporary-file cleanup.
  These checks cannot establish HDR colour fidelity.

## Camera and audio

An early lossless-audio check blocked RAW with PCM before the camera bridge
could run. The registry now passes that combination to the bridge. Two clips
with track offsets also ran through the registry. The [camera original](prores-raw-iphone11-20261228.md)
is 7.12 seconds at 4112 × 2176 and 25 fps. Both exports retained all 178
pictures and all 177 transitions, with zero measured PTS error. The silent
camera clip also retained 25 of 25 pictures in each container.

| Original-size HEVC | Elapsed | Sampled peak physical footprint | Thermal state |
| --- | ---: | ---: | --- |
| MOV, PCM | 49.69 s | 212.92 MiB | fair → fair |
| MP4, AAC | 129.94 s | 217.67 MiB | fair → serious |

Both outputs decoded to 341,760 samples per channel at 48 kHz. PCM matched
exactly. Cross-correlation peaked at zero sample lag on all four AAC channels.
This is a short camera sample. The earlier repeated-clip stress run does not
establish uninterrupted long-recording behaviour on this revision.

The Apple writer now recognizes the explicit six-channel bitmap `0x3f`.
The synthetic 5.1 AAC output retained 48 kHz and channel peaks at 310, 480,
620, 70, 830 and 960 Hz in order. Unknown layouts still fail validation.
For AMR the 60 ms startup decision uses the playback clock's millisecond
precision while silence length uses the original timestamp. AMR-NB to AAC
and AMR-WB to AAC, PCM and ALAC passed on device.

## Preview and test records

The original 10-bit HLG Dolby Vision `hev1` sample produced no native
AVPlayer picture. In the app's queue preview, the native timeout switched
to VLC after about 8.4 seconds. The log confirmed an active video output.
A separate VLC snapshot passed the visibility checks. Native support for
that original remains limited. A copy remuxed to `hvc1` without re-encoding
played natively. Its black lead-in exposed a first-frame-only test error.
The revised test requires one picture to meet both original visibility
thresholds within the same 20 seconds.

Evidence is under `EncoderFix28/CoreAll30` on TaptionEncoderWork2.

| XCTest result | Outcome |
| --- | --- |
| `phone-finalraw` | 4 passed before the AMR-only audio adjustment |
| `phone-latest` | 54 passed, 1 failed on the black lead-in, 1 hardware AV1 skip |
| `phone-hdr4` | 3 passed after correcting the preview test |
| `phone-route5` | 4 passed including the app's automatic player switch, last thermal state serious |
| `../dev30Full5` | Simulator, 735 passed, 14 skipped, 0 failed. The optional Dolby Vision fixture test was skipped here. |

The retests overlap and must not be added to the original suite count.
The four maximum-type renders used a 375 × 812 offscreen host on the phone
with a loaded queue and output settings in light and dark modes. They show
the conversion button inside the queue viewport. They do not verify spoken
VoiceOver labels, iPad layout or touch input. Creator and BYOA tests used
local fixtures and app metadata. Live approval and camera handoff remain open.
