# iPhone 11 Pro ProRes RAW validation, 2026-12-28

Device XCTest used the live mixed RAW to HEVC route on iPhone 11 Pro,
iOS 27.2.1, debug QA build, 2 Mbps target, original 4112 × 2176 at 25 fps.
The [Filmplusgear camera original](https://samples.ffmpeg.org/ffmpeg-bugs/trac/ticket7887/Filmplusgear-ProRes-RAW-testfiles-6.mov)
is 7.12 seconds, 178 frames, four channels of 24-bit PCM at 48 kHz.
SHA-256 `1e82a5c3827ea6a938c98a5845c1637f08389afe74b8e5c770f207265c4378c7`.

## Continuous load with repeated content

After routing 24-bit PCM through AVAssetReader, before thermal pacing and
the AAC layout change, the first 26 original frames and 49,920 PCM sample
frames were indexed 288 times in a single input MOV. This tests sustained
processing and mux timing. It cannot detect a swap of identical cycles or
establish behavior on a continuous long recording with changing scenes.

- One 299.52 s MOV completed in 5,387.824 s. Decoded all 7,488 HEVC frames
  without automatic cropping. Each matched the expected position within the
  cycle by normalized correlation of temporally centered 128 × 68 luminance
  thumbnails. All presentation timestamps matched the 40 ms grid.
- All 14,376,960 four-channel PCM sample frames matched exactly. The active
  fourth channel had zero cross-correlation lag in all 288 windows.
- iOS thermal state changed from nominal to fair at 61 s and serious at
  211 s, staying serious through completion. No Celsius measurement.
- At approximately 2 s intervals the app physical footprint peaked at
  248.55 MiB and fell to 60.11 MiB at test end. Task peak RSS was 291.77 MiB.
- Output SHA-256 `85bfc2540d67e291d94ef22e2678bd577ef680e2d23ac47ea8c84d89dd6bddfd`.

## Follow-up device run with pacing and AAC layout correction

The original MPEG 4.0 A layout failed AVAssetWriter validation twice.
AAC 4.0 passed. The RAW path now reads the camera's single 24-bit PCM
track with AVAssetReader, preserving PCM in MOV or encoding AAC in MP4.
For oversized software HEVC, the writer waits 250 ms per frame in serious
thermal state and 1 s in critical state while retaining its queue slot.

- The complete unmodified 7.12 s input produced 178 frames for both MOV and
  MP4, with exact 25 fps timestamps. The initial 128 × 68 similarity check
  chose other positions for 16 frames. At 514 × 272, the two output luma
  sequences were identical with no duplicate neighbors. Horizontal gradients
  matched all 178 positions and all 177 successive frame differences matched
  their corresponding source transitions. This is content comparison, not
  embedded frame numbering.
- Decoded audio was 341,760 sample frames per channel for both. PCM matched
  exactly. AAC active-channel correlation was 0.999895 at zero lag after
  priming and padding were accounted for.
- A 22.88 s repeat test completed in 486 s. All 572 frames matched, timestamps
  were exact and 1,098,240 PCM sample frames matched per channel. Thermal
  state stayed serious throughout this run. Peak footprint was 218.64 MiB,
  ending at 36.64 MiB. Pacing has not demonstrated thermal recovery.
- The 299.52 s test was not repeated on the final revision. A continuous
  long camera take with audio is still needed.

## Mac and simulator regression checks

The isolated macOS settings-check app converted the 178-frame camera
original to HEVC MOV and MP4. Both contained 4112 × 2176 at 25 fps and
four-channel AAC, with 341,760 decoded samples per channel and zero
active-channel lag. The 514 × 272 luma sequences matched each other.
All horizontal-gradient positions and successive frame transitions matched
the source. The earlier thumbnail-only comparison was inconclusive.

The simulator initially exposed a separate interlaced MPEG-2 defect.
The fixture has 45 picture start codes. Automatic deinterlacing produced
46 or 47 frames. A 46-frame Mac result showed picture zero twice.
Forcing YADIF gave 45 frames but repeated the second and lost the last.
Selecting single-rate blend for an interlaced first picture produced
positions 0 through 44 on six Mac runs. Both simulator paths gave 45
frames at 1.502 s. The full simulator run recorded 734 tests, 13 skips
and zero failures. The final Mac settings check passed along with 14
numbered conversions each at 24000/1001, 30000/1001 and 60000/1001 fps.

## Final device pass and sample integrity

The first Mac working copy differed from the downloaded original in two
1 MiB blocks. Its results are excluded. The public server range at the
first mismatch agreed with the download. The iPhone bundle input matched
the download. The final Mac MOV and MP4 runs used hard links to that
original. The final Mac correlation on channel four was 0.999764 at zero
lag. FFmpeg RAW and Apple RAW rendering differed, so both the original and
output were decoded with AVAssetReader for the final content comparison.
All 178 green-channel thumbnails and 177 consecutive differences matched
their expected positions. The two output luma sequences were identical.

The iPhone software fallback uses Accelerate for UV separation. The final
writer waits 250 ms per frame in serious state. After 60 s at that level,
or immediately in critical state, it allows up to 45 s for cooling,
checking for recovery and cancellation. The real device converted both
178-frame originals and all 572 frames in the 22.88 s repeat. PCM matched
exactly and AAC lag was zero. The repeat took 478.8 s versus 645.9 s with
the discarded gradual delay and 486.1 s with the previous fixed delay.
Thermal starting conditions differed. Serious state persisted throughout
the final repeat. Peak physical footprint was 220.47 MiB and fell to
37.14 MiB. No sustained cooling benefit has been demonstrated.
The final simulator suite again had 734 tests, 13 skips, zero failures.

## Thread-count comparison after the audio timeline fixes

Both runs started at nominal and used the same 22.88 s input (22 copies
of the first 26 frames), HEVC at 4112 × 2176 and 4-channel 24-bit PCM.
Only the isolated QA build changed the Kvazaar worker count.

| Workers | Encode time | First fair | First serious | Peak physical footprint | End footprint |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 271.384 s | 61 s | 231 s | 210.66 MiB | 35.27 MiB |
| 2 | 185.897 s | 87 s | Not reached | 222.94 MiB | 34.81 MiB |

Keep two workers. The single-worker run saved 12.28 MiB at peak but
took 46% longer. Each configuration ran once. A nominal starting state
does not establish identical physical temperatures or long-run stability.
Both exports passed the frame identity, track timing and PCM checks
(572 pictures, 1,098,240 audio sample frames each).

Run the following from the repository root with FFmpeg, ffprobe, Python
and NumPy. Use the single-cycle reference, not the repeated input, and
set the last argument to the expected number of cycles (288 for 299.52 s).

```sh
python3 scripts/check-raw-repeat.py short28.mov output.mov 22
```

## Final two-worker sustained run after timeline fixes

The iPhone 11 Pro encoded the 288-cycle fixture in 6,391.443 s with
the current two-worker encoder. The HEVC MOV retained 4112 × 2176,
25 fps and 299.52 s. The script above verified all 7,488 decoded frame
positions within their cycles, a continuous presentation timeline and
14,376,960 exact four-channel PCM sample frames at 48 kHz. This was
a repeat stress test, not a continuous five-minute camera take or an
AAC test. Output SHA-256:
`321488724afb33dc7cfad2691251b0eeb42ab3662c40845854a43c838aa06274`.

The first thermal reading was fair. At 63 s it became serious and
remained serious through completion. No critical reading was observed.
Peak physical footprint was 240.69 MiB. The initial and final minute
medians during encoding were 207.00 and 230.74 MiB. The end reading
was 58.39 MiB. Peak RSS was 294.66 MiB. The cooling waits did not
restore fair state on this run. Different initial heat and code
versions prevent attributing the longer runtime to pacing alone.

## Cooling on iPhone 11 Pro, 2026-12-30

At 4112 × 2176 this phone can create a VideoToolbox HEVC session but
cannot prepare it for encoding. The direct NV12 ProRes RAW bridge then
uses the two-worker software encoder. The control ran at full speed
through the fair state. In the control run the phone reached serious
during the second PCM export, before the second AAC export started.

An experiment added up to 400 ms per picture at fair and 250–800 ms at
serious, proportional to the previous compression time. It took 625.712 s
versus 298.712 s for the control. The first MP4 recovered to fair just
before completion, but the second ended at serious. Both series began
at nominal. The experimental run followed a long camera session and
reached fair after 23 s versus about 69 s in the control. These are
different initial conditions. The results do not demonstrate a sustained
thermal benefit, so the additional delays were removed.

| Series | Output | Time (s) | Peak footprint (MiB) | Thermal states |
| --- | --- | ---: | ---: | --- |
| Control 1 | MOV PCM | 50.068 | 218.42 | nominal |
| Control 1 | MP4 AAC | 56.896 | 210.52 | nominal → fair |
| Control 2 | MOV PCM | 54.402 | 213.06 | fair → serious |
| Control 2 | MP4 AAC | 137.346 | 211.16 | serious |
| Experiment 1 | MOV PCM | 81.204 | 217.39 | nominal → fair → serious |
| Experiment 1 | MP4 AAC | 224.951 | 217.80 | serious → fair |
| Experiment 2 | MOV PCM | 92.665 | 219.83 | fair → serious |
| Experiment 2 | MP4 AAC | 226.892 | 215.47 | serious |

All eight exports passed the checks below. Corresponding audio and video
packet payloads, times and durations matched the control in both containers.
The XCTest result labels were `phone-heatbase`, `phone-heatwarm`,
`phone-heatafter` and `phone-heatsecond`.

The revised implementation keeps the original 250 ms pacing at serious.
Critical state or 60 s of sustained high heat triggers up to 45 s of
recovery. The writer waits for cancellation or the next thermal check
instead of waking every 50 ms. A 45 s recovery now schedules at most
90 timed waits instead of 900. The decoder waits for the queue slot or
cancellation without polling in this path. These are software wait counts,
not measurements of power or temperature.

### Final wait implementation

The dedicated iPhone 11 Pro QA host 1.2.3 (74) ran `phone-waitone`
and `phone-waittwo`. The first invocation passed six tests including
the two camera exports, encoder selection, chroma stride, cooling policy
and thermal status. The second passed three including the repeated
exports and thermal status. The phone cooled between pairs and returned
to nominal before the second pair. This differs from the warm restart
in the control, so timings cannot establish a speedup.

| Pair | Output | Time (s) | Peak footprint (MiB) | Thermal states |
| --- | --- | ---: | ---: | --- |
| 1 | MOV PCM | 48.716 | 217.92 | nominal |
| 1 | MP4 AAC | 75.157 | 213.80 | nominal → fair at 1 s → serious at 51 s |
| 2 | MOV PCM | 57.581 | 212.03 | nominal → fair at 37 s |
| 2 | MP4 AAC | 131.843 | 210.64 | fair → serious at 5 s |

The four exports took 313.297 s in total, excluding the pause between
pairs. Both pairs ended at serious, with no critical sample. The first
pair ended at 16:20:11 KST and the phone was nominal on the next check
at 16:23:05. Reduced polling has not resolved sustained thermal pressure.

All four outputs matched the corresponding control stream hashes for
packet payloads and timing. The independent decode found 712/712 expected
picture positions across the four copies, 708/708 transitions and zero
presentation timestamp error. Four-channel PCM matched exactly. AAC
lag was zero samples on all four channels and in all seven windows of
channel four. These checks measure alignment relative to the camera file.

### Comparison method

Use the unmodified 7.12 s camera original above, the same phone, 25 fps,
original dimensions and 2 Mbps HEVC. Start each series at nominal. Run
MOV with PCM followed by MP4 with AAC, then repeat the pair in a second
XCTest invocation. Sum conversion times only. The intervals between
invocations allow some cooling. iOS reports thermal states, not degrees
or power. The state transitions and physical footprint peaks are sampled.
This short sequence cannot establish behavior over an uninterrupted
long camera recording.

After recovering the XCTest attachments, run from the repository root
with NumPy and a build of FFmpeg that decodes ProRes RAW.

```sh
python3 scripts/check-raw-camera.py footage.mov first.mov first.mp4 second.mov second.mp4
```

The verifier compares all 178 pictures and 177 adjacent changes per output
against the original at 514 × 272, checks the 40 ms presentation grid and
packet continuity, and requires 341,760 samples per channel. It compares
PCM exactly and checks AAC correlation for zero lag on each channel and
in seven windows on the strongest channel.

## RAW HQ camera reference

On December 30 the dedicated iOS control and candidate builds (1.2.3,
74) both passed signing verification. Both read camera stereo AAC on the
asset timeline, retain the display matrix for the full-size software
route and preserve variable frame times when no frame decimation is
requested. The candidate adds arm64 block cost kernels to the existing
8-bit encoder. SAD, SSD and 8×8 SATD matched the pinned scalar source
in 4,096 cases each. Mac kernel timings depend on block size and compiler
specialization. They cannot establish a change in device temperature.

[MotionCam Scene 02](https://f005.backblazeb2.com/file/MotionCam-Public/2025/ProResRAW_vs_MotionCamRAW/ProResRAW_vs_MotionCamRAW.html)
is the iPhone 17 Pro camera original `02_A001_09221300_C085.mov` (8,222,024,526
bytes). The source has 945 pictures at 4224×3024 with a 180° display matrix.
941 intervals measure 20/600 s and four measure 21/600 s (zero-based
indices 116, 350, 585 and 818). The macOS bridge decoded all frames and
their timestamps matched the source packet table. The video lasts
31.506667 s. The two 48 kHz AAC channels each contain 1,510,320 presented
samples (31.465 s). The original audio therefore ends 41.667 ms before
the picture. This continuous take does not cover a multi-minute recording.

FFmpeg 9.0.2 on the Mac rejected Bayer pattern 3. Use the macOS slice
of the bundled bridge for reference luma and ffprobe for original
packet times. The two platforms share RAW decode logic. This compares
temporal identity and does not validate demosaicing or color accuracy.
The analysis tools caught an injected duplicate at position 12 in a
36-picture excerpt and an injected 480-sample delay in all 62 audio
windows. These are controls, separate from the device test.

For a new reference, build the utility within the assigned build slot
under the common lock. Keep all inputs and results on the mounted test
volume. Run the preparation once, then compare the phone output.

```sh
bridge=Vendor/FFmpegLGPLDecodeBridge
xcrun --sdk macosx clang -O3 -arch arm64 -mmacosx-version-min=15.0 \
  "$bridge/Tests/RawReference.c" \
  "$bridge/TaptionFFmpegDecodeBridge.xcframework/macos-arm64/libTaptionFFmpegDecodeBridge.a" \
  -o "$work/reference"
python3 scripts/check-raw-hq.py "$work/ref" "$source" --prepare "$work/reference"
python3 scripts/check-raw-hq.py "$work/ref" "$output"
```

## iPhone 11 Pro RAW HQ comparison

After the owner resumed tests, the dedicated 1.2.3 (74) XCTest host
converted the same 8,222,024,526-byte file twice on the physical iPhone
11 Pro between December 30 and 31, 2026 (KST). Both runs used HEVC at a
requested 20 Mbps, 4224×3024, an MP4 container, two software workers,
the same pacing, camera timing and 180° display transform. The input
was one continuous 31.507 s camera recording. Elapsed time below measures
transcoding and excludes transfer, app installation and export of evidence.

| Measurement | Control `phone-rawA` | Corrected `phone-rawC` |
| --- | ---: | ---: |
| Elapsed seconds | 1084.850 | 951.256 |
| Process CPU seconds | 1251.338 | 1067.041 |
| First fair / serious, seconds | 45 / 115 | 39 / 89 |
| Estimated time serious, seconds | 969.850 | 862.256 |
| Critical observations | 0 | 0 |
| Peak sampled physical footprint, MiB | 303.55 | 299.78 |
| End physical footprint, MiB | 40.03 | 39.35 |
| Process peak RSS, MiB | 374.59 | 396.73 |
| Audio offset, samples at 48 kHz | −2112 | 0 |

The iOS thermal category and task memory were sampled every two seconds.
Both started nominal and finished serious. The corrected build took
12.3% less elapsed time and used 14.7% less process CPU time. Time in
serious fell by about 108 seconds, but serious started sooner and peak RSS
rose. No temperature in degrees or device energy measurement is available.
Each build ran once. A nominal category does not establish equal starting
temperatures. The final build combines arm64 cost kernels with AAC
passthrough, so individual effects cannot be isolated from this pair.

The control reproduced a 44 ms lead throughout both channels despite
matching track start and duration. Removing the decode and re-encode
step for a single mono or stereo AAC camera track preserved the source
trim. The corrected output omitted two pre-roll packets outside the
presentation window. All remaining 1,475 packets matched source data,
timestamps and durations. Both channels matched all 1,510,320 presented
samples exactly and all 62 correlation windows measured zero lag.
The existing 41.667 ms difference between video and audio end times
comes from the source.

The two HEVC streams were byte-identical. All 945 frame timestamps
matched the source exactly and the final sample ended one 90 kHz tick
later. Both exports matched 944 transitions. The sparse spatial comparison
initially preferred picture 940 for zero-based index 941. Rechecking
every 8×8 luma block in that neighborhood matched 941 and both adjacent
transitions. The script rejects unresolved matches or an audio shift.
The control fails this audit and the corrected output passes.

### Daytime thermal retest on 2026-12-31

The same iPhone 11 Pro ran the signed QA host 1.2.3 (74) twice. Both
builds used the AAC fix and the arm64 cost kernels. Both converted the
same 8,222,024,526-byte camera take at 4224×3024 to 20 Mb/s HEVC. The
source contains 31.507 seconds of video. Long processing time here does
not establish behavior on a multi-minute recording.

| Measurement | Audio fix (`phone-dayBase`) | Paced (`phone-dayOpt`) |
| --- | ---: | ---: |
| First fair (s) | 49 | 101 |
| First serious (s) | 115 | 315 |
| Estimated time serious (s) | 787.3 | 664.6 |
| Critical observations | 0 | 0 |
| CPU time by 115 s (s) | 286.110 | 202.965 |
| Total process CPU time (s) | 1072.603 | 974.691 |
| Conversion elapsed (s) | 902.302 | 1129.605 |
| Peak sampled physical footprint (MiB) | 302.91 | 277.75 |
| Process peak RSS (MiB) | 377.53 | 360.09 |
| End physical footprint (MiB) | 40.56 | 38.55 |

The original writer ran the two-worker software encoder at full speed
until serious pressure, overlapping the next RAW decode. In the first
115 s it consumed about 2.49 CPU seconds per second. The revised writer
spaces picture starts on its single queue slot using monotonic time.
It counts elapsed work and backpressure toward the interval. The
additional wait is capped at 150 ms at nominal and 650 ms at fair or
serious. The existing serious minimum and sustained recovery still
apply. Only the software HEVC fallback uses this clock. The writer also
releases pictures that cannot be used for duration padding. The Annex B
parser searches for start codes with memchr and slices the payload.

The revised run used 1.76 CPU seconds per second over the first 115 s.
It recovered from serious to fair at 605 s, returned to serious at
755 s and finished serious. Time spent serious fell 15.6%, at the
cost of 25.2% longer elapsed time. All states are sampled at roughly
two-second intervals. Both started nominal. The initial preflight for
the revised build was serious before any conversion, so the phone
cooled for about 15 minutes before the second preflight and export.
The same baseline reached serious at 89 s overnight and 115 s here.
Initial thermal headroom and other activity can vary within the same
reported category. These runs cannot isolate a single cause of the
overnight difference or measure battery energy or degrees.

Both output files passed `scripts/check-raw-hq.py`. All 945 pictures
and 944 transitions matched, including the full-grid check at index
941. Video PTS matched and the final duration retained the one-tick
rounding difference. The two exports had identical HEVC packets,
timestamps and durations. Ordered comparison after the two source
preroll packets matched all 1,475 AAC packets including PTS, DTS and
duration. The first two retained packets have equal payload hashes,
so a hash-to-index lookup alone is ambiguous. Each stereo channel
matched all 1,510,320 presented samples, with zero lag in 62 windows.
