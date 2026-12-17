# BOKKI Encoder

An iOS video encoder. It re-encodes video to H.265/HEVC, on the device's hardware encoder when the route
allows it and through a software fallback (VLC / FFmpeg) when it does not, and keeps the result playable,
correctly sized and within the bitrate you asked for. Everything happens on the device. The Xcode project
is `TaptionEncoder`; the bundle id is `com.taption.encoder`; the App Store name is **BOKKI Encoder**.

The app is free, with ads and **Stars** (the in-app currency a conversion costs). Star packs of 30, 120 and
300 and a one-time **Unlimited** purchase (no ads, no Stars, a gold theme) are sold in the app; the
products and their rules are in [`docs/release.md`](docs/release.md) §7.

## Shared video engine

Both Xcode projects use the sibling [bokki-encoder-kit](../bokki-encoder-kit) checkout, as do
CAM, Editor and Filter. Put the kit containing `VideoEncoding` and `EncoderOutputPolicy` (core
01.02.00) next to this checkout on development machines and build runners. The old remote
1.0.0 package lacks these APIs. See [app integration and verification](docs/encoder-integration.md).

## Quick start

Xcode **27.1 or newer** on an Apple silicon Mac; the deployment target is iOS 18.0.

```bash
./scripts/verify.sh          # build + the full unit test suite
./scripts/verify.sh --build  # build only, much faster
git config core.hooksPath .githooks   # gate every push on the same script
```

CI runs the same script, so "verified" has exactly one definition. Build flags, simulators, the push
hook, real-device checks and the review standard are in [`docs/development.md`](docs/development.md).

## Layout

```
TaptionEncoder/                 iOS app target
  Core/                         codecs, encoding, video core, media inspection
  Features/                     Home, Preview, Encoding, and the rest of the UI
  Shared/                       design system and shared views
TaptionEncoderLiveActivityExtension/
TaptionEncoderThumbnailExtension/
MacApp/                         native macOS menu-bar app (XcodeGen)
TaptionEncoderTests/            unit tests and media fixtures
Vendor/                         third-party binaries, frameworks and the open-source compliance tooling
design/                         App Store assets and icon proposals (images only)
docs/                           development, release, design system, roadmap
scripts/                        verification and App Store pipelines
DESIGN.md                       the Runway style reference the app's look borrows from
```

## Documentation

One home per topic; the other docs link to it rather than repeat it.

| Doc | Topic |
|---|---|
| [`CLAUDE.md`](CLAUDE.md) | Working rules for AI coding sessions on the maintainer's Mac |
| [`docs/development.md`](docs/development.md) | Build, test, simulators, push hook, working on `main`, review standard and checklist, CI and the runner |
| [`docs/release.md`](docs/release.md) | Release runbook, in-app products, App Store screenshots and creative |
| [`docs/design-system.md`](docs/design-system.md) | Colour, type, spacing, device matrix and usage rules (the app's contract) |
| [`DESIGN.md`](DESIGN.md) | Outside style reference (Runway). Mood only; where it disagrees, `docs/design-system.md` wins |
| [`docs/roadmap.md`](docs/roadmap.md) | What is still open |
| [`Vendor/OpenSourceCompliance/README.md`](Vendor/OpenSourceCompliance/README.md) | Open-source licence compliance and the distribution gate (with `LEGAL_REVIEW_PACKET.md`) |

## Notes

- Preview is a convenience, not a promise. libVLC decodes most containers, but a handful of legacy codecs
  (`RealVideo 1.0/2.0`, `RoQ`, `H.261`, `R210`) have no decoder in it. Encoding runs on FFmpeg and does not
  go through the preview engine, so such a file is not rejected from the queue; the player reports
  "Preview unavailable" rather than spinning. There is deliberately no per-codec pre-flight list: it could
  never be verified against real samples, so it would be a table of guesses that ages badly.
- The repository is private and single-maintainer. Review is an overnight self-review plus an AI pass rather
  than a second human; see `docs/development.md` §4. Nothing internal (notes, tokens, device ids) goes
  into a commit.
