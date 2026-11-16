# BOKKI Encoder

An iOS video encoder. It re-encodes video to H.265/HEVC — on the device's hardware encoder when the
route allows it, and through a software fallback (VLC / FFmpeg) when it does not — and keeps the
result playable, correctly sized, and within the bitrate you asked for. The Xcode project is
`TaptionEncoder`; the bundle id is `com.taption.encoder`.

Published on the App Store as **BOKKI Encoder**. Current version **1.1.15**: build 58 is uploaded,
build 59 is planned to add in-app purchases.

The app is free, with ads and Stars (the in-app currency a conversion costs). Build 59 sells 20 Stars
for $0.99 (+10 bonus on the first Star purchase), 100 Stars for $2.99, and a lifetime unlock for $4.99
(launch price, $7.99 from 2027) that removes ads and makes conversion free of Stars. Product IDs and
the App Store Connect side are in [`docs/release/README.md`](docs/release/README.md) §6.

## Requirements

| | |
|---|---|
| Xcode | **27.1 or newer** |
| iOS deployment target | 18.0 |
| Machine | Apple silicon Mac |

Xcode 27 is not optional. The project uses iOS 27 SDK APIs that do not exist in Xcode 26, and CI
enforces the version with a hard check rather than failing later with an obscure compiler error.

## Build and test

```bash
./scripts/verify.sh          # build + the full unit test suite
./scripts/verify.sh --build  # build only, much faster
```

CI runs the same script, so "verified" has exactly one definition. Three things about this machine
setup are worth knowing before you hit an unexpected wall:

- **`OTHER_SWIFT_FLAGS='$(inherited) -disable-sandbox'` is required.** `swift-plugin-server` is
  blocked by `sandbox-exec` here, which breaks Observation macro expansion. The flag is already in
  `verify.sh`; add it to any manual `xcodebuild` invocation.
- **Pass `-parallel-testing-enabled NO`.** Parallel test clones occasionally stall this suite.
- **Never edit `scripts/verify.sh` while it runs.** bash reads the script as it executes, so the run
  dies with a parse error and leaves its simulator lock behind.

The suite has about 496 tests at 1.1.15 (7 skipped by design); the number to trust is the
`Executed N tests` line `verify.sh` prints. `verify.sh` gives up after 30 minutes.

Paths are configurable, and on the maintainer's Mac they must point at the external work volume,
not the internal disk (see [`CLAUDE.md`](CLAUDE.md)):

| Variable | Default |
|---|---|
| `TAPTION_DERIVED_DATA` | `/tmp/taption-verify` |
| `TAPTION_LOG` | `/tmp/taption-verify.log` |
| `TAPTION_RESULT_BUNDLE` | `/tmp/taption-verify.xcresult` |
| `TMPDIR` | system default (also where the simulator lock lives) |

The raw command, for when you need something `verify.sh` does not do (use your own simulator, not
`verify-local` / `verify-ci`):

```bash
xcodebuild test \
  -project TaptionEncoder.xcodeproj \
  -scheme TaptionEncoder \
  -destination 'platform=iOS Simulator,name=<your simulator>' \
  -parallel-testing-enabled NO \
  OTHER_SWIFT_FLAGS='$(inherited) -disable-sandbox'
```

To gate your own pushes:

```bash
git config core.hooksPath .githooks
```

After that, `git push` runs the build and the tests first and refuses to push on failure. Pushes
whose changes (against the merge-base with `main`) contain no `.swift`, `.plist`, `.pbxproj`,
`.xcprivacy`, `.xcconfig`, `.yml`, `.sh`, `.py` or `.githooks/` file skip automatically. The hook
diffs `HEAD`, so push from the branch you have checked out. `SKIP_VERIFY=1 git push` bypasses it:
a human may use it in an emergency and must say why in the PR; AI sessions never do.

CI runs on a self-hosted runner on the maintainer's Mac, because the hosted `macos-26` image only
has Xcode 26.6. It only works while that Mac and the runner are online; when they are not, jobs
queue instead of failing. Runner security and failure modes: `docs/code-review/README.md` §6.

### Simulators are owned, not shared

The CI runner and the development machine are the same Mac. `verify.sh` therefore gives each caller
its **own** simulator instead of reusing whatever happens to be booted:

| Caller | Simulator |
|---|---|
| CI | `verify-ci` |
| local / pre-push hook | `verify-local` |
| a third concurrent run | `TAPTION_SIMULATOR_NAME=verify-2 ./scripts/verify.sh` |

`verify-ci` and `verify-local` belong to `verify.sh` alone. Other projects and ad-hoc test runs must
use a simulator of their own: a second `xcodebuild test` on the same device kills the first run's
test host.

Claiming the same name twice fails loudly with the holder's pid rather than letting the two runs kill
each other's test host. Each run also erases its device first, which removes a class of failures that
only appeared in full-suite runs.

Concurrent runs are **safe but not free** — the suite is video-encode bound, so CI alone takes ~170 s
while CI plus a local run takes ~1200 s. Serialize by default.

### On a real device

T1 changes need a real-device check. Things that differ from the simulator:

- Tests that grep the source tree (`hostCheckoutContractTestNames`) are excluded on a device,
  because `#filePath` points at the host checkout.
- `/tmp` on the device is not the app's sandbox temp; use `NSTemporaryDirectory()`.
- `idevicescreenshot` and `devicectl` cannot take a screenshot here; render on the device with
  `PhoneUIRenderTests` and copy the result off with `devicectl device copy from`.

### Retired proof suites

34 tests need 57 real-world sample videos. Those samples were deliberately removed from the
repository to keep it source-only, so those tests are excluded by name. To run them:

```bash
./scripts/restore-retired-samples.sh          # restore the real samples from git history
./scripts/verify.sh                           # default suite + retired proofs
./scripts/restore-retired-samples.sh --clean  # undo
```

The samples are restored from git history rather than generated: the tests exist to prove the app
reads formats it did not write, and synthetic fixtures would not be evidence. See
`docs/code-review/README.md` §5.7.

## Layout

```
TaptionEncoder/                 app target
  Core/                         codecs, encoding, video core, media inspection
  Features/                     Home, Preview, Encoding, and the rest of the UI
  Shared/                       design system and shared views
TaptionEncoderLiveActivityExtension/
TaptionEncoderThumbnailExtension/
TaptionEncoderTests/            unit tests and media fixtures
Vendor/                         third-party binaries and frameworks
design/                         design system spec and App Store assets
docs/                           code review standard, design system, release runbook, archive
scripts/                        verification and App Store pipelines
```

## Documentation

One home per topic; the other docs link to it rather than repeat it.

| Doc | Topic |
|---|---|
| [`README.md`](README.md) | What the app is; build, test, simulators, the push hook (this file) |
| [`CLAUDE.md`](CLAUDE.md) | Working rules for AI coding sessions on this machine |
| [`CONTRIBUTING.md`](CONTRIBUTING.md) | Branches, commits, PR size, cooldown, stacked PRs, merging (中文) |
| [`.github/pull_request_template.md`](.github/pull_request_template.md) | The PR description every PR fills in (中文) |
| [`docs/code-review/README.md`](docs/code-review/README.md) | Review standard: risk tiers, gates, what must be blocked, CI and runner (中文) |
| [`docs/code-review/checklist.md`](docs/code-review/checklist.md) | The review checklist (中文) |
| [`docs/release/README.md`](docs/release/README.md) | Release runbook: version bump to App Store review, in-app purchase products |
| [`docs/design-system/README.md`](docs/design-system/README.md) | Design tokens, device matrix and usage rules |
| [`design/README.md`](design/README.md) | Index of the home-screen design material |
| [`design/ui-redesign.md`](design/ui-redesign.md) | Home-screen redesign proposal (prototype: `design/prototype.html`) |
| [`design/ui-proposal.md`](design/ui-proposal.md) | Earlier home-screen simplification proposal (한국어) |
| [`design/appstore/duo/README.md`](design/appstore/duo/README.md) | iPhone Duo screenshot sizes and the capture/upload pipeline |
| [`Vendor/OpenSourceCompliance/README.md`](Vendor/OpenSourceCompliance/README.md) | Open-source licence compliance and the distribution gate (with `LEGAL_REVIEW_PACKET.md`) |
| [`docs/archive/`](docs/archive/) | Historical snapshots, kept for the record; not current rules |

## Notes

- Preview is a convenience, not a promise. libVLC decodes most containers, but a handful of legacy
  codecs (`RealVideo 1.0/2.0`, `RoQ`, `H.261`, `R210`) have no decoder in it. Encoding runs on
  FFmpeg and does not go through the preview engine, so such a file is not rejected from the queue;
  the player reports "Preview unavailable" rather than spinning. There is deliberately no per-codec
  pre-flight list — it could never be verified against real samples, so it would be a table of
  guesses that ages badly.
- The repository is public and single-maintainer. Review is a 24-hour self-review plus an AI pass
  rather than a second human; see `docs/code-review/README.md` for how that is enforced. Nothing
  internal (notes, tokens, device ids) goes into a commit.
