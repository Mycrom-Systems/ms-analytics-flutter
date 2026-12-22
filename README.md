# Metric Sensei Analytics for Flutter

Screens, events, sessions and revenue from a Flutter app into Metric Sensei Analytics, plus session replay (a
masked wireframe of the screen, never screenshots) once the person consents. Pure Dart: no native code of its own.
Depends on `http` and `shared_preferences`. iOS and Android; on other platforms every call does nothing.

## Install
Until the package is on pub.dev, add it as a git dependency in the app's `pubspec.yaml`, pinned to a release tag:

```yaml
dependencies:
  metricsensei_analytics:
    git:
      url: https://github.com/Mycrom-Systems/ms-analytics-flutter.git
      ref: v1.1.0
```

Then `flutter pub get`.

## Use
1. In Metric Sensei, add the app twice under the client's Data sources > Websites & Apps: once as an iOS app (its
   bundle ID) and once as an Android app (its package name), and turn Analytics on for both. Note each site ID
   (`MS-XXXXXXXX`).
2. In the app, before or right after `runApp`:

```dart
import 'package:metricsensei_analytics/metricsensei_analytics.dart';

await Analytics.configure(
  ios: const AppSite('MS-AAAAAAAA', 'com.acme.shop'),      // site ID, bundle ID
  android: const AppSite('MS-BBBBBBBB', 'com.acme.shop'),  // site ID, package name
);
Analytics.screen('Home');
Analytics.track('Purchase', {'plan': 'pro'}, revenue: 49.9, currency: 'USD');
```

The SDK picks the iOS or the Android site by the platform it runs on. Property values can be text, numbers or
true/false; anything else (and numbers JSON can't hold, like NaN) is left out. `configure()` can be called again
(other sites or another `host`, e.g. a test environment); one send timer runs.

Other calls:
- `Analytics.reset()`: forget the visitor ID and end the session (call it when someone signs out).
- `Analytics.flush()`: send now (also done by itself when the app goes to the background).
- `Analytics.optOut()` / `Analytics.optIn()`: the person's opt-out, kept between app runs. While opted out nothing
  is tracked or recorded; opting out drops waiting events and unsent replay data.
- `Analytics.visitorId`: the random visitor ID (null before `configure()` has finished). Show it in the app's
  privacy screen or send it with a privacy request: it is how this person's data and recordings are found.

## Session replay
Replay shows what happened on screen as a wireframe: each visible box, its colours, image placeholders, text where
allowed, taps and screen names. No screenshots and no pixels are ever taken.

It records only when all of these hold:
1. The app called `Analytics.setReplayConsent(true)` (in this run or an earlier one; the choice is kept).
   Ask the person first. `setReplayConsent(false)` stops recording at once and drops what was not sent.
2. The site's Session replay setting is on in Metric Sensei (it reaches the app in the answer to the app's events;
   a first launch records nothing until that answer arrives).
3. The session falls in the site's sample percentage.
4. The person has not opted out.

Name screens for recordings with `Analytics.screen(...)`, or add the navigator observer:

```dart
MaterialApp(navigatorObservers: [MsReplayNavigatorObserver()], ...)
```

Only named routes (`RouteSettings.name`) count; `MsReplayNavigatorObserver(trackScreens: true)` also sends a
screen view for each.

### Privacy
- All text is masked by default: a text label is sent as a box, with no characters and no length. Wrap static
  labels you are happy to show in `MsUnmask(child: ...)`. When the site's "mask all text" setting is on, no text is
  sent even inside `MsUnmask`. After an app start no text is sent until the service has answered with the site's
  settings.
- `MsPrivate(child: ...)` hides a whole area: one grey box, nothing in it is read and no tap on it is recorded. Use
  it for PIN pads, card and health details, and screens where the choice itself is personal. It wins over `MsUnmask`.
- A number pad or keyboard the app draws itself from buttons or labels is found by its layout and shown as one grey
  box. Don't rely on that alone. Not found: keys in a ring (a dial), a turned pad, rows shifted sideways or a middle
  column set lower, fewer than seven keys on screen at once, keys taller than a fifth of the screen, keys that are
  images, digits with letters of the same size beside them, digits in only two columns that aren't all there, and a
  pad drawn by a `CustomPainter` that has a child. Wrap every PIN pad in `MsPrivate`.
- The same rule makes many ordinary screens grey, in part or as a whole, and no tap on the grey is recorded: a feed with
  three buttons under each post, a list with three values in a row (name, quantity, price) from about four rows on, a
  product grid in three columns, wrapped tag chips, tables, calendars, and often a settings list with a label and a
  value in each row. That is the safe side, but heatmaps of such screens will be nearly empty.
- What a `CustomPainter` draws can't be read. No tap is recorded on a `CustomPaint` that is over 100 x 100 pixels
  and has no child.
- Taps are positions only. A tap on anything grey is dropped, judged by the screen at the moment the finger goes
  down, so this also holds for the first tap on a PIN pad that has just opened, and for one under a zero opacity. No
  tap is recorded on a password field, and none until the service has answered in this app run.
- A screen with 400 boxes or more, or with too many labels to look through for keypads (about 200 of different widths
  can be enough), is one grey box and keeps no tap.
- Text fields (`TextField`, `CupertinoTextField`, anything built on `EditableText`) are always an empty "input"
  box, even inside `MsUnmask`; their hint and label carry no text either. Fields with `obscureText` are "secure"
  boxes. They can never be unmasked.
- Images are placeholder boxes. Web views, maps, camera previews, video, any platform view, and the on-screen
  keyboard are plain grey boxes.
- Recording data stays in memory (at most 3 unsent chunks) and is never written to disk. Only the settings and
  the consent flag are kept between runs.
- `reset()`, `optOut()` and withdrawing consent stop recording and drop every unsent chunk.

### What to declare in the store privacy forms
Declare what the SDK sends for analytics (and what replay may show, if you turn it on):
- **App Store (App Privacy):** Usage Data > Product Interaction (screens, events, taps, replay wireframes);
  Identifiers > Device ID (the random visitor ID made by the SDK; no advertising ID is read); Purchases > Purchase
  History if you send revenue; Diagnostics > Other Diagnostic Data (the SDK's own failure reports). Purpose:
  Analytics. Not used for tracking. Linked to the user only if your app links the visitor ID to an account. If you
  unmask text that shows personal data, declare that data type too.
- **Google Play (Data safety):** App activity > App interactions (and Other actions for replay); Device or other
  IDs (the random visitor ID); Financial info > Purchase history if you send revenue; App info and performance >
  Diagnostics. Collected, not shared; purpose Analytics; encrypted in transit; people can ask for deletion (with
  the visitor ID). Add anything personal you chose to unmask.
- The SDK reads no advertising ID, no device ID of the system and no location. `shared_preferences` brings its
  own iOS privacy manifest for the storage it uses.

## Delivery
Events are sent every 10 seconds, at once when 20 are waiting, and when the app goes to the background. When the
phone is offline or the service is busy (HTTP 408, 409, 429 or 5xx), the events stay queued and the SDK tries
again after 10 seconds, doubling up to 5 minutes, and never sooner than the service's `Retry-After` (at most an
hour). At most 1,000 events wait (the oldest go first), and an event more than 86,000 seconds (about 24 hours) old
is dropped when sent, because the service dates app events at most a day back. Waiting events are kept in the
app's private preferences so they survive the app being closed; the copy holds only what the SDK sends anyway and
is removed once everything is sent.

Each event carries a random ID (`id`) and each batch one (`b`). A batch keeps its ID and its events on every
retry, also after a restart (a new batch's ID is saved before it is first sent), so a batch the service already
took is recognised and counted once. Bodies also carry `lib: "flutter"`.

Replay chunks are sent every 10 seconds or at 30 frames (at most one frame a second, only when the screen
changed), and when the app goes to the background. A chunk that fails (offline, 408, 429, 5xx) is tried once more
after 10 seconds (or the `Retry-After`), then dropped. A "stop" answer ends recording for the session; a "not
found" answer ends it for this app run.

If the SDK itself fails (the service refuses a batch), it sends Metric Sensei a short report to `/v1/errors`: at
most 3 an app run, with the SDK version, the step, the error, the site and the OS. Never the visitor ID, events or
anything about the person; being offline is never reported.

MIT license.

## Build and test
Flutter 3.32 or newer (CI uses 3.50.2): `flutter pub get`, `flutter analyze`, `flutter test`. The logic is in
`lib/src/tracker.dart` and `lib/src/replay_controller.dart` (plain Dart, no Flutter), so its tests run with fakes;
`test/capture_test.dart` checks the screen capture with widget tests.

## Releasing
The version is written in two places that must agree: `version` in `pubspec.yaml` and `sdkVersion` in
`lib/src/tracker.dart` (sent as `sv`). Raise both with any change and add a `CHANGELOG.md` entry. After the
platform's next prod release, the platform's package publishing tags `v<version>`; apps pin that tag as their git
`ref`. Every field the SDK sends must be one the service reads (the platform's contract test reads this repo's
source); a new field needs the service changed first.
