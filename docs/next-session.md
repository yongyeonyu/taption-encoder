# Next Encoder session

Verified 2026-12-20 in the main checkout. Read [`../CLAUDE.md`](../CLAUDE.md),
[`development.md`](development.md), [`encoder-integration.md`](encoder-integration.md), and
[`roadmap.md`](roadmap.md) before making changes. Recheck live status; this snapshot can age.

## Confirmed baseline

- The last verified code-bearing Encoder commit was
  `793a871541b556383d68d861fb6dc4758d218924`, pushed with a clean working tree.
  Shared `../bokki-encoder-kit` was pushed at
  `4a0c7649eee493da2b2a1ceeea5d798f62f6ee72` and was clean. Check current refs again.
- The iOS target resolves private `bokki-byoa-swift` **1.0.0-rc.6** to
  `fe08c2fc8e790b39c65397a39771f3d3676061f7`. The iOS arm64 simulator app built;
  the pre-push gate ran 705 tests with 14 intentional skips and 0 failures. The test was
  on an external work volume; it did not install a new device app or publish a build.
- A clock-free deinterlaced MPEG-2 run lost its first picture. The fast result now fails when
  libvlc reports a lost deinterlaced picture, then the full file retries at the playback clock.
  Focused comparison produced 46/46 frames, identical picture duration and zero picture
  difference. A longer interlaced device/background case remains open.
- iPhone 18 had previously completed BYOA device authentication and manager registration;
  the user confirmed the hamburger menu and restored connection on that installed build.
  These observations preceded the last RC6 simulator verification. A real external-agent grant,
  `list_presets` candidate/approval/result round trip, and central video conversion were not
  demonstrated. Mac's local MCP path is separate from central BYOA authentication.
- The Encoder side of Creator project and single-clip opening is implemented. A CAM-produced
  link through real Files/Photos permissions to a saved Encoder output remains unverified.
  The CAM patch in [`cam-clip-share.patch`](cam-clip-share.patch) is a proposal, not an applied change.

## First actions in the next chat

1. Check `git status`, `origin/main`, package pins, the pending bridge inbox, external work
   volume mount/free space, active build lock, and device conversion state. Preserve other
   sessions' work and installed app data. Do not treat old status notes as live observations.
2. Coordinate with the BYOA and CAM owners. On a free device, verify the installed Encoder
   build's manager deep link and user-approved BYOA `list_presets` flow. Separate candidate
   receipt, product preview, user approval, result UUID, and actual preset content. The current
   central permission is `list_presets`; `request_encode` needs an agreed contract and permission.
3. With the user's selected test media only, verify Creator Files/Photos handoff and encoded
   output, including frame count, timestamps, HDR colour tags, rotation, audio, cancellation,
   and original preservation. Confirm each device's current conversion/save state before any
   in-place update. Do not infer real-device success from simulator or synthetic media.
4. Implement remaining scoped fixes, update the docs with observed outcomes, and run relevant
   tests. Use the external work volume and `lockf -k /tmp/bokki-build.lock` for shared builds.
   Keep any active Mac conversion running until it finishes; no automatic app replacement,
   TestFlight upload, store submission, or paid model call follows from this handoff.

## Prompt to paste into a new chat

> Continue BOKKI Encoder in `/Users/u_mo_c/Documents/BOKKI Encoder`. Read `CLAUDE.md`,
> `docs/development.md`, `docs/encoder-integration.md`, `docs/roadmap.md`, and
> `docs/next-session.md`. Verify the live Git, disk, build-lock, device, and conversion state
> before acting. The last verified code-bearing Encoder commit was `793a871`; shared core was `4a0c764`;
> BYOA Swift SDK was pinned to RC6 `fe08c2f`. The last full iOS simulator gate passed
> 705 tests (14 skipped, 0 failures). Coordinate with BYOA and CAM owners to finish the
> real-device Creator handoff and user-approved agent `list_presets` round trip, then assess
> the separate remote conversion contract. Protect installed conversions and user data,
> build only on the mounted external work volume under the persistent shared lock, and
> distinguish synthetic, device, and authenticated-agent evidence. Do not deploy or replace
> an active app without checking its conversion state. Report what was verified and remains open.
