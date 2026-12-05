# BOKKI Encoder for Mac (menu bar app)

A native macOS app that lives in the menu bar: a small icon opens a compact popover where videos are dropped,
converted to H.265 MP4 and saved to `~/Movies/BOKKI Encoder`. It replaces running the iPad app on a Mac.

- Separate Xcode project, generated from `project.yml` with `xcodegen generate`. The iOS project is untouched.
- Shares the iOS app's engine (`TaptionEncoder/Core`, minus `Background/` and the AdMob files), Stars and
  purchases (`TaptionEncoder/App/Stars.swift`, `Purchases.swift`). Same bundle id, so purchases are shared.
- No ads and no rewarded Star: Stars come from the first-install bonus and purchases. One video uses one Star,
  refunded when the conversion fails or is cancelled.
- Needs the `macos-arm64` slice of `Vendor/FFmpegLGPLDecodeBridge` (built by its script).

Build (work volume, see `CLAUDE.md`):

```bash
W=/Volumes/TaptionEncoderWork2
xcodebuild -project MacApp/BOKKIEncoderMac.xcodeproj -scheme BOKKIEncoderMac -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath $W/tmp/mac/dd CODE_SIGNING_ALLOWED=NO "OTHER_SWIFT_FLAGS=\$(inherited) -DBOKKI_MAC_APP -disable-sandbox" build
```

Debug-only launch arguments:

- `--bokki-convert-on-launch <file> [...] --taption-debug-pro` converts without the popover and prints `BOKKI_RESULT` lines.
- `--bokki-preview-window [--bokki-preview-store]` shows the popover with sample rows in a window, for screenshots.

An unsigned debug run is not sandboxed and writes to the real `~/Library` (Star wallet key `com.taption.encoder.stars`,
`Application Support/TaptionEncoder`, the `com.taption.encoder` defaults). Remove them after testing.
