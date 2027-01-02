# Next Encoder session

## 2027-01-02 Dual-device verification and core optimizations (KST)

Commits `5c7063e` (`BokkiEncoderCore` `LosslessCopy` chunk scoping and batched
loads; SwiftPM `17/17`) and `59d1f28` (batched `AVAssetTrack.load` calls in
`MediaInspector`, `HW_AppleHEVCCodecAlgorithm`, and `SourceTrim`, per-frame
`autoreleasepool` in `SW_AV1HEVCTranscodePipeline`, and contiguous Y-plane
copy plus direct `CMBlockBuffer` AVCC packaging in `SoftwareHEVC`) passed the
full iOS simulator suite (`753` executed, `737` passed, `16` skipped, `0`
failed) and were pushed to `origin/main`, alongside isolated `MacApp` checks
(`17/17` SwiftPM, `verify-bokki-handoff.sh`, `MAC_SETTINGS_OK`, and 3 media
output checks).

With schedule announcements in `/tmp/device-queue.md` and isolated host
`com.bokki.encoder.qa0102` (no custom URL schemes, uninstalled afterwards
leaving `com.taption.encoder` and existing QA hosts untouched), `272930d`
(`59d1f28` code) passed on both physical devices:

- **M2 iPad Pro (`iPad14,6`) — `22/22` in `125.242 s` (`nominal`)**:
  `Matrix1227` (`1.500 s` `testCamera` + `92.690 s` `testFrames`; 132 non-RAW
  outputs = 6,168 frames, `0.0000 ms` max PTS diff, exact `pngAudio` PCM, plus
  2 `3840×2032` 25f `rawCamera` outputs), `PadPerf0102` (`short28.mov` 5 ms
  inspect; `SoftwareHEVC` `4112×2176` 26f + 4-ch PCM in `3.267 s`, `3.207 s`
  CPU, `120.81 MiB` footprint, `nominal`), `Extra30` (4/4), `DeviceRelease`
  (4/4), `HardwareEncode` (2/2), `SizedWriter` 10-bit HDR, `LosslessCopy`,
  MPEG-1/PNG, bridge track offsets, deinterlaced frames, and bundled
  `AMR-WB`/`Theora` XCTest runs (`7.074 s` / `0.361 s`) — 140 exported media
  outputs audited.
- **iPhone 11 Pro (`iPhone12,3`) — `23/23` (`36.999 s` + `170.884 s`, `0` failed)**:
  Batch 1 (`19/19` at `serious` -> `fair` thermal) and Batch 2 (`4/4`
  `Matrix1227` + `PadPerf0102` + `Thermal30` at `serious` thermal):
  `Matrix1227` (`45.041 s` `testCamera` via `SoftwareHEVC` `4112×2176` 25f +
  `102.926 s` `testFrames`; 132 non-RAW outputs = 6,168 frames, `0.0000 ms` max
  PTS diff), `PadPerf0102` (`short28.mov` 8 ms inspect; `SoftwareHEVC`
  `4112×2176` 26f + 4-ch PCM in `22.887 s`, `16.016 s` CPU, `39.00 MiB`
  footprint, `serious`), `Extra30` (4/4), `DeviceRelease`, `HardwareEncode`,
  `SizedWriter`, `LosslessCopy`, MPEG-1/PNG, bridge track offsets,
  deinterlaced frames, and bundled `AMR-WB`/`Theora` — 140 exported media
  outputs audited (`Long Subtitles.mkv`, `Rotation Tags.mkv` max luma diff
  `5.76`, `Narrowband.3gp`, 6-ch `Surround.mp4`).

Still open: macOS 1.2.3 approval and storefront check, owner-assisted Korean
VoiceOver (4 labels), CAM Creator handoff, live BYOA `list_presets` approval
and deep link, Mac StoreKit check, hardware AV1 device verification (`A17 Pro`
/ `M3`+), real HDR colour fidelity, long uninterrupted ProRes RAW recording,
and pending bridge item `pickle-bridge/inbox/20261215-1303-family-release-prep.md`.

## 2027-01-02 local package verification and 1.2.3 release check (KST)

Commit `1ff04d9` (local `Packages/bokki-encoder-kit` integration) passed
`BokkiEncoderCore` SwiftPM tests (16/16), `verify-bokki-handoff.sh`, isolated
Mac build/settings/media checks (`MAC_SETTINGS_OK`, 11 outputs, 3 fixtures,
`Rotation Tags.mkv` max luma diff `5.82`), and the full iOS `scripts/verify.sh`
simulator suite (752 executed, 736 passed, 16 skipped including 2 StoreKit
timeouts under host load, 0 failed), and was pushed to `origin/main`. See
[development verification notes](development.md#local-package-integration-check-2027-01-02-kst).

App Store Connect and public KR/US storefront check:

- iOS 1.2.3 (75) is `READY_FOR_SALE` (`reviewSubmission` `COMPLETE`, released
  `2027-01-02T02:48:57Z`) and confirmed live as `1.2.3` on both iPhone and
  iPad in KR and US.
- macOS 1.2.3 (75) remains `WAITING_FOR_REVIEW` (`AFTER_APPROVAL`, submitted
  `2027-01-01T04:50:33Z`); KR and US Mac storefronts still show `1.2.2`.
- Korean privacy policy URL `https://bokkiyaw.com/ko/privacy/encoder/` is
  saved on both `READY_FOR_SALE` and `WAITING_FOR_REVIEW` `ko`
  `appInfoLocalizations` and returned HTTP 200 live.

Disk note: `/Volumes/TaptionEncoderWork2` had only 427 MiB free (left
untouched). A temporary `.sparseimage` suffered block corruption (`Darwin.pcm`
containing stale `AppKit` data), so the final iOS verify ran on a temporary
fixed-size 8 GiB `UDIF` HFS+J `.dmg` that was ejected and removed afterwards.

Still open: macOS 1.2.3 approval and storefront check, physical iPad Pro
testing (on hold pending explicit owner resumption), owner-assisted Korean
VoiceOver (4 labels), CAM Creator handoff, live BYOA `list_presets` approval
and deep link, Mac StoreKit check, and pending bridge item
`pickle-bridge/inbox/20261215-1303-family-release-prep.md`.

## 2027-01-01 App Store submission

At 13:50 KST App Store Connect confirmed WAITING_FOR_REVIEW for both
1.2.3 (75) submissions after replacing 74. The iOS archive targets iPhone
and iPad. The native Mac app requires Apple silicon. Do not resubmit.
Both platforms were set to AFTER_APPROVAL and rechecked at 14:18 KST.
Check availability independently after approval. No manual release is scheduled.
The currently available version at submission was 1.2.2 (72).
All 18 locales had release notes, complete screenshots and processed
previews (72 total). Korean uses the localized privacy policy URL.

Isolated Mac settings, cancellation and three media checks passed.
The signed iPad host had 71 fixtures, but the device was locked before
installation. Physical iPad testing is on hold at the owner's request.
Keep VoiceOver speech, CAM handoff and live BYOA approval open.

## 2026-12-31 iPhone 11 Pro RAW HQ (KST)

The owner resumed testing after Pairing. See the [device comparison](prores-raw-iphone11-20261228.md#iphone-11-pro-raw-hq-comparison).
The original 4224×3024 take passed frame and audio checks on the corrected
build. Retain AAC passthrough for compatible camera tracks. The preceding
PCM round trip shifted audio 44 ms early. The serial simulator suite after
the fix (`day31Sim`) passed 738 tests, skipped 14 and failed zero.

See the [daytime retest](prores-raw-iphone11-20261228.md#daytime-thermal-retest-on-2026-12-31).
On this 31.507 s take the revised software encoder reached serious at
315 s versus 115 s in the control. Both outputs passed the picture and
waveform checks. The revised conversion took 25.2% longer and still ended
serious. Keep sustained thermal pressure and a continuous multi-minute
original open. The phone and lock were returned at 15:30:07 KST and the
next owners were notified. Recheck reservations and handoff before use.
The 8.22 GB trial copy remains in the dedicated QA container.

## 2026-12-30 afternoon RAW results (KST)

Read the [thermal comparison and media audit](prores-raw-iphone11-20261228.md#cooling-on-iphone-11-pro-2026-12-30).
The final iPhone 11 Pro build retains the original pacing and interrupts
waits on cancellation. The extra delay experiment more than doubled runtime
and was discarded. Both final MOV/MP4 pairs preserved every frame and
audio alignment, but each ended at serious. The final simulator run
passed 735 tests with 14 skips and zero failures. The phone and its lock
were returned at 16:26:31. Recheck current handoff and heat before reuse.

Keep sustained high heat open. Compare CPU time and energy in RAW decode
and HEVC encode separately under matched cooling conditions before
changing the fallback again. The 7.12 s original does not cover a long
uninterrupted camera take. The morning iPad and owner-assisted checks
below remain separate.

## 2026-12-30 morning device results (KST)

Read the [iPhone 11 Pro evidence](iphone11-codec-check-20261230.md) and
[132-output table](iphone11-codec-check-20261230.csv). All 63 named codec
inputs were exercised. Camera RAW and 5.1 audio fixes passed. The preview
test passed on rerun after accounting for a black lead-in. The phone was
returned at 10:22:05 with a final thermal state of serious. Let it cool.
The latest simulator suite passed 735 tests with 14 skipped and no failures.

1. iPad Pro and iPhone 18 Pro Max are on hold pending explicit resumption.
   After the owner resumes iPad access, coordinate a new slot, check the
   current handoff, locks, thermal state, conversions and pending saves.
   Run the isolated build on iPad with the same inputs and check the actual
   exports. The morning slot is cancelled. Do not reuse its deadlines.
2. With the owner in the evening, check the four VoiceOver labels below,
   a CAM Creator clip through selection and save, and the real BYOA
   connection, session restoration and approved `list_presets` result.
   Use a build with the actual callback schemes for app-to-app checks.
3. Track hardware AV1 on a capable device, HDR colour fidelity and a long
   uninterrupted RAW recording separately. The camera original is short.

## 2026-12-30 earlier regression work (KST)

The earlier iOS 27.0 simulator suite ended at 06:30 KST. Xcode reported 747
tests, 733 passed, 14 skipped and zero failures. The original five-second
MP4 cut, a separate three-second MOV cut, VC-1 MP4/MOV, Y41P and the two
late merge outcomes passed in this run. The skipped tests include hardware
codecs, HDR, optional screenshots and the external RAW offset samples.
The result bundle is `EncoderFix28/dev30Full3.xcresult` on TaptionEncoderWork2.
The arm64 C bridge regression passed before the app checks.

The isolated Mac Debug app passed the settings, batch, cancellation and fake-wallet
checks. The 12-codec matrix passed 14 routes at each of 24000/1001, 30000/1001 and
60000/1001 fps. All 5,040 decoded picture IDs matched, with a maximum relative PTS
error of 0.0003 ms and audio present. The frame matrix does not measure lip sync.
Separately, both HEVC containers (MP4 and MOV) retained the VC-1 raw and Y41P
frame counts, 46 and 25 respectively. These two fixtures have no picture IDs.
The four additional numbered MPEG-1 AVI and PNG MOV/AVI fixtures (one with
AAC) each decoded as IDs 0–31 in order. All outputs had 32 presentation
times at 30 fps. Only one input packet timestamp was available for MPEG-1,
so its output timing was checked against the fixture rate.

The first Mac output for the rotated MKV was portrait but still showed sideways
pixels. The software writer now requests the coded orientation and rotates before
scaling. The maximum per-frame mean luma difference against the displayed original
fell from 80.06 to 5.82. All 30 frames, BT.2020 and PQ tags survived. The silent
VP9 clip ended at 3 s with 30 frames despite the 5 s subtitle. The AMR-NB clip
converted to 3 s of 48 kHz AAC. See `MacApp/Tests/check-media-output.py`.
Separate Mac runs of the opposite quarter turn and the half turn also retained
30 pictures with a maximum per-frame mean luma difference below 6.

The simulator returned AVFoundation -11800 with underlying -9405 opening the
AMR-NB 3GP. A narrowly scoped software retry for H.264 plus AMR to HEVC plus AAC
completed the same input. MOV PCM, ALAC and AAC conversions passed. A timed-out
merge's late callbacks now clean only their own output. The cancellation test
checks both late success and late failure with a second merge already active.

The first two simulator suites hit the VC-1 writer's two-minute stall limit.
Repeated cleanup initially obscured the error with a missing-file report.
Cleanup now uses non-recursive unlink and the second run reported the writer
stall directly. The isolated retry and final full run passed without extending
the deadline. The original slowdown was observed during high host load.
The subsequent 11 Pro run retained all 30 VC-1 pictures in both outputs.

## 2026-12-30 iPhone 11 Pro touch verification (KST)

The existing isolated test build on iOS 27.2.1 was idle on relaunch. Restarted only
that test process to seed four synthetic videos. The fresh 03:00:37 receipt showed
accessibility5, nominal thermal state and an enabled 336.54 × 102.33 pt button
ending at y 771.60. Device Hub accepted a tap without scrolling and the separate
conversion choice for the three selected clips. Evening.mp4 completed, reducing
the test balance from three to two. Its pending HEVC output decoded without errors
and matched all 72 input presentation times. Both video and AAC covered 0–3 s.
Frame content identity was not measured. No album or folder permission was granted.
The first output was left pending at the destination prompt. The remaining two clips
were not verified. Hub and lock were returned at 03:02:32. Last thermal reading
was before conversion. This run predates the new codec and VoiceOver changes.
The empty queue title truncated on the phone at maximum text size. After the fix,
the 375 × 812 Korean simulator render showed the complete two-line title at
accessibility5. The four spoken labels still require a user check.

## 2026-12-29 evening follow-up (KST) — iPhone 11 Pro

At 22:47:15 KST the dedicated app reproduced the same rectangle and nominal
thermal reading. Device Hub showed the full enabled button without scrolling.
Hub coordinate input returned noWindowsAvailable. The last screen still showed
three stars and no conversion. Touch, conversion and VoiceOver remain unverified.
The lock was released at 22:55:33. App termination timed out and Hub still
selected the 11 Pro at handoff.

At 19:24:20 KST the dedicated app on iPhone 11 Pro loaded four test clips
at accessibility5. The enabled conversion button measured x 19.23, y 669.27,
width 336.54, height 102.33 pt, ending at y 771.60 without scrolling.
Thermal state was nominal at measurement. The first launch reused an
old process and returned a stale afternoon receipt. Only the new receipt
after relaunch was counted. XCUITest timed out enabling automation before
any UI assertions. Hit testing and actual speech remain separate checks.

Earlier on this revision the simulator suite completed 740 tests with
14 skipped and zero failures. Duo cover simulator and inner-size renders
showed the full action at maximum type. No physical Duo was connected.

The user confirmed one save haptic. The earlier VoiceOver pass was incorrect.
The user did not perform the navigation check. All four items remain unverified.
With VoiceOver enabled on the Korean home screen, swipe right and check that
each control receives focus and has a distinct spoken label and role.

- [ ] 파일 (Files)
- [ ] 앨범 (Album)
- [ ] 폴더 (Folder)
- [ ] 출력 설정 (Output settings)

Record the actual speech and focus order, then restore the previous VoiceOver setting.

Source baseline checked 2026-12-30 KST. Read [`../CLAUDE.md`](../CLAUDE.md),
[`development.md`](development.md), [`encoder-integration.md`](encoder-integration.md), and
[`roadmap.md`](roadmap.md) before making changes. Recheck live status; this snapshot can age.

## Confirmed baseline

- Encoder `main` and local `origin/main` were at `8c8e609` before the current uncommitted
  changes. Keep all existing changes, generated fixtures and linked libraries together.
  The shared core was at `4a0c764`. Check current refs again.
- The iOS target and package checkout resolve private `bokki-byoa-swift` **1.0.1** to
  `ce54ac7145f9438af4bbacdb42cc4beaf59ca562`. The Mac target uses a local package.
- See [iPhone 11 Pro RAW proof](prores-raw-iphone11-20261228.md) for the repeated
  camera excerpt. A single uninterrupted long recording still needs its own run.
- A clock-free deinterlaced MPEG-2 run lost its first picture. The fast result now fails when
  libvlc reports a lost deinterlaced picture, then the full file retries at the playback clock.
  Focused comparison produced 46/46 frames, identical picture duration and zero picture
  difference. A longer interlaced device/background case remains open.
- iPhone 18 had previously completed BYOA device authentication and manager registration;
  the user confirmed the hamburger menu and restored connection on that installed build.
  These observations predate SDK 1.0.1. A real external-agent grant,
  `list_presets` candidate/approval/result round trip, and central video conversion were not
  demonstrated. Mac's local MCP path is separate from central BYOA authentication.
- The Encoder side of Creator project and single-clip opening is implemented. A CAM-produced
  link through real Files/Photos permissions to a saved Encoder output remains unverified.
  The CAM patch in [`cam-clip-share.patch`](cam-clip-share.patch) is a proposal, not an applied change.

## First actions in the next chat

1. Check `git status`, `origin/main`, package pins, the pending bridge inbox, external work
   volume mount/free space, active build lock, and device conversion state. Preserve other
   sessions' work and installed app data. Do not treat old status notes as live observations.
2. Check for explicit iPad resumption and repeat the matrix under the conditions above.
   Coordinate with the BYOA and CAM owners. On a free device, verify the installed Encoder
   build's manager deep link and user-approved BYOA `list_presets` flow. Separate candidate
   receipt, product preview, user approval, result UUID, and actual preset content. The current
   central permission is `list_presets`; `request_encode` needs an agreed contract and permission.
3. With the user's selected test media only, verify Creator Files/Photos handoff and encoded
   output, including frame count, timestamps, HDR colour tags, rotation, audio, cancellation,
   and original preservation. Confirm each device's current conversion/save state before any
   in-place update. Do not infer real-device success from simulator or synthetic media.
4. Implement remaining scoped fixes, update the docs with observed outcomes, and run relevant
   tests. Use the external work volume and `lockf -k /tmp/bokki-build.lock` for shared builds.
   Keep any active Mac conversion running until it finishes; no automatic app replacement,
   TestFlight upload, store submission, or paid model call follows from this handoff.

## Prompt to paste into a new chat

> Continue BOKKI Encoder in `/Users/u_mo_c/Documents/BOKKI Encoder`. Read `CLAUDE.md`,
> `docs/development.md`, `docs/encoder-integration.md`, `docs/roadmap.md`, and
> `docs/next-session.md`. Verify the live Git, disk, build-lock, device, and conversion state
> before acting. The last baseline was `8c8e609` plus uncommitted changes, shared core `4a0c764`,
> iOS BYOA Swift SDK 1.0.1 `ce54ac7`. After explicit iPad resumption and handoff, repeat
> the iPhone 11 Pro matrix from `docs/iphone11-codec-check-20261230.md`. Check the
> four VoiceOver labels with the owner. Coordinate with BYOA and CAM owners to finish the
> real-device Creator handoff and user-approved agent `list_presets` round trip, then assess
> the separate remote conversion contract. Protect installed conversions and user data,
> build only on the mounted external work volume under the persistent shared lock, and
> distinguish synthetic, device, and authenticated-agent evidence. Do not deploy or replace
> an active app without checking its conversion state. Report what was verified and remains open.
