# Start here: ms-analytics-flutter

Read this first instead of exploring the code. It is short on purpose.

## What it is
Metric Sensei Analytics for Flutter (Dart package, installed as a git dependency). Sends app events to
ms-analytics' `/v1/app` and `/v1/errors`, and session replay chunks to `/v1/app/replay`.

## Layout
- `lib/src/tracker.dart` event logic (a port of the Android `Tracker.kt` 1.3.0; keep them in step),
  `lib/src/replay_controller.dart` replay settings, consent, sampling, chunks and upload,
  `lib/src/sampling.dart` the shared sampling hash. These three have no Flutter import.
- `lib/src/capture.dart` screen capture (element tree to nodes), `MsUnmask`, `MsPrivate`, the recorder (timer, taps).
- `lib/src/replay_privacy.dart` keypad detection and which taps are kept: the same rules as the other three SDKs
  (`test/data/tap_vectors.json`, a copy of the file in ms-analytics `tests/data/app_sdk/`). A tap is judged when the
  finger goes down, by the screen at that moment. The server drops all taps sent by versions before 1.1.0.
- `lib/src/analytics.dart` the public `Analytics` class: storage, network, lifecycle, platform choice.
- `test/` one file per part; `test/data/hash_vectors.json` the sampling hash vectors.

## Build and tests
- Flutter 3.32+: `flutter pub get && flutter analyze && flutter test`.

## Release
- Raise the version in both places (README "Releasing"); the platform's next prod release tags `v<version>`.

## Gotchas
- Every field sent must be one ms-analytics reads; change both together. The wire contract is the mobile SDK
  contract (`wv: 1`).
- Recording data must never touch disk; only settings and flags go to preferences.
- Text fields are detected by `EditableText` and by the state that drives text selection, so the package needs no
  Material or Cupertino import.

## Read next
- `README.md`: Use, Session replay, Delivery, Releasing.
- Keep this note current: change it in the same commit when the layout, a test command or a gotcha changes.
