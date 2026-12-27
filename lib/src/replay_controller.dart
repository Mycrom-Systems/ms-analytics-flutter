/// Session replay's logic without Flutter in it: the site's replay settings, the person's consent, sampling,
/// cutting frames into chunks, the in-memory buffer and uploading chunks to /v1/app/replay.
///
/// The capture code (capture.dart) only turns the screen into a list of nodes; this class decides whether a frame
/// is wanted at all and what happens to it. Recording data lives only in memory here: it is never written to disk.
/// Tests drive this class directly with a fake clock, a fake sender and a fake store.
library;

import 'dart:convert';
import 'dart:math';

import 'replay_privacy.dart';
import 'sampling.dart';
import 'tracker.dart';

/// A small key-value store for settings that must survive app runs (the app's private preferences on a device).
/// Only settings and flags go here, never recording data.
abstract interface class SettingsStore {
  /// The saved text under [key], or null when there is none.
  String? get(String key);

  /// Saves [value] under [key]; null removes it.
  void set(String key, String? value);
}

/// The site's replay settings, as the latest /v1/app answer gave them.
class ReplaySettings {
  /// Makes settings: [on] whether replay runs, [sample] the percentage of sessions recorded (0 to 100) and
  /// [maskText] whether all text is masked whatever the app unmasked.
  const ReplaySettings({required this.on, required this.sample, required this.maskText});

  /// Replay off: what an app has before any answer said otherwise (a first launch records nothing).
  static const ReplaySettings off = ReplaySettings(on: false, sample: 0, maskText: true);

  /// Whether the site records sessions at all.
  final bool on;

  /// The percentage of sessions recorded, 0 to 100.
  final int sample;

  /// True when the site masks all text, including text the app unmasked with `MsUnmask`.
  final bool maskText;

  /// Reads the `replay` field of a /v1/app answer. Anything that isn't an object means replay is off; a missing
  /// or wrong sample counts as 0 and a missing maskText as true, so a bad answer never records more than asked.
  static ReplaySettings parse(Object? raw) {
    if (raw is! Map) return off;
    final sample = raw['sample'];
    return ReplaySettings(
      on: raw['on'] == true,
      sample: sample is num && sample.isFinite ? sample.toInt().clamp(0, 100) : 0,
      maskText: raw['maskText'] != false,
    );
  }

  /// The settings as JSON, for the settings store.
  Map<String, Object?> toJson() => {'on': on, 'sample': sample, 'maskText': maskText}; // not sent
}

/// One chunk waiting to be uploaded: its body, the session it belongs to and its retry state.
class _Chunk {
  /// Makes a chunk from its upload [body] and the session [sid] it belongs to.
  _Chunk(this.body, this.sid);

  /// The JSON body sent to /v1/app/replay.
  final Map<String, Object?> body;

  /// The session this chunk records.
  final String sid;

  /// True once one try failed (offline, 408, 429, 5xx); a second failure drops the chunk.
  bool retried = false;

  /// When the retry may be sent, in milliseconds since the epoch.
  int retryAt = 0;
}

/// Session replay's controller. [clock] is milliseconds since the epoch; [send] POSTs a JSON body;
/// [session] gives the events' current session ID (null when there is none) and [visitor] the visitor ID, so a
/// recording and its events share one session and visitor. [os] is "iOS" or "Android".
class ReplayController {
  /// Makes a controller and reads the saved settings and consent from [store].
  ReplayController({
    required int Function() clock,
    required Sender send,
    required SettingsStore store,
    required String? Function() session,
    required String? Function() visitor,
    required String os,
    Random? random,
  })  : _clock = clock,
        _send = send,
        _store = store,
        _session = session,
        _visitor = visitor,
        _os = os,
        _tab = randomHex(random ?? Random.secure(), 8) {
    // Text stays hidden until the site answers in this run: it may have been switched off since.
    final saved = _loadSettings();
    _settings = ReplaySettings(on: saved.on, sample: saved.sample, maskText: true);
    _consent = store.get(consentKey) == '1';
  }

  /// Store key of the saved replay settings.
  static const String settingsKey = 'replay_settings';

  /// Store key of the person's consent ("1" when given).
  static const String consentKey = 'replay_consent';

  /// The shortest time between two frames.
  static const int frameEveryMs = 1000;

  /// A chunk is sent after this long, even when it isn't full.
  static const int chunkEveryMs = 10000;

  /// The most frames in one chunk.
  static const int maxFrames = 30;

  /// The most nodes in one frame.
  static const int maxNodes = 400;

  /// The most characters of text in one node.
  static const int maxText = 200;

  /// The most characters of a screen name.
  static const int maxScreen = 100;

  /// The most unsent chunks kept in memory; the oldest is dropped beyond this.
  static const int maxBuffered = 3;

  /// Chunks per recording: seq runs from 0 to 299, then recording stops.
  static const int maxChunks = 300;

  /// The largest upload body in bytes.
  static const int maxBodyBytes = 256 * 1024;

  /// The most taps kept in one chunk.
  static const int maxTaps = 500;

  /// The wait before the one retry of a chunk.
  static const int retryMs = 10000;

  /// The longest Retry-After honoured.
  static const int maxRetryAfterMs = 60 * 60 * 1000;

  final int Function() _clock;
  final Sender _send;
  final SettingsStore _store;
  final String? Function() _session;
  final String? Function() _visitor;
  final String _os;

  /// This app launch's own random ID ("tab"): 8 hexadecimal characters.
  final String _tab;

  late ReplaySettings _settings;

  /// True once the site answered in this run: settings kept from an earlier one don't allow taps.
  bool _answered = false;

  late bool _consent;
  bool _optedOut = false;

  /// True after a 404 (the route is off): nothing more is captured in this app run.
  bool _stoppedForRun = false;

  /// Sessions not recorded any more in this app run: stopped by a 410 answer, or with all 300 chunks sent.
  final Set<String> _doneSids = {};

  String _siteId = '';
  String _appId = '';
  String _endpoint = '';

  /// The session being recorded, or null when none is.
  String? _sid;

  /// The last session recorded in this app run: when capture of it starts again (consent given again, say), its
  /// recording goes on with the next seq instead of starting over at 0.
  String? _lastSid;
  String _vid = '';
  int _startedAt = 0;
  int _nextSeq = 0;

  /// The open chunk's frames and taps, when it started and its approximate size in bytes.
  final List<Map<String, Object?>> _frames = [];
  final List<Map<String, Object?>> _taps = [];
  int _chunkStartedAt = 0;
  int _chunkBytes = 0;
  double _sw = 0;
  double _sh = 0;

  /// The last frame's screen name and nodes as JSON, to skip frames that show nothing new.
  String? _lastFrame;

  /// The same frame as it was sent, its size and the text setting it was last seen with, for a tap on a screen that has
  /// stood still since its chunk was sealed.
  ({Map<String, Object?> frame, int size, bool maskText})? _still;
  int _lastFrameAt = 0;

  /// The screen name frames are filed under (set by `Analytics.screen` and the navigator observer).
  String screenName = '';

  /// Sealed chunks waiting to be uploaded, oldest first. Memory only.
  final List<_Chunk> _buffer = [];
  bool _uploading = false;

  /// The settings in force (the latest /v1/app answer, or the saved one from an earlier run).
  ReplaySettings get settings => _settings;

  /// True once the person agreed to replay (in this app run or an earlier one).
  bool get consent => _consent;

  /// True when the site masks all text: capture must then send no text at all.
  bool get maskText => _settings.maskText;

  /// Unsent chunks in memory (for tests).
  int get buffered => _buffer.length;

  /// This launch's "tab" ID (for tests).
  String get tab => _tab;

  /// Sets (or changes) the site, app and host.
  void configure(String siteId, String appId, String host) {
    if (_siteId.isNotEmpty && (siteId != _siteId || appId != _appId)) drop();
    if (siteId != _siteId) _answered = false;
    _siteId = siteId;
    _appId = appId;
    _endpoint = '$host/v1/app/replay';
  }

  /// Takes the body of a 2xx /v1/app answer: its `replay` field (absent means off) becomes the settings in force
  /// and is saved for the next launch. Turning replay off, or a sample that leaves out the current session, stops
  /// capture and drops what was not sent.
  void applyAnswer(String? body) {
    Object? raw;
    try {
      final decoded = body == null || body.isEmpty ? null : jsonDecode(body);
      raw = decoded is Map ? decoded['replay'] : null;
    } catch (_) {
      raw = null;
    }
    applySettings(ReplaySettings.parse(raw));
  }

  /// Makes [s] the settings in force and saves them (settings only, never recording data).
  void applySettings(ReplaySettings s) {
    _settings = s;
    _answered = true;
    _store.set(settingsKey, jsonEncode(s.toJson()));
    final sid = _sid;
    if (!s.on || (sid != null && !isSampled(sid, s.sample))) drop();
  }

  /// Records the person's choice. Consent is saved; withdrawing it stops capture at once and drops every unsent
  /// chunk.
  void setConsent(bool value) {
    _consent = value;
    _store.set(consentKey, value ? '1' : null);
    if (!value) drop();
  }

  /// Opting out stops capture at once and drops every unsent chunk; opting in again allows capture (consent and
  /// the site's settings still apply).
  void setOptedOut(bool value) {
    _optedOut = value;
    if (value) drop();
  }

  /// Called by `Analytics.reset()`: ends the recording and drops every unsent chunk.
  void reset() => drop();

  /// Ends the current recording and forgets every frame, tap and chunk not yet sent.
  void drop() {
    _buffer.clear();
    _endRecording();
  }

  /// Forgets the open chunk and the recording it belongs to.
  void _endRecording() {
    _frames.clear();
    _taps.clear();
    _chunkBytes = 0;
    _sid = null;
    _lastFrame = null;
    _still = null;
  }

  /// The session to record now, or null when nothing may be captured: no consent, opted out, replay off, not
  /// configured, no current session, the session not in the sample, stopped by the service, or the recording full.
  String? _recordable() {
    if (!_consent || _optedOut || _stoppedForRun || !_settings.on || _siteId.isEmpty) return null;
    final sid = _session();
    if (sid == null || _doneSids.contains(sid) || !isSampled(sid, _settings.sample)) return null;
    return sid;
  }

  /// True when the capture code should take a frame now: capture is allowed and a second has passed since the last.
  bool wantsFrame() {
    if (_recordable() == null) return false;
    return _clock() - _lastFrameAt >= frameEveryMs;
  }

  /// Adds one frame: the [screen] it shows and its [nodes] (back to front), with the screen's size [sw] x [sh] in
  /// logical pixels. A keypad the app draws becomes one grey box. A frame equal to the last one is skipped. Nodes beyond
  /// 400 and text beyond 200 characters are cut. Returns true when the frame was kept.
  bool addFrame(List<Map<String, Object?>> nodes, {required double sw, required double sh, String? screen}) {
    final sid = _recordable();
    if (sid == null) return false;
    final now = _clock();
    if (sid != _sid) _startRecording(sid, now);
    final name = _cut(screen ?? screenName, maxScreen);
    // Too much on it to look for keypads: one grey box, like a screen that was cut short.
    final n = hideKeypads(<Map<String, Object?>>[
          for (final node in nodes.take(maxNodes))
            if (node['tx'] is String) {...node, 'tx': _cut(node['tx']! as String, maxText)} else node,
        ]) ??
        [
          <String, Object?>{'k': 'grey', 'x': 0, 'y': 0, 'w': sw, 'h': sh},
        ];
    final key = jsonEncode([name, n]);
    if (key == _lastFrame) {
      // It looks the same under this setting.
      if (_still case final last?) _still = (frame: last.frame, size: last.size, maskText: maskText);
      return false;
    }
    _lastFrame = key;
    _still = null;
    _lastFrameAt = now;
    final frame = <String, Object?>{'at': now, 's': name, 'n': n};
    final size = utf8.encode(jsonEncode(frame)).length + 1;
    // Room for the body's other fields and the taps.
    const reserve = 8 * 1024 + maxTaps * 48;
    if (size + reserve > maxBodyBytes) return false;
    if (_frames.isNotEmpty && _chunkBytes + size + reserve > maxBodyBytes) _seal();
    if (_recordable() == null) return false;
    if (_frames.isEmpty) _chunkStartedAt = now;
    _frames.add(frame);
    _chunkBytes += size;
    _still = (frame: frame, size: size, maskText: maskText);
    _sw = sw;
    _sh = sh;
    if (_frames.length >= maxFrames) _seal();
    return true;
  }

  /// True while a recording is running that could take another tap.
  bool get wantsTaps => _answered && _sid != null && _recordable() == _sid && _taps.length < maxTaps;

  /// The time now (ms epoch), for the moment a finger goes down.
  int now() => _clock();

  /// Adds a tap at ([x], [y]) in logical pixels, when a recording is running; [at] is when the finger went down. The
  /// caller has checked that the tap may be recorded (ReplayRecorder in capture.dart).
  void addTap(double x, double y, {int? at}) {
    final when = at ?? _clock();
    if (!wantsTaps || when < _startedAt) return; // from before this recording began
    if (_frames.isEmpty && !_reopen(when)) return;
    _taps.add({'at': when, 'x': _round(x), 'y': _round(y)});
  }

  /// Opens a chunk for a tap at time [at] on a screen that hasn't changed since its chunk was sealed: it starts with that
  /// same frame again, because a chunk needs one. False when there is none, or when the app has gone to another screen
  /// or the site changed its text setting since (the next frame isn't taken yet).
  bool _reopen(int at) {
    final last = _still;
    if (last == null || at < (last.frame['at']! as int) || last.maskText != maskText) return false;
    if (last.frame['s'] != _cut(screenName, maxScreen)) return false;
    _chunkStartedAt = _clock();
    _frames.add({...last.frame, 'at': at});
    _chunkBytes = last.size;
    return true;
  }

  /// Starts recording session [sid] at [now]: the open chunk of an earlier session is sealed first. A session
  /// recorded earlier in this app run goes on where it stopped (same start time, next seq).
  void _startRecording(String sid, int now) {
    if (_sid != null) _seal();
    _endRecording();
    _sid = sid;
    _vid = _visitor() ?? '';
    if (sid != _lastSid) {
      _lastSid = sid;
      _startedAt = now;
      _nextSeq = 0;
    }
  }

  /// Called about once a second: seals the open chunk once it is 10 seconds old and uploads what is due.
  Future<void> tick() async {
    if (_frames.isNotEmpty && _clock() - _chunkStartedAt >= chunkEveryMs) _seal();
    if (_recordable() != _sid && _sid != null) {
      // The session ended or capture was stopped: whatever the open chunk holds is still sent.
      _seal();
      _endRecording();
    }
    await _upload();
  }

  /// Seals the open chunk and uploads at once (the app went to the background).
  Future<void> flush() async {
    _seal();
    await _upload(force: true);
  }

  /// Turns the open chunk into an upload body and puts it in the buffer (dropping the oldest beyond 3).
  void _seal() {
    final sid = _sid;
    if (_frames.isEmpty || sid == null || _nextSeq >= maxChunks) {
      _frames.clear();
      _taps.clear();
      _chunkBytes = 0;
      return;
    }
    final body = <String, Object?>{
      'wv': 1,
      'site': _siteId,
      'app': _appId,
      'sid': sid,
      'vid': _vid,
      'tab': _tab,
      'seq': _nextSeq,
      'st': _startedAt,
      'os': _os,
      'lib': sdkLib,
      'sv': sdkVersion,
      'sw': _round(_sw),
      'sh': _round(_sh),
      'frames': List<Map<String, Object?>>.of(_frames),
      'taps': List<Map<String, Object?>>.of(_taps),
    };
    _nextSeq += 1;
    // seq 299 was the last chunk this recording may have.
    if (_nextSeq >= maxChunks) _doneSids.add(sid);
    _frames.clear();
    _taps.clear();
    _chunkBytes = 0;
    _buffer.add(_Chunk(body, sid));
    while (_buffer.length > maxBuffered) {
      _buffer.removeAt(0);
    }
  }

  /// Uploads buffered chunks in order and handles each answer: 2xx done; 410 stop this session and drop the
  /// buffer; 404 stop for this app run; 400/413 (and other refusals) drop the chunk; offline, 408, 429 or 5xx
  /// retry once after 10 seconds (or the Retry-After), then drop. [force] sends a waiting retry at once.
  Future<void> _upload({bool force = false}) async {
    if (_uploading || _endpoint.isEmpty) return;
    _uploading = true;
    try {
      while (_buffer.isNotEmpty) {
        final chunk = _buffer.first;
        final now = _clock();
        if (now < chunk.retryAt && !force) return;
        final answer = await _send(_endpoint, chunk.body);
        final code = answer?.code;
        if (code != null && code >= 200 && code < 300) {
          _buffer.remove(chunk);
        } else if (code == 410) {
          _doneSids.add(chunk.sid);
          drop();
        } else if (code == 404) {
          _stoppedForRun = true;
          drop();
        } else if (code == null || code == 408 || code == 429 || code >= 500) {
          if (chunk.retried) {
            _buffer.remove(chunk);
          } else {
            chunk.retried = true;
            final asked = (answer?.retryAfterMs ?? 0).clamp(0, maxRetryAfterMs);
            chunk.retryAt = _clock() + max(retryMs, asked);
            return;
          }
        } else {
          // 400, 413 and any other refusal: this chunk can't succeed.
          _buffer.remove(chunk);
        }
        force = false;
      }
    } finally {
      _uploading = false;
    }
  }

  /// The saved settings, or [ReplaySettings.off] when there are none (a first launch).
  ReplaySettings _loadSettings() {
    final text = _store.get(settingsKey);
    if (text == null) return ReplaySettings.off;
    try {
      return ReplaySettings.parse(jsonDecode(text));
    } catch (_) {
      return ReplaySettings.off;
    }
  }

  /// [text] cut to at most [n] characters.
  static String _cut(String text, int n) => text.length <= n ? text : text.substring(0, n);

  /// [v] rounded to one decimal, to keep bodies small.
  static num _round(double v) => (v * 10).roundToDouble() / 10;
}
