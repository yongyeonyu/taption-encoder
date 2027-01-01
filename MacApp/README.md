# BOKKI Encoder for Mac (menu bar app)

Drop videos or folders onto the menu bar popover, or click to choose them. Folder imports include supported videos
in nested directories. Drag a waiting video onto another waiting row to change priority.
The queue grows to 320 points and then scrolls. Duplicate file URLs are ignored.
Finder's Services menu also accepts videos and folders through “BOKKI Encoder로 인코딩”.
This prepares the queue. Press Convert to start and use Stars.

Automatic saving puts individual files beside the source and folder imports in a new sibling
named <folder>_BOKKI, preserving subdirectories. Existing results receive a numeric suffix.
Grant access to the parent directory if prompted. Use the Photos picker for library videos
to save to Photos, without inferring album membership from a file URL. A manually selected
destination overrides these rules until automatic saving is selected again.
For file destinations, the working movie is written beside the result with a hidden
unique name. Capacity checks therefore use the destination volume. A successful
conversion renames the working file. Cancellation or failure removes it.

Click the summary to expand or collapse the settings. The default remains H.265 at original quality in MP4.
The Mac also offers H.264 for eligible native 8-bit SDR sources and MOV output. For HDR, 10-bit or unsupported
H.264 routes, use H.265. Source, 4K, 1440p, 1080p, 720p and 480p use the same resolution presets as iOS.
Standard sizes appear first. Quick Settings groups iPhone and iPad models by resolution. Odd display dimensions 1125 and 1179 round down to 1124 and 1178 for video.
A fixed preset follows the orientation of each video and fits the entire image in the selected frame.
The batch uses the settings selected when Convert was pressed.

- Separate Xcode project, generated from `project.yml` with `xcodegen generate`. The iOS project is untouched.
- Shares the iOS app's engine (`TaptionEncoder/Core`, minus `Background/` and the AdMob files), Stars and
  purchases (`TaptionEncoder/App/Stars.swift`, `Purchases.swift`). Same bundle id, so purchases are shared.
- Free conversions debit one Star per video. Cancellation and failure report a return only after a
  successful refund. Unlimited conversions neither debit nor refund Stars.
- Needs the `macos-arm64` slice of `Vendor/FFmpegLGPLDecodeBridge` (built by its script).

Build (work volume, see `CLAUDE.md`):

```bash
W=/Volumes/TaptionEncoderWork2
mount | grep -q "on $W (" || exit 1
export TMPDIR="$W/tmp/"
lockf -k /tmp/bokki-build.lock xcodebuild -jobs 1 -project MacApp/BOKKIEncoderMac.xcodeproj -scheme BOKKIEncoderMac -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath $W/tmp/mac/dd CODE_SIGNING_ALLOWED=NO "OTHER_SWIFT_FLAGS=\$(inherited) -DBOKKI_MAC_APP -disable-sandbox" build
```

Debug-only launch arguments:

- `--bokki-convert-on-launch <file> [...] --taption-debug-pro` converts without the popover and prints `BOKKI_RESULT` lines.
- `--bokki-preview-window [--bokki-preview-store]` shows the popover with sample rows in a window, for screenshots.

An unsigned debug run is not sandboxed and writes to the real `~/Library` (Star wallet key `com.taption.encoder.stars`,
`Application Support/TaptionEncoder`, the `com.taption.encoder` defaults). Remove them after testing.

## Isolated settings check

Build Debug with a separate bundle ID, then run the script below with ffmpeg and ffprobe on PATH.
The check uses generated files, a fake wallet and a separate pending-save manifest. It sends clicks only
to its own test popover. Its first output line is the temporary folder containing logs and screenshots.

```bash
W=/Volumes/TaptionEncoderWork2
mount | grep -q "on $W (" || exit 1
export TMPDIR="$W/tmp/"
D="$W/tmp/mac-settings-check"
lockf -k /tmp/bokki-build.lock nice -n 15 xcodebuild -project MacApp/BOKKIEncoderMac.xcodeproj \
  -scheme BOKKIEncoderMac -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$D/dd" -jobs 1 -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO \
  PRODUCT_BUNDLE_IDENTIFIER=com.bokki.encoder.settingscheck \
  'OTHER_SWIFT_FLAGS=$(inherited) -DBOKKI_MAC_APP -disable-sandbox' build
nice -n 15 bash MacApp/Tests/check-settings.sh "$D/dd/Build/Products/Debug/BOKKI Encoder.app" "$D"
nice -n 15 python3 MacApp/Tests/check-media-output.py "$D/dd/Build/Products/Debug/BOKKI Encoder.app" "$D"
```

The media check requires FFmpeg and ffprobe. It compares decoded portrait pictures,
the duration of a silent video with longer subtitles and an AMR to AAC conversion.
The portrait fixture contains colour tags on synthetic pixels. Use actual HDR footage
to judge colour fidelity.
