# bokki-encoder-kit

The encoder core shared by **BOKKI Editor**, **BOKKI Encoder** and **FINALiER**.

The three apps each kept their own copy of the same decisions about the hardware encoder, and two of them kept
the same lossless re-wrap routine word for word. This package is the one copy.

| Piece | What it is | Where it came from |
|---|---|---|
| `EncoderCoreVersion.current` | One version string the three apps read | new |
| `EncoderPerformanceHints` | The offline hardware-encode speed settings | BOKKI Encoder `TaptionHEVCWriterPerformanceHints` → FINALiER `HardwareVideoEncoder` → BOKKI Editor `EncoderEngineHints` |
| `EncoderProfile` | HEVC Main / Main 10 / H.264 High, and when 10 bits are needed | the same rule in all three |
| `LosslessCopy` | Stream copy of a whole file, timescales kept | BOKKI Editor `Remuxer`, BOKKI Encoder `TaptionLosslessCopyExecutor` |

## Rules

- **No dependencies.** AVFoundation and VideoToolbox only. No UI, no app types, no logging, no localised text:
  an app turns `LosslessCopy.Failure` into its own message.
- **Version 01.00.00 changes no output.** It holds what the apps already did. Bitrate, keyframe interval and
  frame reordering still differ between the apps and stay with each app; making those one is a decision about
  quality and speed, not a refactor.
- Raise `EncoderCoreVersion.current` when a decision here changes what an encode produces or how a copy is
  written, and tag the commit with the same number, as `finalier-kit` does.

## Use

A sibling checkout, like `finalier-kit`:

```swift
.package(path: "../bokki-encoder-kit")
// …
.product(name: "BokkiEncoderCore", package: "bokki-encoder-kit")
```

## Test

```bash
xcodebuild test -scheme BokkiEncoderKit -destination 'platform=macOS' OTHER_SWIFT_FLAGS="-disable-sandbox"
```

`swift test` is blocked at the manifest stage on the development Mac (sandbox), so use `xcodebuild`.
