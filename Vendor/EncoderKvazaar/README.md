# EncoderKvazaar

This static iOS library is built from [Kvazaar 2.3.1](https://github.com/ultravideo/kvazaar/tree/v2.3.1). The SHA-256 of the source archive is pinned in build.sh. See [the bundled notice](../../TaptionEncoder/OpenSourceNotices/Kvazaar.txt). The command-line application and optional encryption support are excluded.

Use an existing external build workspace for TMPDIR and the destination. From the repository root, run the following with a fresh output path.

```sh
lockf -k /tmp/bokki-build.lock bash Vendor/EncoderKvazaar/build.sh "$TMPDIR/EncoderKvazaar.xcframework"
```

Compare the generated slices and headers before replacing the tracked xcframework. Its nested module map avoids a collision with the FFmpeg module map. Test device and simulator linking after updates.

For offline builds set `KVZAAR_SOURCE_ARCHIVE` to the original tarball. The
same digest check applies. After extraction, `inject-costs.py` adds the
8-bit arm64 implementations of rectangular SAD, square SSD and 8×8 SATD
in the temporary source tree. Other architectures retain the upstream
implementations. On an Apple silicon Mac the build runs `check-costs.c`
against the original functions before creating the slices. Each function
must match all 4,096 cases, including padded rows, unaligned pointers,
odd widths and extreme differences.

The caller must serialize encoder instances. The frame writer supplies NV12, disables reordering and delayed frames, and passes compressed samples to AVAssetWriter for muxing. This fallback does not decode RAW or replace the normal VideoToolbox path.
