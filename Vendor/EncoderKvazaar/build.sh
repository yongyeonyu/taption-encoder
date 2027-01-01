#!/bin/bash
set -euo pipefail
: "${TMPDIR:?use the external build volume}"
# Run under the shared build lock. Keep the checked-in archive untouched for comparison.
[[ $# == 1 && "$1" == /Volumes/* && "$1" == *.xcframework && ! -e "$1" ]] || {
  echo "Pass an unused absolute .xcframework output path on the mounted work volume." >&2
  exit 1
}
output="$1"
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "$TMPDIR/kvz.XXXXXXXX")
cd "$work"
if [[ -n "${KVZAAR_SOURCE_ARCHIVE:-}" ]]; then
  cp "$KVZAAR_SOURCE_ARCHIVE" kv.tgz
else
  curl -fsSL https://codeload.github.com/ultravideo/kvazaar/tar.gz/refs/tags/v2.3.1 -o kv.tgz
fi
echo 'c5a1699d0bd50bc6bdba485b3438a5681a43d7b2c4fd6311a144740bfa59c9cc  kv.tgz' | shasum -a 256 -c -
tar xzf kv.tgz
src="$work/kvazaar-2.3.1/src"
python3 "$here/inject-costs.py" "$src/strategies/generic/picture-generic.c"
cp "$here/arm-costs.h" "$src/strategies/generic/"
if [[ $(uname -m) == arm64 ]]; then
  xcrun --sdk macosx clang -std=c11 -O3 -I"$work" "$here/check-costs.c" -o check-costs
  ./check-costs
fi
mkdir -p headers/EncoderKvazaar
cp "$src/kvazaar.h" headers/EncoderKvazaar/
echo 'module EncoderKvazaar { header "kvazaar.h" export * }' > headers/EncoderKvazaar/module.modulemap
for triple in arm64-apple-ios18.0 arm64-apple-ios18.0-simulator x86_64-apple-ios18.0-simulator; do
  sdk=iphoneos
  case "$triple" in *simulator) sdk=iphonesimulator;; esac
  mkdir "$work/$triple"
  cd "$work/$triple"
  files=()
  for f in "$src"/*.c "$src"/extras/libmd5.c "$src"/strategies/*.c "$src"/strategies/*/*.c; do
    case "$f" in */cli.c|*/encmain.c|*/yuv_io.c) continue;; esac
    files+=("$f")
  done
  xcrun --sdk "$sdk" clang -target "$triple" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" -std=gnu11 -O3 -DNDEBUG -DKVZ_STATIC_LIB -I"$src" -c "${files[@]}"
  xcrun libtool -static -o libEncoderKvazaar.a ./*.o
done
cd "$work"
mkdir sim
xcrun lipo -create *-simulator/*.a -output sim/libEncoderKvazaar.a
xcodebuild -create-xcframework -library arm64-apple-ios18.0/libEncoderKvazaar.a -headers headers -library sim/libEncoderKvazaar.a -headers headers -output "$output"
