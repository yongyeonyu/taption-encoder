# Roadmap: what is still open

Only unfinished work lives here. When something is done it is deleted from this file, and anything
lasting goes into [`development.md`](development.md), [`release.md`](release.md) or
[`design-system.md`](design-system.md). Last reviewed 2026-12-08. **1.2.1 (build 71)** is on sale for iPhone and iPad and, for the first time, as the
native Mac menu-bar app (`MacApp/`): both `READY_FOR_SALE` by 2026-12-08 after the 2026-12-06 submission.
**1.2.2 (build 72)**, commit `9652c63`, was submitted for iOS and the Mac on 2026-12-10 and is `WAITING_FOR_REVIEW`
(auto-release on approval). It adds the interlaced clock-free decode, the joined-cut cancel fix, the PostHog usage
events (iOS only) and, on the Mac, the popover that stays open and the saved path. Review notes for iOS dropped the
1.2.0 and 1.1.17 history to stay under 4000 characters.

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

Still to check on a device (simulator and unit tests only so far):

- **Codec paths**
  - converting a 29.97 fps source while changing resolution (the iPhone camera cannot record one);
  - a portrait 3GP with rotation and an HDR source whose VLC probe fails.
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
- **The VLC path's retry loop has no test** (self-review of `636c6e1`, 2026-11-29, no blocker found).
  `transcodeRetrying` in `SW_AV1HEVCCodecAlgorithm.swift` decides what is run again after a failed
  clock-free decode, no frames or a cut-short result; only the rate list and the error check it uses are tested. A test needs the single-run
  conversion to be injectable.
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
- **A second sound track can reject a good AVI conversion** (self-review of `6720661`, 2026-11-30, found by
  reading, not reproduced). `durationIncludingAudio` takes the longest audio stream of the header, while a
  conversion keeps one. With another stream more than the output check's tolerance longer than both the
  picture and the kept one, the expected length would exceed the output's.
- **An overstated AVI sound length is believed too easily** (same review, by reading). The claimed sound is
  only checked against the size of the whole file, picture included, so a header that overstates it in a file
  with video would raise the expected length and could reject a conversion that worked before. The unit
  test's truncated case has no picture data.
- **PCM and ALAC audio in MOV.** The catalog lists them as implemented, but the hardware HEVC path takes the
  sized writer only for AAC and otherwise falls back to `AVAssetExportSession`, which gets no PCM/ALAC
  settings. Output validation does not look at the audio codec. Confirm on a device what comes out, then
  either give the sized writer an LPCM / Apple Lossless input or mark the pair not implemented on the
  hardware path. A codec check should only warn at first: a false positive would delete valid outputs.
- **The audio route planner ignores the container** for native transcodes (`AudioCodecRoutePlanner.swift`):
  AAC to PCM, A-law or μ-law in MP4 plans as native while the output catalog calls it command-plan only.
  Widen the per-container writable table first (A-law in MOV works today), then tighten the planner.
- **Storage-space estimate: not off in the cases measured** (iPhone 11 Pro, 2026-12-05, the app's default output
  selection; the plan's estimate and the Home screen's are the same number). Against the real output: H.264 4K 60
  fps -2%, a real 1080x1920 H.264 camera clip +1%, VP9 4K +2%, HuffYUV 4K +2%, VP8 MKV +3%, the VFR VP8 +11% (the
  estimate counts the nominal 60 fps). Only the first is an underestimate. Real-camera HEVC and HDR sources were
  not tried.
- **Self-review leftovers (`ea51c0c` to `09db900`, 2026-12-10).** Two questions, no bug shown. (1) The keep-app-open
  notice learns that the app went to the background from the didEnterBackground notification; if a clocked
  conversion ever starts while the app is already in the background, the flag never trips and the failure shows
  the generic text. (2) `PlaybackClockKeepOpenNotice.begin()` does not reset the background flag while another
  clocked run is active; harmless while only one runs at a time. The cancel path of the joined cut export and the
  reader-start failures are now fixed and pinned by a source test (`7850727`); a real broken file was not used.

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
  lines, the saving state, the Live Activity and a real device. Still plain English: the `Stopped` status of
  batch items stopped for battery (`batchWithRemainingItemsStopped` in `HomeViewModel.swift`, found by
  reading the code).
- **The ad-gated pending state may be unreachable.** A search of the app sources found
  `rewardedAdBeforeFinalSave` only where it is declared and compared, never assigned. In the hand-edited
  state the bottom button was a disabled **Convert**; check whether the state can still occur (for example
  from an older save) before fixing or removing it.

**Code health**

- `HomeViewModel.swift` is still about 7,600 lines, and growing. Splits so far were move-only (output presentation, save
  finalisation); more are needed before any lint rule on file length can be enabled.
- SwiftFormat and SwiftLint are not introduced (`development.md` §8).

---

## 4. Release and CI tooling

- **Open-source distribution gate cannot pass from a command line** (`release.md` §10): the manifest needs
  upstream URLs for the 56 contrib archives so the corresponding-source bundle can be built, and the App
  Thinning Size Report has to be generated from Xcode Organizer.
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
- The capture pipeline is still manual, because there is no way to seed the queue from a launch argument.
  `--taption-fake-store` and `--taption-debug-pro` exist; a seed argument that loads fixture clips and
  hides the ad slots would make the pipeline repeatable.
