# bokki-encoder-kit

Shared Swift package for Encoder (iOS and Mac), Editor, Filter and CAM. FINALiER also consumes the original APIs.
Chart sends look selections to Filter and does not need a video encoder.

## 01.02.00

- Use `VideoEncoding.captureFields` for bounded, duplicate-safe CAM JSON. Use `renderedCameraMetadata` for a single rendered input. It rejects conflicting captures, removes original-only flags and preserves independent QR and lens markers. The default limit is 65,536 UTF-8 bytes. Filter passes 16,384.
- Keep metadata unchanged for cuts from one source. A montage cannot inherit a clip-level recipe.
- `LosslessCopy.finishTransfer` drains a started AVAssetReader/Writer session, including cuts with copied video and mixed audio. On failure it stops both sides. The caller owns the temporary output and publishes it only after completion.

## 01.01.00

- `VideoEncoding.compression` and `offlineInput` build H.264/HEVC settings and offline writer inputs with the caller's transform and clock. Keep the bitrate, GOP, real-time capture policy and fallback ladder in the app. Never apply offline speed hints to live capture.
- `EncoderOutputPolicy` provides MOV/MP4 types, dimensions and rational NTSC frame durations. Integral frame clocks can be specialized by the caller.
- `VideoEncoding.renderedMetadata` clears the editable CAM recipe on rendered frames while retaining the independent look and calibration markers.
- `LosslessCopy.copy` stages output beside the destination and refuses to replace existing files. For an unchanged whole movie, `preservesOriginalContainer: true` preserves every byte for recognized matching brands (QuickTime, isom, mp41, mp42). This includes all metadata and tracks. Only enable it when that is intended. A different or unknown brand uses AVFoundation stream copy, which can change edit lists and unsupported tags. Timed metadata is opt-in for MOV rewraps.
- `EncoderProfile`, `EncoderPerformanceHints` and `EncoderCoreVersion` remain source compatible.

## Rules

- **No dependencies.** AVFoundation and VideoToolbox only. No UI, no app types, no logging, no localised text:
  an app turns `LosslessCopy.Failure` into its own message.
- **Version 01.00.00** was the baseline. Bitrate, keyframe interval and
  frame reordering still differ between the apps and stay with each app; making those one is a decision about
  quality and speed, not a refactor.
- Raise `EncoderCoreVersion.current` when a decision here changes what an encode produces or how a copy is
  written, and tag the commit with the same number, as `finalier-kit` does.

## Use

From an app checked out alongside `BOKKI Encoder`, use the package in the Encoder repository.

```swift
.package(path: "../BOKKI Encoder/Packages/bokki-encoder-kit")
// …
.product(name: "BokkiEncoderCore", package: "bokki-encoder-kit")
```

## Test

From the Encoder repository root on macOS, set `TMPDIR` to a directory on the build volume and run

```bash
swift test --package-path Packages/bokki-encoder-kit --scratch-path "$TMPDIR/bokki-core" --jobs 1
```

See [the integration checks](../../docs/encoder-integration.md) for media verification.
