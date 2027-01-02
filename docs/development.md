# Development guide

How to build, test, commit, push and review BOKKI Encoder. One home for the whole workflow; the
release runbook is [`release.md`](release.md), the UI contract is [`design-system.md`](design-system.md),
and open work is in [`roadmap.md`](roadmap.md).

The repository is private and single-maintainer. Nothing internal (notes, tokens, keys, device ids)
goes into a commit.

---

## 1. Requirements

| | |
|---|---|
| Xcode | **27.1 or newer** (the project uses iOS 27 SDK APIs; CI checks the version and fails early) |
| iOS deployment target | 18.0 |
| Machine | Apple silicon Mac |

The iOS target pins `BOKKIBYOA` to the private Swift package
`yongyeonyu/bokki-byoa-swift` at **1.0.1**. Check the resolved revision in
`TaptionEncoder.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`
(resolved revision `ce54ac7145f9438af4bbacdb42cc4beaf59ca562`).
The shared encoder core is included in `Packages/bokki-encoder-kit`.
Package resolution needs authorized access to the private BYOA repository; never put
credentials in the project, logs, or documentation.

### Core optimizations and dual-device verification (2027-01-02 KST)

Commits `5c7063e` (`LosslessCopy` chunk scoping and batched property loads) and
`59d1f28` (batched `AVAssetTrack.load` calls in `MediaInspector`,
`HW_AppleHEVCCodecAlgorithm`, and `SourceTrim`, per-frame `autoreleasepool` in
`SW_AV1HEVCTranscodePipeline`, and contiguous Y-plane copy plus direct
`CMBlockBuffer` AVCC packaging in `SoftwareHEVC`) passed `BokkiEncoderCore`
SwiftPM tests (`17/17`), isolated `MacApp` checks (`verify-bokki-handoff.sh`,
`MAC_SETTINGS_OK`, and 3 media fixtures), and the full iOS simulator suite
(`scripts/verify.sh` on `59d1f28`: 753 executed, 737 passed, 16 skipped, 0
failed).

Using isolated host `com.bokki.encoder.qa0102` (custom URL schemes stripped,
uninstalled after completion leaving `com.taption.encoder` and existing QA
hosts intact), `272930d` (`59d1f28` code) passed on both physical devices and
passed offline `ffprobe`/`ffmpeg` + `check-media-output.py` output audits:

- **Physical M2 iPad Pro (`iPad14,6`, `22/22` in `125.242 s`, `nominal` thermal)**:
  `Matrix1227` (`1.500 s` `testCamera` writing `3840×2032` `rawCamera` +
  `92.690 s` `testFrames`; 132 non-RAW outputs = 6,168 frames, `0.0000 ms` max
  relative PTS deviation, exact `pngAudio` PCM), `PadPerf0102` (`short28.mov`
  5 ms inspect; `SoftwareHEVC` `4112×2176` 26 frames + exact 4-ch PCM in
  `3.267 s`, `3.207 s` CPU, `120.81 MiB` footprint), `Extra30` (4/4: `Long
  Subtitles.mkv`, `Rotation Tags.mkv` max luma diff `5.76`, `Narrowband.3gp`,
  6-ch `Surround.mp4` `[310, 480, 620, 70, 830, 960]` Hz), `DeviceRelease`
  (4/4), `HardwareEncode` (2/2), `SizedWriter` 10-bit HDR, `LosslessCopy`,
  MPEG-1/PNG, bridge track offsets, deinterlaced frames, bundled
  `AMR-WB`/`Theora` (`7.074 s` / `0.361 s`), and runtime codec report (140
  exported outputs audited).
- **Physical iPhone 11 Pro (`iPhone12,3`, `23/23` across `36.999 s` + `170.884 s`, `0` failed)**:
  Batch 1 (`19/19`, cooling `serious` -> `fair`) and Batch 2 (`4/4`
  `Matrix1227` + `PadPerf0102` + `Thermal30`, `serious` thermal): `Matrix1227`
  (`45.041 s` `testCamera` via `SoftwareHEVC` `4112×2176` 25 frames +
  `102.926 s` `testFrames`; 132 non-RAW outputs = 6,168 frames, `0.0000 ms` max
  relative PTS deviation), `PadPerf0102` (`short28.mov` 8 ms inspect;
  `SoftwareHEVC` `4112×2176` 26 frames + exact 4-ch PCM in `22.887 s`,
  `16.016 s` CPU, `39.00 MiB` footprint), plus `Extra30`, `DeviceRelease`,
  `HardwareEncode`, `SizedWriter`, `LosslessCopy`, MPEG-1/PNG, bridge track
  offsets, deinterlaced frames, and bundled `AMR-WB`/`Theora` (140 exported
  outputs audited).

(Earlier on `59d1f28` alone, iPad Pro host `com.bokki.encoder.pad0102` also
recorded `apple_ipad_pro_m1_m2_prores` codec capabilities, `95.52 s`
`Matrix1227`, `3.321 s` / `132.14 MiB` `PadPerf0102`, and standalone
`TAPTION_AUTO_START_ENCODING=1` app-launch verification for `Theora.ogv` and
`AMR-WB H.263.3gp`.)

### Local package integration check (2027-01-02 KST)

Commit `1ff04d9` (merged `Packages/bokki-encoder-kit` history plus iOS/Mac
local package paths) passed local verification and was pushed to `origin/main`
through `.githooks/pre-push`:

- `BokkiEncoderCore` SwiftPM tests: 16 executed, 16 passed, 0 failed.
- `scripts/verify-bokki-handoff.sh`: MOV video and both audio stream hashes
  matched; HLG (`arib-std-b67`) 60 frames with `0.33 ms` A/V end difference;
  PQ (`smpte2084`) 18,000 frames with `15.67 ms` A/V end difference.
- Isolated Mac Debug build (`com.bokki.encoder.settingscheck`, built with
  CLI `CLANG_ENABLE_EXPLICIT_MODULES=NO` on the temporary sparse image before
  its replacement): `MacApp/Tests/check-settings.sh` reported
  `MAC_SETTINGS_OK` across 11 outputs; `MacApp/Tests/check-media-output.py`
  passed `Long Subtitles.mkv`, `Rotation Tags.mkv` (max frame mean luma
  difference `5.82`) and `Narrowband.3gp`.
- Full iOS simulator suite (`scripts/verify.sh` on Xcode 27.2, `iOS-27-0`,
  using a fixed-size `UDIF` HFS+J `.dmg` after the temporary `.sparseimage`
  showed block corruption in `Darwin.pcm`): 752 executed, 736 passed,
  16 skipped (14 standard hardware/fixture/render skips plus 2
  `StoreKitPurchaseFlowTests` timeouts under concurrent host load), 0 failed.

### Build 75 maintenance (2027-01-01 KST)

Keep the Mac target's version and build in `MacApp/project.yml` aligned with
the checked-in Xcode project. Exclude `Codecs/SoftwareHEVC.swift` from the
Mac shared source list because it imports the iOS-only EncoderKvazaar module.
When regenerating, review the target source list as well as the build number.

The [Blood release checks](../scripts/encoder-release/README.md) run outside
the app. Blood 0.0.29 passed three tests and lint. The release check matched
132 historical codec records, both app archives, the iOS extensions and
72 localized preview records. The codec records describe earlier tests.
See the [release record](release.md#build-75) for submission status.

### Development checkout (2026-12-31 KST)

On the physical iPhone 11 Pro the [RAW HQ comparison](prores-raw-iphone11-20261228.md#iphone-11-pro-raw-hq-comparison)
found a 44 ms audio lead even though the track times looked correct.
The final increment passed an original-resolution conversion and the
post-export frame and waveform audit. Both runs reached serious heat.
After the AAC passthrough fix, the full iOS simulator suite passed in a
single serial run (`day31Sim`, 12:42–12:46 KST). Xcode reported 752 tests,
738 passed, 14 skipped and zero failures. This includes the new software
HEVC pacing and Annex B tests. The skips cover hardware, external fixtures
and opt-in screenshots. Actual audio alignment requires an export audit.

In the [daytime iPhone 11 Pro retest](prores-raw-iphone11-20261228.md#daytime-thermal-retest-on-2026-12-31),
both AAC-corrected exports passed all picture and audio checks. Pacing
delayed serious pressure by 200 s and reduced time at serious by 122.7 s.
Elapsed time increased from 902.3 s to 1129.6 s.

The preceding evening RAW HQ change passed the complete existing simulator suite
(`moreSim`, 18:29–18:33 KST). Xcode executed 750 tests with 736 passes,
14 skips and no failures. This includes variable presentation intervals
and preservation of the track offset. The arm64 comparison against the
pinned Kvazaar implementation passed 4,096 cases per cost function.
See the [camera reference and device status](prores-raw-iphone11-20261228.md#raw-hq-camera-reference).

The final cancellation-aware waiting code passed the full simulator run
(`heatFinalSim`, 15:19 KST) in a single invocation. Xcode ran 749 tests,
735 passed, 14 were skipped and none failed. Both local StoreKit purchases
and the sustained heat policy test passed. The simulator does not measure
phone thermal behavior.

During the [RAW pacing experiment](prores-raw-iphone11-20261228.md#cooling-on-iphone-11-pro-2026-12-30),
the existing iOS 27.0 simulator ran 749 tests (`heatSim4`). There were
733 passes, 16 skips and no failures. Two of those skips were local
StoreKit timeouts. Both passed on the same simulator in `heatStore`,
bringing the combined coverage to 735 distinct passes and 14 skips.
Use an existing simulator by ID with parallel testing disabled.

Encoder main and the local origin/main tracking ref were at `8c8e609` before the current
uncommitted changes. The local shared core was at `4a0c764`. The iOS project pin, resolved
file and external checkout all select SDK 1.0.1. The Mac target uses the local BYOA package.
The December 30 iOS 27.0 simulator suite (`dev30Full5`) executed 749 tests with
735 passes, 14 skips and zero failures. The isolated Mac build passed 42 numbered
conversions across three rates. The [iPhone 11 Pro checks](iphone11-codec-check-20261230.md)
cover 132 HEVC outputs, camera RAW, audio and the separate preview retest.
See [the handoff](next-session.md) for earlier stalls and pending device checks.

### Media regression inputs

The synthetic files in `TaptionEncoderTests/Fixtures` contain no user footage.
`Audio Source.mov` is a three-second H.264 test pattern with 48 kHz mono AAC.
`Narrowband.3gp` carries the same pictures with a generated 8 kHz AMR-NB tone.
`Long Subtitles.mkv` contains 30 VP9 pictures at 10 fps and a five-second caption.
`Rotation Tags.mkv` has BT.2020/PQ tags and a counterclockwise 90-degree display matrix.
Its pixels are synthetic SDR. Use it for orientation and metadata checks only.
Pass these last two MKVs in reverse order after the four original inputs to
`Vendor/FFmpegLGPLDecodeBridge/Tests/BridgeRegression.c` (rotation first).

## 2. Build and test

```bash
./scripts/verify.sh          # build + the full unit test suite
./scripts/verify.sh --build  # build only, much faster
```

The suite is video-encode bound: several hundred tests (a few skip by design when a fixture or device
capability is missing), roughly 1.5–3 minutes on a quiet machine and far longer when other projects are building. The number to trust is the `Executed N tests` line `verify.sh` prints. `verify.sh` gives up
after 30 minutes.

Tests that skip by design (`XCTSkip`), and why:

| Skip reason | What it needs |
|---|---|
| Device HEVC / HEVC 10-bit / AV1 hardware | a physical iPhone or iPad; the simulator encoder ignores profile and bitrate |
| Real-device runtime proof | a physical device |
| Local real-sample proofs (WebM, VC-1, RPZA, Y41P, AMR, xHE-AAC, ProRes, JPEG, JPEG XL, other codecs) | sample files not in the repo; some read `TAPTION_*_SAMPLE_PATH` |
| Screenshot rendering (Duo, phone) | a render folder created by hand in tmp |
| Preview drawable / visual regression | simulator-scoped; skipped elsewhere |
| StoreKit purchase flow | the simulator did not answer the purchase |

A new skip belongs in this table.

Three things about this machine that matter for any manual `xcodebuild`:

- **`OTHER_SWIFT_FLAGS='$(inherited) -disable-sandbox'` is required.** `swift-plugin-server` is blocked
  by `sandbox-exec`, which breaks Observation macro expansion. `verify.sh` already passes it.
- **Pass `-parallel-testing-enabled NO`.** Parallel test clones occasionally stall this suite.
- **Never edit `scripts/verify.sh`, or any source file a test reads, while a verify or archive runs.**
  bash reads the script as it executes, and source-text tests read files from disk at run time, so an
  edit mid-run fails tests that were green.
- **Serialize shared Xcode builds with the persistent lock:** `lockf -k /tmp/bokki-build.lock <command>`.
  `lockf` without `-k` can unlink and recreate the lock path on exit, leaving another process on a
  different inode. Never delete the lock file or interrupt another product's build to take a turn.

Simulator builds need `ARCHS=arm64 ONLY_ACTIVE_ARCH=YES` (the FFmpeg decode bridge is arm64-only).

Paths are configurable. On the maintainer's Mac they must point at the external work volume (see
[`CLAUDE.md`](../CLAUDE.md)):

| Variable | Default |
|---|---|
| `TAPTION_DERIVED_DATA` | `/tmp/taption-verify` |
| `TAPTION_LOG` | `/tmp/taption-verify.log` |
| `TAPTION_HOOK_LOG` | `/tmp/taption-hook.log` |
| `TAPTION_PACKAGE_CACHE` | Xcode default; set to an external package clone directory to reuse private SDK checkouts |
| `TAPTION_RESULT_BUNDLE` | `/tmp/taption-verify.xcresult` |
| `TMPDIR` | system default (also where the simulator lock lives) |

The raw command, for something `verify.sh` does not do (use a simulator of your own):

```bash
xcodebuild test \
  -project TaptionEncoder.xcodeproj -scheme TaptionEncoder \
  -destination 'platform=iOS Simulator,name=<your simulator>' \
  -parallel-testing-enabled NO \
  OTHER_SWIFT_FLAGS='$(inherited) -disable-sandbox'
```

### Simulators are owned, not shared

CI and development share one Mac. `verify.sh` gives each caller its own simulator instead of reusing
whatever is booted, because a second `xcodebuild test` on the same device kills the first run's test
host (the failures look exactly like broken code: `Test crashed with signal kill`).

| Caller | Simulator |
|---|---|
| CI | `verify-ci` |
| local / pre-push hook | `verify-local` |
| a third concurrent run | `TAPTION_SIMULATOR_NAME=verify-2 ./scripts/verify.sh` |

`verify-ci` and `verify-local` belong to `verify.sh` alone; other projects and ad-hoc runs create their
own. Claiming a name twice fails loudly with the holder's pid. Each run erases its device first, which
removes failures that only appear in full-suite runs (stale `UserDefaults`).

Concurrent runs are safe but not free: CI alone takes about 3 minutes, CI plus a local run about 20.
Serialise by default.

### Telling load from a code failure

| Symptom | Cause |
|---|---|
| `xcodebuild exited 137` / `143`, `Could not determine the result`, no failed test, 30-minute limit hit | machine load (other projects building) or an external SIGTERM. Check `uptime`, `pgrep -fl xcodebuild` and who uses the simulator, then retry. Do not "fix" code for it |
| a timing assertion fails only under load | widen the bound (keep it far below the bug it guards against) instead of retrying until green |
| CI fails in about 18 s at `actions/checkout`, later steps `skipped`, `verify.log` is 0 bytes | runner environment leak (§7), never the code |

### On a real device

T1 changes need a real-device check before release. What differs from the simulator:

- Tests that grep the source tree (`hostCheckoutContractTestNames`) are excluded on a device, because
  `#filePath` points at the host checkout.
- `/tmp` on the device is not the app's sandbox temp; use `NSTemporaryDirectory()`.
- `idevicescreenshot` and `devicectl` cannot take a screenshot here; render with `PhoneUIRenderTests`
  and copy the result off with `devicectl device copy from`.
- Real app flows run without touching the phone through the Debug launch options: copy a file into
  `Documents/test video/` (`devicectl device copy to --domain-type appDataContainer --domain-identifier
  com.taption.encoder`), then `devicectl device process launch --terminate-existing --environment-variables
  '{"TAPTION_PREVIEW_SAMPLE_NAME":"<file>", ...}' com.taption.encoder`. Add `TAPTION_AUTO_START_PIP=1` to open the
  preview, or `TAPTION_AUTO_START_ENCODING=1` with `TAPTION_DEBUG_BENCHMARK_ALLOW_FREE_ENCODING=1` to convert.
  Launching another app (`com.apple.Preferences`) sends this one to the background. Timings come from
  `Library/Caches/TaptionEncoderLogs/taption-encoder.log`, copied off the same way.
- Measured and left alone (iPhone 11 Pro, 2026-12-05): the hardware reader/writer wait loops in
  `HW_AppleHEVCCodecAlgorithm.swift` (`Task.sleep` of 100/250 µs). A backoff capped at 2 ms cut the waits from
  about 19,500 to 8,500 per 10 s 4K 60 fps H.264 conversion but not the time (14.4 s either way; a 44 s 1080p
  clip 8.6 s either way). Process CPU time fell from 4.4 s to 2.6 to 3.8 s on the 4K clip and not at all on the
  1080p one. Not worth a T1 change for now.

### Retired proof suites

34 tests need 57 real-world sample videos that were removed from the repository to keep it
source-only, so they are excluded by name. To run them:

```bash
./scripts/restore-retired-samples.sh          # restore the real samples from git history
./scripts/verify.sh                           # default suite + retired proofs
./scripts/restore-retired-samples.sh --clean  # undo
```

The samples are restored, never generated: the tests exist to prove the app reads formats it did not
write, and a file made with the local FFmpeg proves nothing of the sort. The switch is a **machine-wide**
file under `/tmp`, so leave it on and CI runs the 34 tests too; always `--clean`.

---

## 3. Working on `main`

The owner's rule since 2026-11-16: work directly on `main` in the main checkout. No `git worktree`, no
feature branches, no PRs; subagents get no worktree isolation either.

```
commit on main → pre-push verify (build + all tests) → push origin/main → CI → overnight self-review → T1 device check
```

- **Small, focused commits**, one thing each, so any one can be reverted.
- **Prefixes:** `feat:` `fix:` `refactor:` `perf:` `build:` `test:` `docs:` `chore:`, with an optional
  scope, e.g. `fix(a11y):`.
- **State in the commit message what you verified and what you did not.** Name the risk tier.
- **New Swift files, tests included, are registered by hand** in `TaptionEncoder.xcodeproj/project.pbxproj`.
  There are no synchronised groups, and an unregistered test silently never runs.
- **Never `SKIP_VERIFY`.** A human may use it in a real emergency and must say why in the commit; AI
  sessions never do.
- **Do not push twice within 30 seconds.** CI's `cancel-in-progress` plus a shared work directory kills
  the earlier run mid-build.
- **Ask first** before anything outward-facing: archive for distribution, upload to App Store Connect,
  edits to the App Store Connect record, review submission. Each needs the owner's explicit OK every time.

### The push hook

```bash
git config core.hooksPath .githooks      # once per clone
```

`git push` then runs build and tests and refuses to push on failure. A push whose changes (against the
merge-base with `main`) contain no `.swift`, `.plist`, `.pbxproj`, `.xcprivacy`, `.xcconfig`, `.yml`,
`.yaml`, `.sh`, `.py` or `.githooks/` file skips the gate. On the maintainer's Mac, point it at the work volume:

```bash
W=/Volumes/TaptionEncoderWork2
TAPTION_DERIVED_DATA=$W/DerivedData TAPTION_LOG=$W/tmp/verify.log \
TAPTION_RESULT_BUNDLE=$W/tmp/verify.xcresult TMPDIR=$W/tmp/ git push
```

If `git push` fails with "could not read Username":
`git -c credential.helper= -c credential.helper='!gh auth git-credential' push`.

---

## 4. Review standard

### 4.1 Principles

1. **Review is a gate, not a courtesy.** An approval without comments is no review.
2. **Machines judge what can be judged automatically; people judge the rest.** Build, tests and
   formatting go to the scripts; people read design, concurrency, error handling and edge cases.
3. **Size is the one rule that enforces itself.** A change over about 400 lines is not read, only waved
   through.
4. **Speak in severities, not taste.** Every comment is `blocker`, `major`, `minor` or `nit`.
5. **The reviewer owns the result.** Approving means you understood the code.

### 4.2 Risk tiers decide how many gates

Tiers follow the cost of being wrong, not the size of the change.

| Tier | Scope | Required before release |
|---|---|---|
| **T1 core** | `Core/Codecs/**`, `Core/Encoding/**`, `Core/VideoCore/**`, `Core/MediaInspection/**`, `Vendor/**` | green verify, review gate, **real-device check** (device, iOS version, result), test or fixture evidence |
| **T2 feature** | `Features/**`, `Shared/**`, the three extension targets | green verify, review gate, simulator screenshot or recording |
| **T3 low risk** | resources, copy, `docs/`, build scripts, version numbers | green verify, checklist done |

**Single maintainer: this is the formal rule, not a stop-gap.** The review gate for T1 and T2 is three
things, all required:

- **Overnight self-review.** Re-read your own diff a day after pushing; assumptions ("I thought it
  worked like that") often only show up overnight. Fix problems directly on `main`.
- **The checklist (§4.5).** Record the result in the commit message.
- **An AI pass.** Give the diff and the checklist to a model; judge only its `blocker` and `major`
  findings. It catches missed nulls, swallowed errors and unpaired releases, not business meaning, so
  it supplements and never replaces.

These raise the hit rate of one pair of eyes; they do not replace a second pair. That is why T1's
device check and fixture evidence are mandatory: they test whether the *result* is right, not whether
the code looks right. If a second committer ever joins, the review gate becomes "one reviewer approves"
for T1 and T2.

### 4.3 Severity

| Level | Meaning | The author must |
|---|---|---|
| **blocker** | crash, data loss, corrupt output, privacy leak, data race | fix before release |
| **major** | logic error, swallowed error, missing test, clear performance regression | fix, or record it in [`roadmap.md`](roadmap.md) |
| **minor** | readability, naming, duplication | author decides |
| **nit** | style preference | may be ignored; never the only reason to block |
| **question** | the reviewer did not understand | answer it (the answer often exposes a real issue) |

A `blocker` needs a reproduction path or a line number; one that cannot say which input triggers it is
a `question`.

### 4.4 What must be blocked (specific to this repository)

**Concurrency**
- `@unchecked Sendable` only to silence the compiler, or without a written reason.
- A `Task` with no cancellation path, or one that writes invalid state after `onDisappear`.
- Cross-thread objects that are not thread-safe: `CVPixelBuffer` is; `AVAssetWriter` and
  `VLCMediaPlayer` are not.
- A `Task { }` inside a `@MainActor` type that unexpectedly leaves the main actor; shared mutable state
  without an actor, lock or main-actor protection.

**Encoding and decoding (T1)**
- Every `AVAssetWriter` path must `cancelWriting()` and delete the half-written file after a `throw`.
- A failed `finishWriting` must never be reported as success.
- FFmpeg subprocesses: exit code checked, **stderr consumed** (an unread pipe fills and deadlocks), a
  timeout that can kill it.
- The fallback when the hardware encoder is unavailable has a test.
- Non-standard resolutions are clamped to FHD/HD/4K with a test (a real past defect).
- Rotation, HDR, colour space and alpha survive transcoding.

**File access**
- `startAccessingSecurityScopedResource()` and `stopAccessing…` are paired (use `defer`).
- Temporary files are cleaned on failure paths and cannot grow without bound.
- The overwrite policy for same-named files is explicit.

**Errors and logging**
- A `try?` that turns a failure into silence, above all on encoding and file-write paths.
- A failure the user sees has a next step, not just "something went wrong".
- Log through `AppLogger`, never `print`. Any new `print(` is a blocker.

**Permissions and privacy**
- A new `Info.plist` permission key needs usage copy.
- A new required-reason API needs the matching `PrivacyInfo.xcprivacy` category in the same commit.
  This is the one item that gets the submission rejected if missed.
- A new third-party SDK updates the privacy manifest **and** the App Store Connect privacy
  questionnaire. The manifest declares the app's own API use; the questionnaire declares data
  collection. They do not substitute for each other.
- Anything that sends the user's video content off the device is a blocker: local processing is the
  product's promise.

**Extension targets**
- The Live Activity and Thumbnail extensions share models with the app. Changing a shared model means
  building all four targets (app, two extensions, unit tests).

**Tests**
- New logic has a test; a bug fix starts with a test that reproduces it.
- **A new test file that is not registered in `project.pbxproj`** silently never runs and turns
  "tests pass" into a false signal.

### 4.5 Checklist

Mark: **[T1]** codec, encoding, file writes · **[T2]** features · **[T3]** everything. A fully ticked
list is not proof of correctness; it exists so nothing is forgotten.

**A. The change** [T3]
- [ ] One sentence says what it solves, and matches the commit title
- [ ] Scope matches the description; no smuggled refactor
- [ ] Under about 400 lines, or the reason is stated
- [ ] New behaviour has a test, or the reason it cannot is stated
- [ ] No debug code, commented-out blocks, scratch files or `print(`

**B. Correctness** [T3]
- [ ] Edge cases: empty input, one file, huge file, non-standard resolution, zero duration
- [ ] Failure paths complete: state rollback, temp-file cleanup, the UI never stuck on loading
- [ ] No `try?` that hides a failure; no new force unwrap, `as!` or `try!`
- [ ] Magic numbers have a source (clamp range, bitrate, timeout, retry count)
- [ ] Units right: seconds vs milliseconds, bytes vs bits, pt vs px
- [ ] Cancellation and interruption propagate; repeated taps or imports do not duplicate results

**C. Concurrency** [T2]
- [ ] `@MainActor` isolation not bypassed; every `@unchecked Sendable` has a written reason
- [ ] `Task`s are cancellable and write nothing invalid after `onDisappear` / `deinit`
- [ ] No heavy work on the main thread (decoding, file IO, format probing, thumbnails)

**D. Resources and memory** [T2]
- [ ] Security-scoped access is paired; file handles, pipes and `CVPixelBufferPool` released on failure paths
- [ ] No accidental strong reference cycles; large pixel buffers are not all resident at once

**E. Codecs and media** [T1]
- [ ] Route or container changes have fixture evidence; hardware and software paths both considered, fallback tested
- [ ] The output opens in the system player, **checked on a real device**
- [ ] Audio and video duration and frame counts align; metadata correct after transcoding
- [ ] No half-written file left on failure; FFmpeg exit code, stderr and timeout handled

**F. Interfaces and compatibility** [T2]
- [ ] Public signature changes compile in the extension targets
- [ ] `UserDefaults`, file formats and bookmarks stay backward compatible
- [ ] New dependencies are necessary and licence-compliant (the project contains an LGPL decode bridge)

**G. UI** [T2]
- [ ] Empty, loading, error and success states all handled
- [ ] Dark mode, Dynamic Type, both orientations and the wide layout (short side ≥ 600 pt) do not break
- [ ] Copy uses the existing terms (Source / Output / Convert); accessibility labels exist and do not just repeat the visible text

**H. Security and privacy** [T1]
- [ ] No user media leaves the device; new permission keys have usage copy
- [ ] New required-reason APIs are in `PrivacyInfo.xcprivacy`
- [ ] Logs contain no user content (a file path is acceptable; frames and metadata contents are not)

**I. Readability** [T3]
- [ ] Names say *what*, comments say *why*, not a restatement of the code
- [ ] New logic is not piled into `HomeViewModel.swift` (add to the matching `HomeViewModel+<Domain>.swift` extension instead); no complexity that moved instead of shrinking

**Block on sight:** an unregistered test file; encoding failure still reported as success; missing
`finishWriting` / `cancelWriting`; an unexplained `@unchecked Sendable`; a new required-reason API with
no privacy-manifest entry; user video uploaded; a new `print(` or a swallowing `try?`; a push that skips
the gate.

### 4.6 AI-generated code

AI sessions write most commits here, so they carry three extra rules:

1. The commit message states which parts were generated, what the author verified and what not.
2. A reviewer never passes code because it "looks right". It needs a test, a log or a run. AI code
   usually reads more fluently than human code, which is exactly the danger.
3. One change at a time, at most about 400 lines. AI is best at changing 2,000 lines at once and worst
   at explaining why.

The four mistakes to watch for first: invented APIs (especially obscure AVFoundation and SwiftVLC
methods); `@MainActor` and `Sendable` constraints bypassed with `@unchecked`; `try?` swallowing errors
so a failure looks like success; and piling code into files that are already too long. A comment that
only restates the code is deleted.

When splitting a large file, **move first, change nothing**; the split and any logic change never share
a commit (`scripts/verify-refactor-move.py` proves a split into helpers changed no observable behaviour).

### 4.7 Anti-patterns

A 2,000-line change with an `LGTM`. Drowning a real concurrency bug in lint noise. A reviewer fixing
code and pushing it to `main` past the gate. Treating "later" as a conclusion without writing it down.
"The file is already long" as a reason to add to it.

---

## 5. Privacy manifest

`TaptionEncoder/PrivacyInfo.xcprivacy` declares `UserDefaults` (`CA92.1`), file timestamp (`C617.1`,
`3B52.1`), disk space (`E174.1`) and system boot time (`35F9.1`), and no tracking. Advertising data is
declared by Google Mobile Ads' own manifest, but the App Store Connect questionnaire must still be
completed by hand.

### Analytics (PostHog)

`TaptionEncoder/Core/Diagnostics/ProductAnalytics.swift` holds the whole contract. Warn/error logs and the
`purchase: …` flow go to PostHog Logs. Since the owner's decision of 2026-12-08 (PHG1208A01), anonymous
usage events go to PostHog Events, limited to `ProductAnalytics.UsageEvent`: `app_open`, `screen_view`
(names from `ProductAnalytics.Screen`, attached with `.analyticsScreen(_:returnsTo:)`), `feature_used`,
`perf` and `error`. The SDK's `setBeforeSend` drops every other event, and every property passes
`DiagnosticsRedactor`; automatic screen, lifecycle and interaction capture, session replay and person
profiles stay off. `feature_used`, `perf` and `error` are capped at 120 a minute. Each event carries `app:
bokki-encoder` and `schema: 1`. A new property key must not be one the redactor blocks (a test lists the
keys in use). The manifest declares Other Diagnostic Data and Product Interaction (not linked, not tracking).

---

## 6. Branch protection

**Not in effect.** GitHub offers branch protection and rulesets on a private repository only with a paid
plan, and the API answers 403 (checked 2026-11-28). Nothing on the server blocks a force-push to `main`
or its deletion, so do neither. The table is what to restore if the plan is upgraded or the repository
is made public again.

| Rule | Intended state |
|---|---|
| Require pull requests | off (the owner works on `main` directly) |
| Enforce for admins | on |
| Block force-push and branch deletion | on |
| Required status check (CI) | **deliberately off**: when the runner is offline, jobs queue instead of failing, and that must not block pushes |

Note that the committer email lands in the history, which was public before, and cannot be recalled once
cloned.

---

## 7. CI and the self-hosted runner

`.github/workflows/ci.yml` runs the same `scripts/verify.sh` as the pre-push hook, on a self-hosted
runner on the maintainer's Mac (`runs-on: [self-hosted, macOS, bokki]`). The hosted `macos-26` image
only has Xcode 26.6 and the project needs the iOS 27 SDK, so hosted CI cannot even compile. CI and the
hook call one script on purpose: "verified" has exactly one definition, or someone eventually has local
green and CI red and trusts neither.

The Encoder checkout includes the shared core for both Xcode projects. See [shared core requirements and media checks](encoder-integration.md).
Run the package tests separately when changing the core.

**CI works only while that Mac and the runner are online.** When they are not, jobs queue; they do not
turn red or green.

### Security (do not weaken)

The runner executes whatever the workflow says, and for `pull_request` events the workflow file comes
from the PR. A fork PR could change the workflow and run arbitrary commands on this Mac (tokens,
Keychain, signing identities). Three defences, none to be removed:

| Defence | How | Effect |
|---|---|---|
| 1. Job-level `if` | `head.repo.full_name == github.repository` | fork PRs are skipped before a runner is assigned |
| 2. Repository setting | running workflows from fork pull requests is off | a fork PR's workflow does not start. This is the one that actually holds, since defence 1 lives in a file a fork can edit |
| 3. No required check | CI is not a required status | an offline runner cannot block pushes |

Before making the repository public again, turn on "Require approval for all outside collaborators":
the setting in row 2 covers private repositories only.

If the risk is not acceptable, change `runs-on` back to `macos-26` and delete the job-level `if`; CI
then degrades to skipping the build and the local gate is the only verification.

### Runner environment

The runner is an ordinary desktop Mac and inherits the environment of the shell that started it. A
shell wrapper in that environment (`NODE_OPTIONS` preloading an fs shim, `BASH_ENV`, a `shim/` directory
ahead of `/usr/bin`) makes `actions/checkout` die before any code runs. The workflow therefore resets
`NODE_OPTIONS`, `BASH_ENV` (to `/dev/null`, not an empty string) and `PATH` at job level, which applies
to every step including `uses:` actions.

### Failure modes

- **Runner dead:** jobs sit queued. Recover with `cd ~/actions-runner && ./run.sh`; a service needs the
  maintainer to run `./svc.sh start`.
- **`~/actions-runner/.path`** must be **one line, colon-separated**. A multi-line file makes
  `runsvc.sh` export a broken `PATH` and the service dies within seconds.
- **Runner node missing:** `actions/checkout` fails with "No such file or directory" for
  `~/actions-runner/externals/node24/bin/node`, and the `Check runner node` step names the missing file.
  On 2026-11-22 only `node` was gone from `externals/node20` and `node24`. Download the official runner
  tarball of the installed version, verify its SHA-256 against the release notes, copy those two `node`
  files back, and run `./svc.sh stop` / `./svc.sh start` around it.
- **`xcodebuild exited 143`** with no failed test and no `verify.sh` timeout message is an external
  SIGTERM. Run `CI=true ./scripts/verify.sh` locally with DerivedData on the work volume; if it passes, re-run CI.
- **`cancel-in-progress`** with one shared work directory means two pushes close together kill the first
  run mid-build (`verify.log` 0 bytes, exit 2). Wait for the previous run.
- CI triggers on pushes to `main` and on pull requests targeting `main`; anything else is dispatched
  by hand: `gh workflow run ci.yml --ref <branch>`.

### Longer term

1. When GitHub's hosted image ships Xcode 27, move back to `macos-26` and demote the runner to an
   optional accelerator.
2. Or upgrade the plan to get branch protection back on the private repository.
3. Or dedicate a separate machine to the runner.

---

## 8. Lint

Layer-1 configs (`.swiftlint.yml` and `.swiftformat`) are checked in at the repo root (install `swiftlint` /
`swiftformat` via Homebrew to run locally). `.swiftlint.yml` uses `only_rules` so lint starts with high-signal
structural and safety checks without flooding the repo with formatting noise:

```yaml
file_length: { warning: 1200, error: 2000 }
function_body_length: { warning: 80, error: 150 }
cyclomatic_complexity: { warning: 15, error: 25 }
force_cast: error
force_try: error
todo: warning
```

`HomeViewModel.swift` was split (move-only, 2026-12-14) from about 7,600 lines down to about 910 lines across
19 `HomeViewModel+<Domain>.swift` extensions, clearing both the 2,000-line `error` and 1,200-line `warning`
thresholds.

---

## 9. Metrics

Reviewed quarterly, no live dashboard (it turns into theatre): median change size (target ≤ 250
lines), escaped defects (found in TestFlight or live, falling each quarter) and the size of the largest
file (falling each quarter). Comment counts and lines of output are not measured; they reward padding.
