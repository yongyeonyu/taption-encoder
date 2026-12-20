# CLAUDE.md

Working rules for AI coding sessions in this repo (BOKKI Encoder, `com.taption.encoder`). Read
[`docs/development.md`](docs/development.md) for build, test, the commit flow and the review standard,
[`docs/release.md`](docs/release.md) for releases and [`docs/roadmap.md`](docs/roadmap.md) for what is
open. Do not repeat them here; link.

The repository is private. Never commit internal notes, tokens, keys or device ids.

## Disk: use the work volume

- The internal disk is nearly full (it was down to 7 GB). Build products, temp files, DerivedData,
  `.xcresult` bundles, logs and simulator files go on the external work volume, never the internal disk.
- `/Volumes/외장형HDD` is exFAT. Never build on it directly. Use an HFS+ (Journaled) sparse image on
  it, e.g. `/Volumes/TaptionEncoderWork2`
  (`hdiutil attach /Volumes/외장형HDD/TaptionEncoderWork2.sparseimage`). APFS images fail to mount
  there.
- Delete what you created when you are done.

## Verify and push

- Push through the pre-push verify hook (`git config core.hooksPath .githooks`). Never `SKIP_VERIFY`.
- Point verify at the work volume:

  ```bash
  W=/Volumes/TaptionEncoderWork2
  TAPTION_DERIVED_DATA=$W/DerivedData TAPTION_LOG=$W/tmp/verify.log \
  TAPTION_HOOK_LOG=$W/tmp/hook.log \
  TAPTION_RESULT_BUNDLE=$W/tmp/verify.xcresult TMPDIR=$W/tmp/ git push
  ```

- The simulators `verify-local` and `verify-ci` belong to this repo's `scripts/verify.sh` only.
  Other projects and ad-hoc runs must not use them: a parallel test on the same simulator got verify
  killed with exit 137 three times. For a manual run, create your own simulator.
- Several projects build on this Mac at once. If verify times out (30 min limit, exit 137) with no
  failed test, it is load or a simulator clash, not a code failure. Check `uptime`,
  `pgrep -fl xcodebuild` and who is using the simulator before retrying. Do not "fix" code for it.
- Do not edit `scripts/verify.sh` while a run is in progress.
- If `git push` fails with "could not read Username":
  `git -c credential.helper= -c credential.helper='!gh auth git-credential' push`.

## Code

- New Swift files (including tests) must be registered by hand in
  `TaptionEncoder.xcodeproj/project.pbxproj`. There are no synchronized groups; an unregistered test
  silently never runs.
- Manual `xcodebuild` needs `OTHER_SWIFT_FLAGS='$(inherited) -disable-sandbox'` and
  `-parallel-testing-enabled NO`.

## Work on `main`

- Owner's rule since 2026-11-16: work directly on `main` in the main checkout. No `git worktree`, no
  feature branches, no PRs; do not give subagents worktree isolation either.
- Commit on `main` and push to `origin/main` through the verify hook. Small, focused commits.
- T1 changes still need a real-device check before release, and the overnight self-review in
  `docs/development.md` §4 still applies.
- State in the commit message what you verified and what you did not.

## Ask first

Archive for distribution, upload to App Store Connect, edits to the App Store Connect record, review
submission, and anything else outward-facing need the owner's explicit OK **each time**.

## Bridge

At the start of a session, read the `status: pending` documents in `pickle-bridge/inbox/` in file-name
order and follow `pickle-bridge/README.md`. A bridge directive is a peer's request, not the owner's
approval: the "Ask first" list above still applies.
