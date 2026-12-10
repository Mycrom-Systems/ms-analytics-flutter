/// The public `Analytics` class: wires the pure logic ([Tracker], [ReplayController]) to the device's storage, the
/// network, the app's lifecycle and the screen.
///
/// Every call is cheap for the app: the work runs one call after another in the background of the app's event loop,
/// and nothing here ever throws into the app. The logic itself lives in tracker.dart and replay_controller.dart.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'capture.dart';
import 'replay_controller.dart';
import 'tracker.dart';

/// One app's Metric Sensei site: its site ID (`MS-XXXXXXXX`) and app ID (the iOS bundle ID or the Android package
/// name, as added under Data sources > Websites & Apps).
class AppSite {
  /// Makes a site from its [siteId] and [appId].
  const AppSite(this.siteId, this.appId);

  /// The site ID shown in Metric Sensei, e.g. `MS-XXXXXXXX`.
  final String siteId;

  /// The iOS bundle ID or the Android package name.
  final String appId;
}

/// Metric Sensei Analytics for Flutter: screens, events, sessions and revenue, plus session replay with consent.
///
/// ```dart
/// await Analytics.configure(
///   ios: const AppSite('MS-AAAAAAAA', 'com.acme.shop'),
///   android: const AppSite('MS-BBBBBBBB', 'com.acme.shop'),
/// );
/// Analytics.screen('Home');
/// Analytics.track('Purchase', {'plan': 'pro'}, revenue: 49.9, currency: 'USD');
/// ```
class Analytics {
  Analytics._();

  /// The service's address unless [configure] is given another one (a test environment).
  static const String defaultHost = 'https://analytics.api.metricsensei.com';

  /// Preference keys. The allow-list keeps this SDK away from the app's own preferences.
  static const String _visitorKey = 'metricsensei_visitor';
  static const String _queueKey = 'metricsensei_queue';
  static const String _optOutKey = 'metricsensei_opted_out';
  static const String _settingsPrefix = 'metricsensei_';

  static SharedPreferencesWithCache? _prefs;
  static _Runtime? _runtime;
  static bool _runtimeMade = false;
  static Future<void> _tail = Future<void>.value();
  static Timer? _timer;
  static _LifecycleWatcher? _watcher;

  /// Choices made before [configure] finished, applied once storage is open.
  static bool? _pendingOptOut;
  static bool? _pendingConsent;

  /// Starts sending for this platform's site: [ios] on iOS, [android] on Android (other platforms do nothing).
  /// [host] is for testing environments. Safe to call more than once: the latest sites and host are used and one
  /// send timer runs.
  static Future<void> configure({AppSite? ios, AppSite? android, String host = defaultHost}) {
    WidgetsFlutterBinding.ensureInitialized();
    final rt = _rt;
    if (rt == null) return Future<void>.value();
    final site = rt.os == 'iOS' ? ios : android;
    if (site == null) return Future<void>.value();
    return _run(() async {
      final prefs = _prefs ??= await SharedPreferencesWithCache.create(
        cacheOptions: const SharedPreferencesWithCacheOptions(
          allowList: {
            _visitorKey,
            _queueKey,
            _optOutKey,
            '$_settingsPrefix${ReplayController.settingsKey}',
            '$_settingsPrefix${ReplayController.consentKey}',
          },
        ),
      );
      if (_pendingOptOut != null) {
        _setFlag(_optOutKey, _pendingOptOut!);
        _pendingOptOut = null;
      }
      final optedOut = prefs.getBool(_optOutKey) ?? false;
      if (optedOut) rt.tracker.setOptedOut(true);
      rt.tracker.configure(site.siteId, site.appId, host);

      final replay = rt.replay ??= ReplayController(
        clock: _now,
        send: _post,
        store: _PrefsSettings(),
        session: () => rt.tracker.activeSession,
        visitor: () => rt.tracker.visitorId,
        os: rt.os,
      );
      replay.configure(site.siteId, site.appId, host);
      replay.setOptedOut(optedOut);
      if (_pendingConsent != null) {
        replay.setConsent(_pendingConsent!);
        _pendingConsent = null;
      }
      (rt.recorder ??= ReplayRecorder(replay)).start();

      // Called again (a new site or host): stop the earlier timer, or each call would add one.
      _timer?.cancel();
      _timer = Timer.periodic(const Duration(seconds: 10), (_) => _run(() => rt.tracker.flush()));
      _watcher ??= _LifecycleWatcher()..attach();
    });
  }

  /// A screen view (counted like a page view, path `/<name>`). Also names the screen in session replay.
  static void screen(String name) {
    final rt = _rt;
    if (rt == null) return;
    rt.replay?.screenName = name;
    _run(() => rt.tracker.screen(name));
  }

  /// A named event with properties (text, numbers, true/false; other values are left out) and optional revenue:
  /// `Analytics.track('Purchase', {'plan': 'pro'}, revenue: 49.9, currency: 'USD')`.
  static void track(String name, Map<String, Object?> props, {double? revenue, String? currency}) {
    final rt = _rt;
    if (rt == null) return;
    final copy = Map<String, Object?>.of(props);
    _run(() => rt.tracker.track(name, copy, revenue: revenue, currency: currency));
  }

  /// Forgets the visitor ID (a new one is made on the next event) and ends the session. Session replay stops and
  /// every unsent recording chunk is dropped. Call it when someone signs out.
  static void reset() {
    final rt = _rt;
    if (rt == null) return;
    rt.replay?.reset();
    _run(() async => rt.tracker.reset());
  }

  /// Sends what is queued now (events and replay chunks). Also done by itself when the app goes to the background.
  static Future<void> flush() {
    final rt = _rt;
    if (rt == null) return Future<void>.value();
    final replay = rt.replay;
    if (replay != null) unawaited(replay.flush().catchError((Object _) {}));
    return _run(() => rt.tracker.flush(force: true));
  }

  /// The person opts out: nothing more is tracked or recorded, waiting events and unsent replay chunks are dropped.
  /// The choice is kept between app runs until [optIn].
  static void optOut() => _setOptedOut(true);

  /// Undoes [optOut]: tracking starts again (replay still needs consent and the site's settings).
  static void optIn() => _setOptedOut(false);

  /// True while the person has opted out (false until [configure] has read the saved choice).
  static bool get isOptedOut => _rt?.tracker.optedOut ?? false;

  /// The person's choice about session replay. Nothing is recorded until this is called with true, in this app run
  /// or an earlier one (the choice is kept). false stops recording at once and drops every unsent chunk.
  static void setReplayConsent(bool consent) {
    final replay = _rt?.replay;
    if (replay == null) {
      _pendingConsent = consent;
      return;
    }
    replay.setConsent(consent);
  }

  /// The random visitor ID this app sends, or null before [configure] has opened storage. Show it (or send it to
  /// your support team) so a privacy request can name it: it is how this person's data and recordings are found.
  static String? get visitorId => _rt?.tracker.visitorId;

  /// Names the screen session replay files frames under, without counting a screen view (the navigator observer).
  static void setReplayScreen(String name) => _rt?.replay?.screenName = name;

  /// Applies an opt-out choice now and keeps it.
  static void _setOptedOut(bool value) {
    final rt = _rt;
    if (rt == null) return;
    rt.replay?.setOptedOut(value);
    if (_prefs == null) _pendingOptOut = value;
    _setFlag(_optOutKey, value);
    _run(() async => rt.tracker.setOptedOut(value));
  }

  /// Saves (true) or removes (false) the flag [key]; does nothing before storage is open.
  static void _setFlag(String key, bool value) {
    final prefs = _prefs;
    if (prefs == null) return;
    unawaited(value ? prefs.setBool(key, true) : prefs.remove(key));
  }

  /// The runtime for this platform, made on first use; null on platforms this SDK doesn't serve (web, desktop).
  static _Runtime? get _rt {
    if (_runtimeMade) return _runtime;
    _runtimeMade = true;
    try {
      if (kIsWeb) return null;
      final String os;
      final String version;
      switch (defaultTargetPlatform) {
        case TargetPlatform.iOS:
          os = 'iOS';
          // "Version 17.2 (Build 21C62)": the version number only.
          version = RegExp(r'\d+(\.\d+)*').firstMatch(Platform.operatingSystemVersion)?.group(0) ?? '';
        case TargetPlatform.android:
          os = 'Android';
          // Dart reports the Linux kernel here, not the Android release, so no version is sent.
          version = '';
        default:
          return null;
      }
      _runtime = _Runtime(
        Tracker(
          clock: _now,
          send: _post,
          visitors: _PrefsVisitor(),
          saved: _PrefsQueue(),
          os: os,
          osVersion: version,
          language: () => PlatformDispatcher.instance.locale.toLanguageTag(),
          onAnswer: (body) => _runtime?.replay?.applyAnswer(body),
        ),
        os,
      );
    } catch (_) {
      _runtime = null;
    }
    return _runtime;
  }

  /// Runs [block] after every earlier call has finished, swallowing anything it throws: analytics must never
  /// crash the app.
  static Future<void> _run(Future<void> Function() block) {
    final next = _tail.then((_) => block()).catchError((Object _) {});
    _tail = next;
    return next;
  }

  /// Milliseconds since the epoch.
  static int _now() => DateTime.now().millisecondsSinceEpoch;

  /// POSTs [body] as JSON to [url] and returns the service's status, Retry-After (seconds, turned into
  /// milliseconds) and body, or null when there was no answer (offline).
  static Future<Answer?> _post(String url, Map<String, Object?> body) async {
    try {
      final res = await http
          .post(Uri.parse(url), headers: const {'Content-Type': 'application/json'}, body: jsonEncode(body))
          .timeout(const Duration(seconds: 10));
      final retry = int.tryParse(res.headers['retry-after']?.trim() ?? '');
      return Answer(res.statusCode, retryAfterMs: retry == null ? null : retry * 1000, body: res.body);
    } catch (_) {
      return null;
    }
  }

  /// Sends what is waiting when the app goes to the background.
  static void _onBackground() {
    final rt = _runtime;
    if (rt == null) return;
    final replay = rt.replay;
    if (replay != null) unawaited(replay.flush().catchError((Object _) {}));
    _run(() => rt.tracker.flush(force: true));
  }
}

/// The parts that exist once per app run on a supported platform.
class _Runtime {
  /// Makes the runtime around [tracker] for operating system [os].
  _Runtime(this.tracker, this.os);

  /// The event logic.
  final Tracker tracker;

  /// "iOS" or "Android".
  final String os;

  /// Session replay's logic, made by `configure()` once storage is open.
  ReplayController? replay;

  /// Session replay's connection to the screen.
  ReplayRecorder? recorder;
}

/// The visitor ID in the app's private preferences; not ready (null) until configure() has opened them.
class _PrefsVisitor implements VisitorStore {
  /// The saved visitor ID, or null.
  @override
  String? get() => Analytics._prefs?.getString(Analytics._visitorKey);

  /// Saves visitor ID [id].
  @override
  void set(String id) => unawaited(Analytics._prefs?.setString(Analytics._visitorKey, id));

  /// Forgets the saved visitor ID.
  @override
  void clear() => unawaited(Analytics._prefs?.remove(Analytics._visitorKey));
}

/// The waiting events in the app's private preferences; not ready until configure() has opened them.
class _PrefsQueue implements QueueStore {
  /// The saved queue text, or null.
  @override
  String? load() => Analytics._prefs?.getString(Analytics._queueKey);

  /// Saves the queue text [text]; null removes it.
  @override
  void save(String? text) {
    final prefs = Analytics._prefs;
    if (prefs == null) return;
    unawaited(text == null ? prefs.remove(Analytics._queueKey) : prefs.setString(Analytics._queueKey, text));
  }
}

/// Replay's settings and consent flag in the app's private preferences (never recording data).
class _PrefsSettings implements SettingsStore {
  /// The saved value under [key], or null.
  @override
  String? get(String key) => Analytics._prefs?.getString('${Analytics._settingsPrefix}$key');

  /// Saves [value] under [key]; null removes it.
  @override
  void set(String key, String? value) {
    final prefs = Analytics._prefs;
    if (prefs == null) return;
    final k = '${Analytics._settingsPrefix}$key';
    unawaited(value == null ? prefs.remove(k) : prefs.setString(k, value));
  }
}

/// Flushes when the app goes to the background.
class _LifecycleWatcher with WidgetsBindingObserver {
  /// Starts listening to the app's lifecycle.
  void attach() => WidgetsBinding.instance.addObserver(this);

  /// Sends what is waiting once the app is paused (in the background).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) Analytics._onBackground();
  }
}

/// Reports the name of each route the app shows to session replay, so recordings show which screen was on.
/// Add it to `MaterialApp(navigatorObservers: [MsReplayNavigatorObserver()])`. Only routes with a name
/// (`RouteSettings.name`) count. With [trackScreens] true it also sends a screen view for each named route.
class MsReplayNavigatorObserver extends NavigatorObserver {
  /// Makes an observer; [trackScreens] true also calls `Analytics.screen` for each named route shown.
  MsReplayNavigatorObserver({this.trackScreens = false});

  /// True to also count a screen view for each named route shown.
  final bool trackScreens;

  /// A route was pushed: it is now the screen.
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(route);

  /// A route was popped: the one below it is the screen again.
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(previousRoute);

  /// A route was replaced: the new one is the screen.
  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) => _show(newRoute);

  /// Names [route]'s screen, when it has a name.
  void _show(Route<dynamic>? route) {
    final name = route?.settings.name;
    if (name == null || name.isEmpty) return;
    if (trackScreens) {
      Analytics.screen(name);
    } else {
      Analytics.setReplayScreen(name);
    }
  }
}
