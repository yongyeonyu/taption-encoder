# Release runbook

How a build gets from `main` to App Store review, plus the App Store assets and in-app products that
go with it. The workflow rules (verify, push hook, commits) are in [`development.md`](development.md);
what is still open is in [`roadmap.md`](roadmap.md).

**Every outward-facing step — archive for distribution, upload, editing the App Store Connect record,
submitting for review — needs the owner's explicit OK each time.** A previous OK does not carry over.

Build products go on the work volume, not the internal disk (see [`CLAUDE.md`](../CLAUDE.md)); the
commands below use `WORK=/Volumes/TaptionEncoderWork2`. The App Store Connect app id is `6780777838`,
the bundle id `com.taption.encoder`, the team `4FWG8XXYM7`.

---

## Build 75

On 2027-01-01 KST, iOS and macOS 1.2.3 replaced build 74 with 75 in their
existing review drafts. Both uploads were valid. App Store Connect confirmed
`WAITING_FOR_REVIEW` and `AFTER_APPROVAL` for both platforms. iPhone and iPad
share the iOS submission. The Apple silicon Mac app has its own review.

After approval, verify the public version separately on each storefront
device family. Until then, keep 1.2.2 (72) as the last confirmed public release.
The submitted metadata includes the Korean privacy URL
`https://bokkiyaw.com/ko/privacy/encoder/`, release notes in 18 locales and
Korean previews for ko with English previews elsewhere.

## 1. What a release touches

| Surface | Where | Count |
|---|---|---|
| `MARKETING_VERSION` | `TaptionEncoder.xcodeproj/project.pbxproj` | 8 |
| `CURRENT_PROJECT_VERSION` | same file | 8 |
| `CFBundleShortVersionString` / `CFBundleVersion` | 3 × `Info.plist`, indirected | 0 edits |

The eight are the project-level Debug/Release pair plus Debug/Release for each of the three targets.
The `Info.plist` files read `$(MARKETING_VERSION)` and `$(CURRENT_PROJECT_VERSION)`, so they are never
edited by hand, and a partial bump silently produces an archive whose extensions disagree with the app.
Bump all sixteen lines or none:

```bash
grep -c "MARKETING_VERSION = <version>;"      TaptionEncoder.xcodeproj/project.pbxproj   # expect 8
grep -c "CURRENT_PROJECT_VERSION = <build>;"  TaptionEncoder.xcodeproj/project.pbxproj   # expect 8
```

## 2. Check App Store Connect before bumping

### Next release: Korean privacy policy URL

- [ ] When the next iOS/macOS version record is created, change the **Korean** App Store Connect
  privacy policy URL for Encoder (app id `6780777838`) to
  `https://bokkiyaw.com/ko/privacy/encoder/`. The owner requested this explicitly; the current
  published version's privacy policy URL is locked until a new version is created.
- [ ] Verify that the Korean URL opens the intended policy, re-read the saved Korean localization
  in App Store Connect, and record the result before review submission. Keep other locales' URLs
  as they are unless separately reviewed and requested.

A version record may already exist (an earlier version once sat in `PREPARE_FOR_SUBMISSION` with no
build, no `whatsNew` and stale review notes). If one exists, `CFBundleShortVersionString` has to equal
that string exactly or the upload will not attach to it: the version is not free to choose.

`scripts/upload-appstore-screenshots.py` exposes `token()`, `call()`, `find_app()` and
`editable_version()`; import it rather than rewriting the JWT signing. It needs `ASC_API_KEY` and
`ASC_API_ISSUER` in the environment and the key at `~/.appstoreconnect/private_keys/AuthKey_<ASC_API_KEY>.p8`.

```text
GET /v1/apps/6780777838/appStoreVersions?fields[appStoreVersions]=versionString,appStoreState
```

## 3. Bump, verify, push

A version bump is **T3**: two constants, nothing reachable at runtime. Keep it its own commit so that
stays true. Push through the verify hook (see `development.md` §3). A verify that times out with no
failed test is machine load, not the change.

### The scripted pipeline

[`scripts/release.sh`](../scripts/release.sh) runs §3–5 in one go: push through the verify hook,
archive, export with [`scripts/ExportOptions.plist`](../scripts/ExportOptions.plist) (the team id is
filled in from the project), then the IPA check. It reads the version and build from the project and
writes everything under `$WORK/release/<version>-<build>/`, one log per step. It refuses to archive a
dirty tree or a `HEAD` that is not `origin/main`.

```bash
WORK=/Volumes/TaptionEncoderWork2 scripts/release.sh                 # push, archive, export, check
WORK=/Volumes/TaptionEncoderWork2 scripts/release.sh --skip-push     # already pushed
WORK=/Volumes/TaptionEncoderWork2 scripts/release.sh --upload-only   # §6, after the owner's OK
```

It never uploads unless asked: `--upload` (after the check) or `--upload-only` (an IPA already
checked) are the only ways, and both need the owner's OK for that build. The sections below are what
the script does, for when a step has to be run or debugged by hand.

## 4. Archive and export

**Pin `-derivedDataPath`.** `prepare_relink_materials.sh` needs the release object files, the
`LinkFileList`, the dependency info and the `xcactivitylog`, which only exist under a DerivedData tree
you can name afterwards.

```bash
xcodebuild archive \
  -project TaptionEncoder.xcodeproj -scheme TaptionEncoder -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath  "$WORK/release/<version>/TaptionEncoder.xcarchive" \
  -derivedDataPath "$WORK/release/<version>/dd" \
  -allowProvisioningUpdates -skipPackagePluginValidation \
  COMPILER_INDEX_STORE_ENABLE=NO \
  OTHER_SWIFT_FLAGS='$(inherited) -disable-sandbox'

xcodebuild -exportArchive \
  -archivePath "$WORK/release/<version>/TaptionEncoder.xcarchive" \
  -exportOptionsPlist "$WORK/release/<version>/ExportOptions.plist" \
  -exportPath "$WORK/release/<version>/export" -allowProvisioningUpdates
```

[`scripts/ExportOptions.plist`](../scripts/ExportOptions.plist) holds the settings that work. Its team id is
the placeholder `__TEAM_ID__`; `release.sh` fills it in, so replace it by hand when exporting without the script.

`manageAppVersionAndBuildNumber` must be **false**; with it true, Xcode may renumber the build and the
archive you validated is no longer the build you shipped.

Archive plus export takes about 5–8 minutes on a quiet machine. The export directory holds
`Taption Encoder.ipa`, `DistributionSummary.plist`, `ExportOptions.plist` and `Packaging.log`.

**`-exportArchive` on Xcode 27.1 does not produce `App Thinning Size Report.txt`.** The report now
exists only in Xcode Organizer for an uploaded build, and the open-source gate (§10) requires it.

## 5. Verify the IPA

```bash
unzip -q "export/Taption Encoder.ipa" -d "$WORK/tmp/ipacheck"
A="$WORK/tmp/ipacheck/Payload/Taption Encoder.app"
/usr/libexec/PlistBuddy -c "Print:CFBundleShortVersionString" "$A/Info.plist"
/usr/libexec/PlistBuddy -c "Print:CFBundleVersion"            "$A/Info.plist"
/usr/libexec/PlistBuddy -c "Print:CFBundleIdentifier"         "$A/Info.plist"
for p in "$A"/PlugIns/*.appex; do /usr/libexec/PlistBuddy -c "Print:CFBundleVersion" "$p/Info.plist"; done
/usr/libexec/PlistBuddy -c "Print:POSTHOG_API_KEY" "$A/Info.plist" | cut -c1-4    # expect phc_
```

Expect the marketing version, the build number on the app **and every extension**, and
`com.taption.encoder`. The real PostHog key comes from the gitignored `Config/PostHog.local.xcconfig`;
a missing prefix means an archive built without it. `DistributionSummary.plist` is the second opinion.

## 6. Upload

```bash
xcrun altool --upload-app -f "export/Taption Encoder.ipa" -t ios \
  --apiKey "$ASC_API_KEY" --apiIssuer "$ASC_API_ISSUER"
```

`altool` is found with `xcrun --find altool`; a bare `altool` does not resolve. Success prints a
delivery UUID, which **is** the build id in the API. An `ERROR … CDUploaderStateInfoResumeFilePath`
line followed by `UPLOAD SUCCEEDED with no errors` is harmless. Processing takes a few minutes; poll
rather than guess:

```text
GET /v1/builds?filter[app]=<app id>&filter[version]=<build>&fields[builds]=version,processingState
```

until `processingState = VALID`.

## 7. Fill the record

In this order. Most of it is **per localization**: a set or text written to `en-US` does not appear in `ko`.

| Edit | Call | Note |
|---|---|---|
| Attach the build | `PATCH /v1/appStoreVersions/{id}/relationships/build` | body `{"data":{"type":"builds","id":…}}` |
| What's New | `PATCH /v1/appStoreVersionLocalizations/{id}` | one call per locale |
| Review notes | `PATCH /v1/appStoreReviewDetails/{id}` | keep the previous release line, prepend the new one |
| Screenshots | §8 | `scripts/replace-appstore-screenshots.py` |
| Header / search-result creative | §8 | uploaded in the web UI |

**Write What's New from a feature diff against the previous release's build commit, not from the last
few commits.** A released version's `whatsNew` answers `409 STATE_ERROR`, so a wrong note stays until
the next version. Check scope by presence: `git show <previous build commit>:<file> | grep <symbol>`;
zero hits means the feature is new in this release.

**A relationship `PATCH` answers `204 No Content`.** That is success; checking only for 200/201 makes an
attached build look failed.

### In-app purchases

The app is free with ads and Stars (the currency a conversion costs).

| Product ID | Type | Price |
|---|---|---|
| `com.taption.encoder.stars.30` | consumable | 30 Stars, $0.99 |
| `com.taption.encoder.stars.120` | consumable | 120 Stars, $2.99 (25% less per Star than the 30 pack) |
| `com.taption.encoder.stars.300` | consumable | 300 Stars, $4.99 (50% less per Star than the 30 pack) |
| `com.taption.encoder.unlock.lifetime` | non-consumable | Unlimited, $9.99: removes ads, conversion is free of Stars, gold theme |

- The first Star purchase of any pack adds 10 bonus Stars.
- **Refunds:** there is no refund request in the app (owner's decision, 2026-11-18); users ask Apple
  (reportaproblem.apple.com). When Apple refunds, the app removes only that pack's unused Stars, oldest
  pack first and never below zero. A refunded Unlimited turns ads back on.
- **Restore Purchases** restores Unlimited only; Star packs are consumables.
- A "Get Stars" promotion opens once a day at launch (never for Unlimited owners) and from the Star badge.
- The Store sheet suppresses app-open ads while it is on screen, with a 20-second grace after it closes.
- Products must exist in App Store Connect before the build that uses them is reviewed, and first-time
  in-app purchases are submitted **together with an app version**. The review notes say where the Store
  sheet and Restore Purchases are.
- Selling requires the Paid Applications agreement, which depends on the owner's business registration.
- The API cannot add first-time in-app purchases to a submission; the owner does that in the web UI.
- The earlier `stars.10`, `.50` and `.100` products were deleted on 2026-11-18. Their ids cannot be reused.
- The "Save N%" label in the Store is computed from the real storefront prices, so it can differ from the
  US figures above (in KRW the 120 pack showed 25% and the 300 pack 30%).

### Name, seller and brand

Decided by the owner on 2026-11-18.

- The app name stays **BOKKI Encoder** and the bundle id stays `com.taption.encoder` (an id cannot change on
  a record already for sale).
- The owner is a sole proprietor, so the Apple account stays individual and the App Store seller name is the
  owner's legal personal name. A company as seller needs an organization account (a legal entity with a
  D-U-N-S number). No account conversion, app transfer or team-id change is planned.
- The BOKKIYAW brand is carried by the copyright line (`© 2026 BOKKIYAW`), the metadata and the homepage (a
  separate repository; the support address is `bokki@bokkiyaw.com`).

---

## 8. App Store assets

### Screenshots

Display types in use, and what App Store Connect accepts:

| Display type | Sizes used | Per locale |
|---|---|---|
| `APP_IPHONE_65` | 1242 × 2688 (or 1284 × 2778) | 6 |
| `APP_IPAD_PRO_3GEN_129` | 2064 × 2752 or 2048 × 2732 portrait | 6 |
| `APP_IPHONE_DUO` | inner 2007 × 2853, outer 1398 × 2034, both portrait, one set | 2, en-US and ko only |

- A set holds at most 10 screenshots and is **per localization**.
- A larger set is scaled for smaller devices, so no 6.1" set is needed; **delete stale small sets**
  rather than leaving old art on the most common phones. Observed 2026-11-23: App Store Connect also
  shows `APP_IPHONE_61` sets (1206 × 2622) that it generates from the 6.5" set, so they follow it (the
  Hindi one lagged a few minutes). Nothing to upload there.
- Set files by `iphone-NN.png` / `ipad-NN.png`; the order inside a set is the order shown in the store.
- No alpha channel (App Store Connect rejects it).
- The six screens: list, select, output settings, preview player, Unlimited (gold) home, cut editor
  (`s6-cut` / `p6-cut`, added for 1.1.16, a split cut with a deleted hatched part). The composer numbers
  them 01-06, so a plain `replace-appstore-screenshots.py` run puts the cut editor last. The owner wanted
  it **first** in the store; that is a reorder after the upload (see below), and it is lost whenever the
  set is replaced. Captions are in `scripts/appstore-captions.py`, one title and subtitle per screen for each of the 18
  locales (`ar-SA de-DE en-US es-ES fr-FR hi id it ja ko ms pt-BR ru th tr vi zh-Hans zh-Hant`).

**Pipeline** (all outputs under `design/appstore/bokki/`):

1. Capture the **English UI** once per device (iPhone 11 Pro Max, iPad Pro 13", iPhone Duo) into
   `captures2/<device>/`. Debug builds take three capture launch arguments: `--taption-fake-store` (a fake store
   so Stars can be "bought"), `--taption-debug-pro` (Unlimited without a purchase), and `--taption-seed-queue`
   (loads the seeded sample library, or `--taption-seed-queue=<path1>,<path2>` for specific clips, while hiding
   ad slots and launch prompts).
2. `python3 scripts/compose-appstore-screenshots.py [--device ipad] [--locale …]` composes every
   locale into the gitignored `out2/<locale>/` (frame, caption, RTL and complex scripts through raqm).
   `scripts/compose-appstore-duo.py` builds the two raw Duo images.
3. `python3 scripts/replace-appstore-screenshots.py --display-type <type> --prefix <iphone|ipad|duo> [--locale …]`
   uploads the new set, then deletes the old. It deletes first when old plus new would exceed 10.
   `--remove-only` drops a display type; `--dry-run` validates sizes without touching the record.
   Its "replaced N old" line is unreliable (it said 0 even when the old set was swapped out).
   If an upload stops partway (a busy Mac answered "fork: Resource temporarily unavailable" twice), run it
   again with `--locale` for the locale it stopped in and those after it; the half-filled set is replaced.
   **Always count the set afterwards** (one API call per set): a stray duplicate `iphone-02.png` was found
   in the `id` locale once, and removing the duplicate deleted both copies, so the whole locale was
   composed and replaced again.

**Reordering a set** (`PATCH /v1/appScreenshotSets/{id}/relationships/appScreenshots` with the ids in the
wanted order; 204 on success). It fails with `409 STATE_ERROR "Can't Reorder Assets while Ready For Review"`
once the version has been added to a submission. In the web UI that is "심사에 추가" (Add for review): the
version goes to `READY_FOR_REVIEW`. To change the screenshots again, open the draft submission panel,
press the red remove button on the version (it goes back to `PREPARE_FOR_SUBMISSION`), edit, then add it
again; the add shows a confirmation that lists every changed app name and subtitle. After the owner has
submitted, screenshots cannot be changed until the review ends.

**Capture gotchas**

- Fix the status bar for clean captures: `xcrun simctl status_bar <dev> override --time 9:41 --batteryState
  charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 --dataNetwork wifi`, and `status_bar <dev> clear`
  afterwards.
- The cut editor sheet hides the ad slots. A free account shows PRO badges on Split and Delete and the title
  reads "Trim"; Unlimited reads "Cut" with Split / Delete / Restore and the join choice after the first split.
  The cut-editor capture used: split twice, delete the middle cut, leave the playhead on it.
- Reinstalling the app (`simctl uninstall`, `install`) clears the Unlimited flag; relaunching without
  `--taption-debug-pro` does not. Grant Photos with `simctl privacy <dev> grant photos com.taption.encoder`
  (the Album picker spins forever without it), and expect the "Allow folder access" sheet on first launch.
- On the iPad the cut editor is a centred sheet over the dimmed list, not full screen.
- Simulator screenshots lag the last UI event by one step; wait, then capture with `xcrun simctl io <dev>
  screenshot`. The live AdMob test banner fills within about 3 seconds of launch; the composer pastes
  the app's own unloaded "Advertisement" slot over it, taken from a frame grabbed right after launch. The first
  frames can be the white launch screen: grab about 25 in a row and pick one.
- `--taption-debug-pro` sets the cached unlock flag (`com.taption.encoder.lifetimeUnlock.cached`) in
  the app's preferences and it **persists**. To return to the ad-supported state, stop the app, set the
  key to `false` in the app container's `Library/Preferences/com.taption.encoder.plist` (edit it with
  Python's `plistlib`; `plutil -replace` fails on dotted keys) and relaunch, or reinstall.
- iOS 27.1 supports only the iPhone Duo device type; iPhone and iPad simulators are created on iOS 27.0.
  Create your own simulators (never `verify-local` / `verify-ci`) and delete them afterwards.
- Videos go into the app's `Documents/Videos` folder (`simctl get_app_container … data`); then Folder →
  Browse → On My iPhone → BOKKI Encoder → Videos → Open → Import All. The first Open right after granting
  access silently fails; tap Folder again. `simctl addmedia` can hang under load.
- Non-Unlimited launches show a full-screen test ad on the first Folder import; close it.
  Open the **Videos** folder itself before Open: picking the `BOKKI Encoder` root fails with "This folder
  does not contain supported video files" (the scan is not recursive).
- The preview player (`s4` / `p4`) plays a 6-second clip and moves to the next video when it ends,
  where it shows black at 00:00. Tool taps take a second or more each, so tap play then pause on the
  centre button a few times to stop at about 00:01 with the frame and controls showing. The iPhone
  composer has no slot for `s4`; if the live test banner fills the player's top slot, paste the unloaded
  slot over it (box 141,24 to 1100,173, radius 22, fill 24,41,49) and redraw the status bar glyphs.
- **Duo:** the device boots folded and `simctl` has no fold command, so pose changes go through the
  Simulator app (or the Claude Code simulator tool: `set_posture` open, then `rotate` left for portrait).
  `--display` takes the number; a display UUID fails. After a new capture, re-measure the ad boxes in
  `compose-appstore-duo.py`, and shoot with `--mask=black`. `simctl io <dev> screenshot --display=3` is the inner panel (2007 × 2853) and
  `--display=1` the outer (1398 × 2034); rotate the device to portrait first, or the capture comes out
  sideways. Without `--display`, `simctl` picks whichever panel it likes. The default mask policy writes
  rounded corners as alpha, which App Store Connect rejects. The unfolded canvas (2007 × 2853) is 6.9 %
  larger than the panel's native 1878 × 2670 px; that is Apple's number, so layouts render at 669 × 951 pt.
- Always pass `--locale` for every locale that should carry a Duo set; a set uploaded to one locale does
  not appear in another.

### Header and search-result creative

| Asset | Sizes |
|---|---|
| Product page header | 5244 × 2950 or 3840 × 1646 |
| Search results | 5244 × 2950, 3840 × 2560 or 1920 × 1280 |

- The product-page header and the search-result image can share one file (the "use header asset in search
  results" checkbox).
- Keep the icon, name and tagline in the safe area, roughly x 1600–3650 and y 450–1800, so every crop keeps them.
- A locale without its own asset falls back to en-US.
- `python3 scripts/compose-appstore-creative.py` renders en-US, ko, zh-Hans, zh-Hant and ja; upload in the web UI.

---

## 9. Submit

`POST /v1/appStoreVersionSubmissions` is retired. The current flow is three calls:

```text
POST  /v1/reviewSubmissions            {platform: IOS, app: <app id>}
POST  /v1/reviewSubmissionItems        {reviewSubmission: …, appStoreVersion: …}
PATCH /v1/reviewSubmissions/{id}       {submitted: true}      → WAITING_FOR_REVIEW
```

Reuse an open submission in `READY_FOR_REVIEW` or `IN_PROGRESS` instead of creating a second one.
`releaseType` is `AFTER_APPROVAL`, so the version goes live on approval. First-time in-app purchases go in
the same submission (§7); the four current ones are approved and do not. **Do not submit until the owner says so.** In 1.1.16 and 1.1.17 the owner submitted in the web
UI; adding the version there (§8) locks the screenshot order until the review ends.

## 9a. The Mac app

The native Mac menu-bar app (`MacApp/`, generated with `xcodegen generate`) shares the app record
6780777838 and the bundle id `com.taption.encoder`, so the in-app purchases are shared. It has its own
`appStoreVersion` with `platform: MAC_OS`; its build number follows the iOS one (1.2.1 is build 71 on both).
First shipped as 1.2.1, submitted with the iOS version on 2026-12-06.

Archive and export from a clean clone, like iOS (§4):

```bash
cd MacApp && xcodegen generate
xcodebuild archive -project BOKKIEncoderMac.xcodeproj -scheme BOKKIEncoderMac -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$R/BOKKIEncoderMac.xcarchive" -derivedDataPath "$R/dd" \
  -allowProvisioningUpdates -skipPackagePluginValidation \
  OTHER_SWIFT_FLAGS='$(inherited) -disable-sandbox -DBOKKI_MAC_APP'
xcodebuild -exportArchive -archivePath "$R/BOKKIEncoderMac.xcarchive" \
  -exportOptionsPlist <scripts/ExportOptions.plist with the team id> -exportPath "$R/export" -allowProvisioningUpdates
xcrun altool --upload-app -f "$R/export/BOKKI Encoder.pkg" -t macos --apple-id 6780777838 \
  --apiKey "$ASC_API_KEY" --apiIssuer "$ASC_API_ISSUER"
```

- **`--apple-id 6780777838` is required.** Without it `altool` answers "Unable to find Apple ID for Bundle
  ID … on platform macOS App".
- Check the archive: version and build in `Info.plist`, and `codesign -d --entitlements -` shows the sandbox,
  `files.user-selected.read-write`, `files.bookmarks.app-scope`, `network.client` and `keychain-access-groups`.
- The Mac app never starts PostHog, so its `Info.plist` has no `POSTHOG_API_KEY`; that is expected.
- Filter Mac builds with `filter[preReleaseVersion.platform]=MAC_OS`.

Record (§7, same calls with the Mac version id):

- **Description and keywords are per platform.** The Mac version gets its own description in every locale
  (no ads, Stars only); keywords are the iOS ones with iphone/ipad swapped for mac/macbook.
- The first Mac version takes no What's New.
- **Screenshots:** display type `APP_DESKTOP`, 16:10 (2880 × 1800 used). They were made from the Debug-only
  `--bokki-preview-window` (add `--bokki-preview-store` for the Star page) window, captured with
  `screencapture -l <window id>` and composed onto a background with a caption; `-AppleLanguages "(en)"`
  switches the language. Uploaded to every locale (ko gets the Korean pair, the rest English).
- Review notes say it is a menu bar app with no Dock icon and how to convert a video.

Submit with its own `reviewSubmissions` entry, `platform: MAC_OS`.

## 10. The open-source distribution gate

`Vendor/OpenSourceCompliance/verify_public_distribution_gate.sh` wants five inputs: the xcarchive, the
distribution IPA, the corresponding-source bundle, the relinking bundle and the App Thinning Size
Report. Tooling and policy are in [`Vendor/OpenSourceCompliance/README.md`](../Vendor/OpenSourceCompliance/README.md).
From a command line only three can be produced:

- **Relinking bundle: producible.** `prepare_relink_materials.sh` with the §4 paths gives
  `RelinkMaterials.tar.xz` (about 88 objects, 4.4 MB). Capture it **before** the DerivedData tree is
  deleted; the objects are not reproducible without a full rebuild.
- **Corresponding-source bundle: 55/56 tarballs auto-fetchable.** `libvlc-ios-contrib-manifest.tsv` now
  records verified `upstream_url` values for all 56 archives, and `prepare_open_source_source_bundle.sh
  --fetch-missing-contribs` downloads and SHA-512-verifies the 55 direct tarballs. Only
  `fluidlite-b0f187b404e393ee0a495b277154d55d7d03cbeb.tar.xz` is a VLC `download_git` archive
  (`git+https://github.com/divideconcept/FluidLite.git#b0f187b404e393ee0a495b277154d55d7d03cbeb`) that must
  be packed into `--contrib-tarballs-dir` first.
- **App Thinning Size Report: not producible here** (§4).

The gate is fail-closed on both, so it cannot pass from a command line; every shipped build so far has
been in this state. Closing it is on the roadmap. Under the owner's 2026-10-06 instruction an external
legal approval record is not a prerequisite for upload or submission, so `--legal-approval` is omitted;
that changes nothing about the licence obligations.

## 11. Artifacts

`$WORK/release/<version>/` holds the evidence: `TaptionEncoder.xcarchive` (about 75 MB),
`export/Taption Encoder.ipa` (about 27 MB), `export/DistributionSummary.plist` and
`RelinkMaterials.tar.xz`. The DerivedData tree is disposable once the relinking bundle exists. Delete
what you created when you are done.

## 12. After it goes live

The submission state is the source of truth, not the App Store listing page. A rejection arrives as an
`appStoreVersions` state change plus a resolution-centre message. The review notes are what a reviewer
reads first, so keep them describing the build that was actually uploaded.
