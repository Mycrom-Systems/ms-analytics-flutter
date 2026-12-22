# Changelog

## 1.1.0 (2026-12-22)
- Privacy: a number pad or keyboard the app draws itself is recorded as one grey box, and taps on it are never
  recorded. Taps on anything else shown grey (web views, maps, camera, video) are no longer recorded either.
- `MsPrivate(child: ...)` hides a whole area in session replay: one grey box, nothing in it read, no taps.

## 1.0.0 (2026-12-10)
- First release. Screens, events, sessions and revenue sent to `/v1/app` with the same rules as the iOS and
  Android SDKs 1.3.0 (batch IDs saved before the first send, retries from 10 seconds to 5 minutes, Retry-After,
  a queue of at most 1,000 events kept between app runs, events older than 86,000 seconds dropped, at most 3
  failure reports an app run to `/v1/errors`). Bodies carry `lib: "flutter"`.
- One configuration for both platforms: `Analytics.configure(ios: AppSite(...), android: AppSite(...))`.
- `optOut()` / `optIn()`, kept between app runs; `visitorId` so a privacy request can name the person's data.
- Session replay (wireframe version 1): needs `setReplayConsent(true)` and the site's replay setting; all text
  masked unless wrapped in `MsUnmask`; text fields never send text; web views, maps, camera, video and the keyboard
  are grey boxes; recording data stays in memory only. `MsReplayNavigatorObserver` names screens.
