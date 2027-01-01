# Encoder 1.2.3 (75) release checks

Use Blood 0.0.29 in a scratch copy on the external build volume.
Run `blood check`, `blood test`, `blood lint`, and `blood build -o ./audit`.
Exit status 0 means the evidence matched. Treat every nonzero exit as a failure.

- `./audit artifact com.taption.encoder 1.2.3 75` checks one bundle. Run on both app plists and each iOS extension using actual plist values. Check the expected bundle inventory separately.
- `./audit preview ko duo BOKKI-duo-ko.mp4 COMPLETE` checks one App Store Connect preview. Check the expected locales and device sets separately. Only ko gets Korean media.
- `./audit frames` takes 132 separate row arguments from docs/iphone11-codec-check-20261230.csv, without the header. Only the fixed, unquoted fixture format is supported. The check compares frame totals, order, increasing timestamps and recorded verdicts. It does not decode media or replace device tests.

Pass normalized metadata only. Keep store credentials, signing assets and media out of the command line. Update the expected version and fixture constraints deliberately for future releases.
