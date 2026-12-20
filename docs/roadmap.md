# Roadmap: what is still open

Only unfinished work lives here. When something is done it is deleted from this file, and anything
lasting goes into [`development.md`](development.md), [`release.md`](release.md) or
[`design-system.md`](design-system.md). Integration gates last reviewed 2026-12-20; store status below is the
2026-12-14 record and needs a fresh App Store Connect check before release decisions. **1.2.1 (build 71)** was on sale for iPhone and iPad and, for the first time, as the
native Mac menu-bar app (`MacApp/`): both `READY_FOR_SALE` by 2026-12-08 after the 2026-12-06 submission.
**1.2.2 (build 72)**, commit `9652c63`, was submitted for iOS and the Mac on 2026-12-10 and is `WAITING_FOR_REVIEW`
(auto-release on approval). It adds the interlaced clock-free decode, the joined-cut cancel fix, the PostHog usage
events (iOS only) and, on the Mac, the popover that stays open and the saved path. Review notes for iOS dropped the
1.2.0 and 1.1.17 history to stay under 4000 characters.

---

## Current integration gates

- **BYOA:** iPhone 18 has a registered Encoder device and manager, but a real external agent grant and the `list_presets` candidate → app approval → result round trip remain unverified. The central contract grants only `list_presets`; remote `request_encode` needs a separately reviewed contract and device approval. Mac central authentication is not available. The local Mac MCP conversion path is a separate capability.
- **SDK RC6 verification:** the Xcode project resolves the exact private package version `1.0.0-rc.6` at `fe08c2fc8e790b39c65397a39771f3d3676061f7`. The iOS arm64 simulator app build and full pre-push suite passed (705 tests, 14 skipped, 0 failures). The RC6 build's actual device manager approval and external-agent round trip still need checking.
- **Manager deep link:** `bokki-byoa-encoder://connect` is registered in source and opens only the BYOA settings sheet. Confirm opening it from the installed manager on a new Encoder build before release.
- **Creator clip handoff:** the Encoder-side single-video link is implemented. Verify a CAM-produced link, the user's Photos selection, and an actual saved output on a device. The CAM source patch in `docs/cam-clip-share.patch` is a proposal, not an applied CAM change.
- **iPhone 11 and iPad:** the last report said Pair recording ended while Encoder processes were still running. That report is not a current device observation. Recheck each conversion and save state before updating either installation.

---

## 1. 1.2.1 and the Mac

Build 71 (1.2.1) is commit `35faad4` for iOS and the Mac app. It adds the immediate failure of a backgrounded
cut-short run with its reason and file name (`d7a64f2`), and on the Mac the play buttons (`b2b52e1`) and the
user-chosen output folder (`d794b5e`). The Mac release steps are in `release.md` §9a.

| # | What | Notes |
|---|---|---|
| 1 | **Mac checks by hand** | Checked by the owner on this Mac on 2026-12-10 (debug build `5bd4313`): the menu-bar popover (now stays open until its X or the icon closes it), the open panel, the output folder, the play buttons, and the saved path shown under each converted file. Still open: StoreKit on the Mac. The "Designed for iPad" switch stays off |
| 2 | **Interlaced on the clock-free decode** (`09db900`) | Interlaced sources are now deinterlaced on the clock-free decode instead of falling back to the clocked one. Not in 1.2.1; goes into 1.2.2. Checked on the iPhone 11 Pro on 2026-12-09 at `44b5acc`: clock-free path, 600 frames, no combing (ffmpeg `idet`). The background run passed on the 2026-12-06 build and again on 2026-12-10 at `1a1f046` (`44b5acc` code): a generated 4K 30 fps interlaced MPEG-2, 20 s, sent to the background right after the start, finished on the clock-free path, deinterlaced, 600 frames, 20.000 s, no combing (`idet`), 1 picture lost as before. The joined-cut cancel fix (`7850727`) passed its tests on the same phone the same day. The keep-app-open notice should fire less often |
| 3 | **iPad Split View / Stage Manager** | `UIRequiresFullScreen` stays: the owner's rule is to remove it only after every screen is checked resizable. The removal and the Mac switch are kept as a patch on the work volume (`patches/designed-for-ipad-and-ipad-multitasking.patch`) |
| 4 | **Paid Applications agreement** (owner) | Not re-checked since 2026-11-18: look under Business in App Store Connect |

---

## 2. Real-device checks

Confirmed on the iPhone 18 Pro Max (2026-11-17/18): checked-rows convert and its Star charge, the Store
and Control Center ad rules, the Watch Ad Star, 240 fps, HDR10 kept, Files "Open in" playback, the
volume slider and brightness widgets, and the folder bookmark refresh after a rename.

Confirmed on an iPhone 11 Pro (2026-11-29 to 12-02, generated or bundled files): the MPG, AVI, MKV and Ogg
sound fixes; and, at `9959980`, the clock-free decode of Theora, HuffYUV, VP9, VP8 and a tiny Theora file, all
matching the clocked output, 2.6 to 54 times faster. Interlaced MPEG-2 fell back to the clocked decode as
intended (since `09db900` it is deinterlaced on the clock-free decode; device-checked on 2026-12-09, goes into 1.2.2). At `84e7e92`, files whose sound or picture starts late took the clock-free path and were lined up.
On 2026-12-05, with a Debug build of `6b83a72` plus the writer clean-up: generated VP8/Vorbis WebM with the sound 0.1 s
and 0.5 s late (source 0.108 and 0.508 s, beep minus flash) came out 0.144 and 0.544 s on the clocked decode, so
the late start is kept (it used to be pulled to 0), and 0.111 s on the clock-free decode.
Also on 2026-12-05 (same build, generated files; `6b83a72` app code, measurement-only test code not committed):
the clock-free decode in the app kept every frame of a 4K 60 fps HuffYUV with sound (600/600, 29 s), a 4K 30 fps
VP9/Opus (300/300) and a 1080p VFR VP8 (30, 60 and 12 fps sections, 318 frames, written as 592 frames at 60 fps
with the pictures at the right times in all three sections), and matched the clocked output of a VP8 MKV with a
90° display rotation (240/240, 2.4 to 2.9 times faster). Preview start-up and a retry in the background were
measured the same day (section 3).

On 2026-12-15, the iPhone 11 Pro passed 24 targeted checks on the local 1.2.2 (72) development build.
A generated 1280×720 clip resized to 640×360 retained 30/30 frames at 1001/30000 s per frame.
Portrait 3GP and MOV outputs displayed at 360×640. Merging retained 10-bit BT.2020 HLG, and a
separate landscape/portrait merge retained 29.97 fps and audio. See [integration evidence](encoder-integration.md).

Still to check on a device (simulator and unit tests only so far):

- **Codec paths**
  - an HDR source whose VLC probe fails.
- **Purchases** (needs a sandbox tester in Settings → Developer)
  - a sandbox purchase of each pack; a refund Apple grants removes only the refunded pack's unused Stars (no in-app request). Since build 67 the app also scans `Transaction.all` at launch, so check that a pack refunded while the app was closed is taken back on the next launch (only the replay logic is unit tested);
  - Restore Purchases brings back Unlimited, and a refunded Unlimited turns ads back on.
- **Home**
  - after a batch finishes, its rows still play and swipe away; the last one empties Home;
  - tapping a video the Stars do not cover offers an ad, and the Star from it checks the video;
  - album browser Select mode queues every chosen video in album order;
  - **Merge into One** joins the chosen videos (first clip's size and frame rate, black bars for other
    shapes), converts the result for one Star, and saves it next to the first clip; cancelling mid-merge
    leaves the queue as it was.
- **Cut editor** (free trim, Pro split/delete, join or one card per cut; unit tests and a simulator only)
  - the simulator showed the editor, split, delete/restore with hatching, "Each cut separately" turning one card into two, dragging the end handle, dragging the boundary between two cuts (both cuts change length, snapped to whole frames), zooming to 4x (the playhead stays centred and the timeline pans as you drag it; the old pan slider is gone), the play button beside the frame controls, and stepping one frame at a time (frame counter follows). A preview that skips a deleted cut was seen skipping once; the re-seek freeze after the skip was fixed (`skipLandingSlack`) and not re-watched to the end. Still to see on a device: the preview skipping a deleted cut while it plays, pinch zoom (the simulator can't pinch), a free account's Pro badge opening the store, and that dragging a handle or a boundary no longer jitters (fixed by reading the drag in the global coordinate space; only the simulator's mouse drag was tried);
  - a joined export of a clip with sound: no click at the seams (10 ms dips), audio and video stay in sync;
  - "Each cut separately" on an album video and on a long clip (the copies are made before the cards appear);
  - an edit lasts until its card is removed; the queue itself is not kept across launches, so neither is an edit.
- **Preview**
  - the hardware volume buttons show the same volume widget as the slider;
  - a brightness swipe is undone when the preview closes and when the app goes to the iPhone's Home.

---

## 3. Deferred code work

Each item was found in review and left alone on purpose, because a fix needs a device or a decision.

**Codec and media** (T1)

- **A few pictures missing from some Ogg files.** Generated 10 s Theora files (FFmpeg `testsrc2`) with no
  sound, or with 6 s of Vorbis, were saved with 289 of 300 frames on an iPhone 11 Pro, before and after the
  Ogg demuxer change; the cut-short check let them through. Files with simpler pictures or full-length sound
  kept all 300. On the simulator the silent one was refused as cut short, and so was VP8 in Ogg (about 7 of
  10 s), with and without the change; VP8 in Ogg was not tried on a device. Cause not investigated. On 2026-12-10 the clock-free versus clocked comparison on the bundled 5 s Theora file
  (`testDecodingWithoutTheClockGivesWhatTheClockedDecodeGives`, 30 fps, 150 pictures, simulator, iOS 27.0) lost
  pictures in 2 of 9 runs under heavy load: once the clock-free decode had 149 of 150 (verify failed on it), once
  the clocked decode had 147 of 150 (the clock-free one had 150). So the loss is not tied to one path. The test
  asks for equal frame counts, while the app's own check allows 97% minus 2 pictures. Kept as is on purpose; the
  point where the last pictures go missing (libvlc or the end of the run) is still unknown
- **Colour and rotation of VLC-only files.** When AVFoundation cannot read a file (an MKV, for example) and
  only VLC can, it is treated as SDR 8-bit with rotation 0 (`MediaInspector.swift`, `makeVideoTrackInfo`).
  SwiftVLC's track info has no colour or orientation, so the fix is in the FFmpeg decode bridge: add colour
  primaries, transfer, matrix, bit depth and the display-matrix rotation to its probe result (rebuilding
  the xcframework), then map them in `MediaInspector`. Check the rotation sign against
  `videoRotationMetadataArguments`, and test with real HDR and rotated MKVs on a device.
- **A wasted 4K frame decode during the VLC check.** Fixing it needs a probe-only C function that does not
  decode a frame.
- **AMR sample rate.** The plan raises AMR to 48 kHz (`AudioCodecAlgorithm.swift`,
  `writerCompatibleSampleRate`), but the hardware path re-encodes at the source rate (8 kHz NB, 16 kHz WB;
  `HW_AppleHEVCCodecAlgorithm.swift`, `sizedWriterAudioPlan`), so output validation would expect 48 kHz
  and get 8 kHz. Make them agree; which side changes depends on whether `AVAssetWriter`'s AAC encoder
  takes 8 kHz on a device. Read again on 2026-12-10, nothing changed: the output check already accepts the
  nearest AAC rate (`TaptionVideoEncodingPlan.swift`, 8 kHz is in `TaptionAACWriterSettings.sampleRates`), and the
  catalog sends AMR to the VLC decoder for AAC, PCM and ALAC output, so the Apple path only meets AMR if
  AVFoundation can read it, which is not known. No AMR file could be made here (this FFmpeg has no AMR encoder),
  so it needs an AMR 3GP on a device before any code change.
- **Audio the software paths cannot write** (checked on generated files in the simulator). Three or more
  channels are refused with a message, because the writer settings carry no channel layout; adding one needs
  the channel order of each decoder verified. On the VLC video path ADPCM and DTS stay unsupported (only part
  of the track was written), and WMA and E-AC-3 in AVI produced no samples or no audio. Output verification
  checks that an audio track exists, not how long it is. The Apple reader/writer path has the same missing
  channel layout (`HW_AppleHEVCCodecAlgorithm.swift`) and was not tested with multichannel audio.
- **The clocked VLC decode cannot keep up with some sources that have sound.** Since `612c571` the clock-free
  decode runs first and is not tied to the playback clock, so this now matters only for files that fall back:
  any the clock-free decode fails on (interlaced ones too until `09db900`, which deinterlaces them on it). Re-measured on the iPhone 11 Pro on 2026-12-05 with the
  clocked decode forced: the 4K 60 fps HuffYUV with sound came out 7.0 and 5.7 of 10 s (about 420 and 340 of 600
  frames), a 1080p VFR VP8 with sound 5.3 of 9.9 s, and a 4K 30 fps VP9 with sound 8.0 of 8.6 s once and complete
  once; each short one was refused, none saved. The clocked decode takes pictures at playback speed, so a slow decode loses frames. A conversion whose picture ends more than 0.5 s or 5% early fails
  instead of being saved. A source without sound is then retried at 1x and 0.5x (iPhone 11 Pro, generated
  HuffYUV: 4K 30 fps came out complete at 1x, 4K 60 fps at 0.5x; one run each). A source with sound is not
  retried, because a slowed player stretches the output to about twice the length; a 4K 60 fps one kept 470
  of 600 frames. Fixing it needs the sound decoded apart from the slowed picture (the FFmpeg decode bridge has
  no HuffYUV, VP9 or AV1 decoder). A source that always comes
  out short costs the extra runs before it fails. At 0.25x a silent 4K 30 fps file lost its last 10 frames,
  inside the margin; the cause was not looked into. Not caught: frames lost and made up by repeated copies,
  and, in a source with sound that AVFoundation cannot read (MKV, WebM), a decode that stops showing new
  pictures altogether. A source that holds still can come out one frame short. By code reading, a requested
  frame rate below the source's is not decimated on this path, and one above it comes out short.
- **A silent source whose subtitles outlast the picture is refused** (reproduced in the simulator,
  2026-11-29: generated 64x48 HuffYUV MKV, 3 s of picture, subtitles to 5 s). Where AVFoundation cannot read
  the video track and there is no sound, the file's duration stands for the picture's, so a conversion that
  wrote all 30 frames failed with "Only 3.0 of 5.0 seconds". Do not simply apply the last-new-picture rule
  used for sources with sound: two earlier attempts of the same run stopped at 6 frames, and by that rule
  they would likely have been saved cut short. A fix needs the video track's own length (the `DURATION` tag
  of a Matroska track, where present). In the same run the test reported a "couldn't be removed" file error
  although the app log showed the cut-short error; cause and what the screen shows were not checked.
- **A silent MPEG program stream can fail to convert** (simulator, generated file). Played at real time, 7 of 9
  runs kept every frame; the other two ended at 8.5 s and 9.2 s of 10 and were refused as cut short, on a busy
  Mac, and a further run was saved with 240 of 250 frames, inside the margin. At 4x most of the picture was
  lost. On an iPhone 11 Pro three runs kept all 250.
- **Sound that starts later than the picture by under 0.06 s is not moved** (2026-12-02). Both VLC decodes now
  place late sound after its gap: the clock-free one by the first picture's time stamp, the clocked one by
  libvlc's playback position, read once it has passed 1 s. Generated WebM files with the sound 0.1 s and
  0.5 s late, and an MP3-in-AVI in sync, all came out within 0.025 s of the source on both decodes
  (simulator). Smaller gaps are ignored because an MP3 decoder dates its first output 52 ms late though the
  sound is not; telling the two apart would need the codec's decoder delay. The clocked change is not yet
  checked on a device in this form (an earlier form, timed from the first picture shown, was).
- **The clocked decode is one frame early on a device** (iPhone 11 Pro, 2026-12-05). Both late-sound WebM files
  came out with the sound 0.036 s later than in the source, and with 179 of 180 pictures, while the clock-free
  output kept all 180 and the source's offset; the decode comparison test reports this as a picture difference.
  Probably the first picture is lost. The simulator showed 0.002 s at `d7e4dca`. Not looked into.
- **The clock-free decode refuses a source whose sound outlasts the picture** (iPhone 11 Pro, 2026-12-05). A 6 s
  picture with sound to 6.5 s failed "Only 179 of about 195 frames were covered" and was converted at the clock
  instead: correct, but at playback speed. 0.1 s of extra sound passed.
- **MP3 in AVI on the FFmpeg path came out 0.033 s late** (iPhone 11 Pro, 2026-12-05, generated MPEG-4 Visual + MP3,
  in sync in the source). The MP3 decoder's start delay is the likely cause; not looked into.
- **Clock-free decode is not always faster.** On the iPhone 11 Pro (2026-12-05) a 4K 30 fps VP9 with sound took
  13 to 15 s clock-free against 11 s on the clocked decode, in the one run where the clocked decode kept up. It
  kept every frame, so this is speed only. A crash inside libvlc still cannot be caught by the fallback.
- **Rotation of a VLC-only file is lost** on both decodes, confirmed on the iPhone 11 Pro (2026-12-05): a VP8 MKV
  with a 90° display matrix came out 1280x720 landscape with no rotation. See "Colour and rotation of VLC-only
  files" above.
- **The clock-free decode dropped the last frame once** (simulator, 2026-12-02, one run of nine on the
  sound-0.5-s-late sample: 153 of 154 frames). Not reproduced; watch for it.
- **Interlaced MPEG-2 first-picture loss now retries at the playback clock** (simulator, 2026-12-20).
  The stream output reported one lost deinterlaced picture only at end-of-stream and produced 45 frames against
  the clocked output's 46. The decoder now rejects that fast result and retries the whole file at the clock;
  the focused comparison got 46/46 frames, equal picture duration and a zero picture difference. Interlaced
  files without a reported loss keep the fast path. Recheck a long interlaced source on a device in background.
- **A clocked conversion fails when the app goes to the background** (iPhone 11 Pro, 2026-12-05, generated
  20 s 4K interlaced MPEG-2 with no sound, started through the debug launch options, then Settings brought to the
  front). iOS did not stop it: the plain background task expired after about 27 s (logged, ignored because the
  continued-processing task was held), the continued-processing task was not expired and the conversion ran to its
  end. But the clocked decode is throttled in the background: the 1x run came out 16.7 of 20 s, the 0.5x retry 11.6
  of 20 s, and the job failed as cut short after 1 min 43 s. The same file in the foreground converted at 1x with
  all 600 frames in 21.6 s. Only sources that fall back to the clocked decode are affected (interlaced ones too until
  `09db900`; after it, on 2026-12-06 the same 20 s 4K file converted in the background on the clock-free decode, all
  600 pictures, 2 min, the first picture put in front so the run may be one frame late, as the clocked decode is). Owner's choice (2026-12-06): tell the user, only for these. Since `0a2b9e3` the
  continued-processing task's subtitle asks the user to return to the app while such a conversion runs, and a
  cut-short failure after time in the background says to keep the app open (seen on the iPhone 11 Pro; the
  subtitle itself as iOS shows it was not seen). The conversion itself still fails in the background.
- **A longer sound in an AVI**: the length now follows the sound. The VLC path's picture track ends about a
  second before the sound does, and the player holds the last picture.
- **An overstated AVI sound length is believed too easily** (2026-11-30 review; `3895d8b` now checks only the
  primary audio stream and excludes the `hdrl` list bytes, but video payload bytes are still included without
  scanning the whole file).
- **PCM and ALAC audio in MOV.** The catalog lists them as implemented, but the hardware HEVC path takes the
  sized writer only for AAC and otherwise falls back to `AVAssetExportSession`, which gets no PCM/ALAC
  settings. Output validation does not look at the audio codec. Confirm on a device what comes out, then
  either give the sized writer an LPCM / Apple Lossless input or mark the pair not implemented on the
  hardware path. A codec check should only warn at first: a false positive would delete valid outputs.
- **Storage-space estimate: not off in the cases measured** (iPhone 11 Pro, 2026-12-05, the app's default output
  selection; the plan's estimate and the Home screen's are the same number). Against the real output: H.264 4K 60
  fps -2%, a real 1080x1920 H.264 camera clip +1%, VP9 4K +2%, HuffYUV 4K +2%, VP8 MKV +3%, the VFR VP8 +11% (the
  estimate counts the nominal 60 fps). Only the first is an underestimate. Real-camera HEVC and HDR sources were
  not tried.

**Preview and save** (T2)

- **Preview start-up** measured on the iPhone 11 Pro (2026-12-05, debug launch option that opens a file and its
  preview, two runs each; all four went through the VLC player). From the preview opening to the first video
  output: H.264 4K 60 fps 0.75 and 0.56 s, VP8 MKV 0.51 and 0.53 s, a real 1080x1920 H.264 clip 0.52 s, 4K
  interlaced MPEG-2 0.46 s. A steady 0.33 to 0.34 s of it sits between the audio session being activated and the
  media being configured, the first place to look if it should be faster.
- **Open Saved Folder** opens the Files app through the undocumented `shareddocuments:` scheme (a `file:` URL
  of a folder was refused on the iPhone 11 Pro). Confirmed there once for a folder inside the app's
  Documents. In the simulator, opening it while the Files app was not running could show the last viewed
  place instead. Folders from other file providers were not tried.
- **Pending-save cards in Korean: partly seen on screen.** Their status and detail lines were localized on
  2026-11-29 after English text showed on the iPhone 11 Pro. The same day a simulator (iOS 27, 402×874 pt)
  showed a restored card and the bottom panel in Korean, both waiting to save and, with
  `requiresRewardedAd` edited by hand in `pending-saves.json`, waiting for an ad. Not seen: the detail
  lines, the saving state, the Live Activity and a real device.

**Code health**

- `.swiftlint.yml` (layer-1 `only_rules`) and `.swiftformat` are checked in (`development.md` §8), and
  `HomeViewModel.swift` is down to ~910 lines across 19 extensions (below the 1,200-line warning threshold);
  running SwiftLint in CI/pre-push waits on installing `swiftlint` on the runner.

---

## 4. Release and CI tooling

- **Open-source distribution gate cannot pass from a command line** (`release.md` §10): `libvlc-ios-contrib-manifest.tsv`
  now pins upstream URLs for all 56 contrib archives (55 auto-fetchable with `--fetch-missing-contribs`, plus
  `fluidlite`'s pinned Git commit), leaving the App Thinning Size Report (must be generated from Xcode Organizer)
  as the CLI blocker.
- **CI depends on one Mac** and its runner. Moving to hosted `macos-26` has to wait for a hosted image with
  Xcode 27, or the runner has to move to a dedicated machine (`development.md` §7).

---

## 5. App Store assets

None of this blocks a submission. The 1.1.17 iPhone and iPad sets were redone in the new design for all 18
locales. Screenshots cannot be changed while a version is in review.

- iPad **landscape** screenshots were not captured; the iPad sets hold six portrait images only.
- **iPhone Duo set.** Redone in the new design for 1.1.17, still en-US and ko only, with two images of the
  list screen (2007x2853 and 1398x2034). Still open: the cut editor, and the owner's 2026-11-23 decision to
  cover **all 18 locales**. Not possible while a version is in review.
- Header and search-result creative exists for five locales (en-US, ko, zh-Hans, zh-Hant, ja); the other
  thirteen fall back to en-US.
- Only a few of the composed locales were checked by eye. Walk through ar-SA, hi and th in particular
  (right-to-left layout and complex scripts), and the longest German and Russian captions.
- The capture pipeline is still manual, though `--taption-seed-queue` (and `--taption-seed-queue=<paths>`)
  now loads fixture clips and hides ad slots and launch prompts alongside `--taption-fake-store` and
  `--taption-debug-pro` (`2336e65`).
