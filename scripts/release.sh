#!/bin/bash
# Release pipeline: push (through the verify hook) -> archive -> export -> IPA check -> upload.
# See docs/release.md §3–6 for what each step does and why.
#
# Usage:
#   WORK=/path/to/work/volume scripts/release.sh [--skip-push] [--upload]
#   WORK=/path/to/work/volume scripts/release.sh --upload-only
#
# Without --upload the script stops after the IPA check. Uploading to App Store Connect is
# outward-facing and needs the owner's OK each time, so it is never the default. --upload-only
# uploads the IPA an earlier run already exported and checked, without building again.
# --upload and --upload-only need ASC_API_KEY and ASC_API_ISSUER in the environment (docs/release.md §1).
#
# Everything the run produces goes under $WORK/release/<version>-<build>/: the archive, the export,
# and one log per step. Nothing is written inside the repository.

set -u
cd "$(dirname "$0")/.." || exit 1
REPO=$(pwd)

PUSH=1
UPLOAD=0
ONLY_UPLOAD=0
for arg in "$@"; do
  case "$arg" in
    --skip-push) PUSH=0 ;;
    --upload) UPLOAD=1 ;;
    --upload-only) UPLOAD=1; ONLY_UPLOAD=1 ;;
    -h|--help) sed -n 2,15p "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

: "${WORK:?set WORK to the work volume (never the internal disk)}"
[ -d "$WORK" ] || { echo "WORK does not exist: $WORK" >&2; exit 2; }
if [ "$UPLOAD" = 1 ]; then
  : "${ASC_API_KEY:?--upload needs ASC_API_KEY}"
  : "${ASC_API_ISSUER:?--upload needs ASC_API_ISSUER}"
fi

PBX=TaptionEncoder.xcodeproj/project.pbxproj
setting() { grep -m1 "$1 = " "$PBX" | sed -E "s/.*$1 = ([^;]+);.*/\1/"; }
VERSION=$(setting MARKETING_VERSION)
BUILD=$(setting CURRENT_PROJECT_VERSION)
TEAM=$(setting DEVELOPMENT_TEAM)
BUNDLE_ID=com.taption.encoder
[ -n "$VERSION" ] && [ -n "$BUILD" ] && [ -n "$TEAM" ] || { echo "could not read version, build or team from $PBX" >&2; exit 1; }

R="$WORK/release/$VERSION-$BUILD"
mkdir -p "$R" "$WORK/tmp"
export TMPDIR="$WORK/tmp/"

step() { echo "== $1 $(date +%H:%M)"; }
echo "release $BUNDLE_ID $VERSION ($BUILD) -> $R"
IPA="$R/export/Taption Encoder.ipa"

upload() {
  step upload
  [ -f "$IPA" ] || { echo "no IPA at $IPA" >&2; exit 1; }
  xcrun altool --upload-app -f "$IPA" -t ios --apiKey "$ASC_API_KEY" --apiIssuer "$ASC_API_ISSUER" > "$R/upload.log" 2>&1
  rc=$?
  grep -iE "UPLOAD SUCCEEDED|Delivery UUID|error" "$R/upload.log" | head -5
  echo "upload rc $rc"
  exit $rc
}
[ "$ONLY_UPLOAD" = 1 ] && upload

if [ "$PUSH" = 1 ]; then
  step push
  TAPTION_DERIVED_DATA="$WORK/DerivedData/verify" TAPTION_LOG="$WORK/tmp/verify-release.log" \
  TAPTION_RESULT_BUNDLE="$WORK/tmp/verify-release.xcresult" \
    git -c credential.helper= -c credential.helper='!gh auth git-credential' push origin main > "$R/push.log" 2>&1 \
    || { echo "PUSH FAILED"; grep -E "Executed [0-9]+ tests|error: -\[" "$R/push.log" | tail -4 | cut -c1-200; exit 1; }
  grep -E "Executed [0-9]+ tests" "$R/push.log" | tail -1
  rm -rf "$WORK/DerivedData/verify" "$WORK/tmp/verify-release.xcresult"
fi

[ -z "$(git status --porcelain)" ] || { echo "working tree is not clean; commit first" >&2; exit 1; }
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "HEAD is not origin/main; push first" >&2; exit 1; }

step archive
rm -rf "$R/TaptionEncoder.xcarchive"
xcodebuild archive -project TaptionEncoder.xcodeproj -scheme TaptionEncoder -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$R/TaptionEncoder.xcarchive" -derivedDataPath "$R/dd" \
  -allowProvisioningUpdates -skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO \
  OTHER_SWIFT_FLAGS='$(inherited) -disable-sandbox' > "$R/archive.log" 2>&1 \
  || { echo "ARCHIVE FAILED"; grep "error:" "$R/archive.log" | sort -u | head; exit 1; }

step export
sed "s/__TEAM_ID__/$TEAM/" "$REPO/scripts/ExportOptions.plist" > "$R/ExportOptions.plist"
rm -rf "$R/export"
xcodebuild -exportArchive -archivePath "$R/TaptionEncoder.xcarchive" -exportOptionsPlist "$R/ExportOptions.plist" \
  -exportPath "$R/export" -allowProvisioningUpdates > "$R/export.log" 2>&1 \
  || { echo "EXPORT FAILED"; tail -5 "$R/export.log"; exit 1; }

step check
C="$WORK/tmp/ipacheck"
rm -rf "$C"; unzip -q "$IPA" -d "$C" || { echo "IPA CHECK FAILED: cannot unzip"; exit 1; }
A="$C/Payload/Taption Encoder.app"
plist() { /usr/libexec/PlistBuddy -c "Print:$1" "$2" 2>/dev/null; }
V=$(plist CFBundleShortVersionString "$A/Info.plist")
B=$(plist CFBundleVersion "$A/Info.plist")
ID=$(plist CFBundleIdentifier "$A/Info.plist")
K=$(plist POSTHOG_API_KEY "$A/Info.plist" | cut -c1-4)
EXT=$(for p in "$A"/PlugIns/*.appex; do plist CFBundleVersion "$p/Info.plist"; done | sort -u | tr '\n' ' ')
rm -rf "$C"
echo "app $ID $V ($B) ext builds: $EXT posthog key prefix: $K"
[ "$V" = "$VERSION" ] && [ "$B" = "$BUILD" ] && [ "$ID" = "$BUNDLE_ID" ] && [ "$EXT" = "$BUILD " ] && [ "$K" = "phc_" ] \
  || { echo "IPA CHECK FAILED"; exit 1; }

if [ "$UPLOAD" = 0 ]; then
  echo "IPA ready: $IPA (not uploaded; run with --upload-only once the owner has said OK)"
  exit 0
fi
upload
