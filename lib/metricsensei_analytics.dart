/// Metric Sensei Analytics for Flutter apps: screens, events, sessions and revenue sent to Metric Sensei, and
/// session replay (a masked wireframe of the screen, never pixels) once the person consents.
///
/// Start with [Analytics.configure]; see README.md for the whole guide.
library;

export 'src/analytics.dart' show Analytics, AppSite, MsReplayNavigatorObserver;
export 'src/capture.dart' show MsPrivate, MsUnmask;
