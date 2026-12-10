/// The SDK's event logic without Flutter in it: sessions, the queue of events (kept in storage between app runs),
/// batching, sending with retries and the SDK's own failure reports.
///
/// This is a line-by-line port of the Android SDK's `Tracker.kt` 1.3.0, so both SDKs behave the same way.
/// `Analytics` (the public class) runs every call of this class one after another, so nothing here needs a lock;
/// unit tests drive it directly with a fake clock, a fake sender and fake stores.
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:math';

/// The SDK's version, sent as `sv` in every body. Must match `version` in pubspec.yaml (see README "Releasing").
const String sdkVersion = '1.0.0';

/// The library name sent as `lib` in every body, so the service can tell Flutter apps from native ones.
const String sdkLib = 'flutter';

/// Where the random visitor ID is kept between app runs (the app's private preferences on a device).
abstract interface class VisitorStore {
  /// The saved visitor ID, or null when there is none (or the store isn't ready yet).
  String? get();

  /// Saves [id]; does nothing when the store isn't ready yet.
  void set(String id);

  /// Forgets the saved visitor ID.
  void clear();
}

/// Where the waiting events are kept between app runs (the app's private preferences on a device).
abstract interface class QueueStore {
  /// The saved text, or null when there is none (or the store isn't ready yet).
  String? load();

  /// Replaces the saved text with [text]; null removes it. Does nothing when the store isn't ready yet.
  void save(String? text);
}

/// What the service answered: the HTTP status, the wait it asked for (Retry-After, in milliseconds) and the body.
class Answer {
  /// Makes an answer with HTTP status [code], an optional wait [retryAfterMs] and the answer's [body] text.
  const Answer(this.code, {this.retryAfterMs, this.body});

  /// The HTTP status code, e.g. 202.
  final int code;

  /// The Retry-After header turned into milliseconds, or null when the service sent none.
  final int? retryAfterMs;

  /// The answer's body text, or null when it had none (or it wasn't read).
  final String? body;
}

/// Sends [body] as JSON to [url] and returns the service's [Answer], or null when there was no answer (offline).
typedef Sender = Future<Answer?> Function(String url, Map<String, Object?> body);

/// One event waiting to be sent: its JSON (without the offset, which is worked out when it is sent), when it
/// happened, and the session and visitor it belongs to. [vid] is null for events tracked before `configure()`,
/// when the saved visitor ID can't be read yet; those take the visitor ID once it can.
class Pending {
  /// Makes a waiting event from its JSON [event], its time [at] (ms since the epoch), session [sid] and visitor [vid].
  Pending(this.event, this.at, this.sid, this.vid);

  /// The event's JSON fields as `/v1/app` reads them (without `o`).
  final Map<String, Object?> event;

  /// When the event happened, in milliseconds since the epoch.
  final int at;

  /// The session the event belongs to.
  final String sid;

  /// The visitor the event belongs to, or null when it was tracked before the visitor ID could be read.
  final String? vid;

  /// The batch this event was first tried in ("b"), or null before its first try. A batch keeps its ID and its
  /// members on every retry, also after a restart, so /v1/app can recognise a batch it already took (an answer
  /// lost on the way back) and count it once.
  String? batch;
}

/// Sessions, queue and sending. [send] POSTs a JSON body and returns the service's [Answer], or null when there was
/// no answer (offline). [clock] is milliseconds since the epoch. [os] is "iOS" or "Android"; [osVersion] is the
/// operating system's version for failure reports. [onAnswer] receives the body of every 2xx answer from /v1/app
/// (the replay settings travel in it).
class Tracker {
  /// Makes a tracker that is not configured yet; it queues events until [configure] is called.
  Tracker({
    required int Function() clock,
    required Sender send,
    required VisitorStore visitors,
    required QueueStore saved,
    required String os,
    required String osVersion,
    required String Function() language,
    void Function(String? body)? onAnswer,
    Random? random,
  })  : _clock = clock,
        _send = send,
        _visitors = visitors,
        _saved = saved,
        _os = os,
        _osVersion = osVersion,
        _language = language,
        _onAnswer = onAnswer,
        _random = random ?? Random.secure();

  /// Inactivity that ends a session.
  static const int sessionMs = 30 * 60 * 1000;

  /// The most events kept while they can't be sent; the oldest go first beyond this.
  static const int maxQueue = 1000;

  /// Events per batch: /v1/app reads at most 50.
  static const int maxBatch = 50;

  /// Queued events that start a send at once instead of waiting for the next timer tick.
  static const int sendAt = 20;

  /// Batches sent in one go, so one flush can't keep the app busy for long.
  static const int maxBatchesPerFlush = 5;

  /// Events older than this are dropped instead of sent: /v1/app dates an app event at most a day back
  /// (86,400,000 ms). 86,000 s leaves room for clock drift and the request's own time; the same as iOS and Android.
  static const int maxAgeMs = 86000 * 1000;

  /// The first wait after a failed send: 10 s, doubling after each further failure.
  static const int firstRetryMs = 10000;

  /// The longest wait between failed sends: 5 minutes.
  static const int maxRetryMs = 5 * 60 * 1000;

  /// The longest Retry-After the SDK honours, so a wrong header can't stop sending for long.
  static const int maxRetryAfterMs = 60 * 60 * 1000;

  /// The SDK's own failure reports per app run.
  static const int maxReports = 3;

  final int Function() _clock;
  final Sender _send;
  final VisitorStore _visitors;
  final QueueStore _saved;
  final String _os;
  final String _osVersion;
  final String Function() _language;
  final void Function(String? body)? _onAnswer;
  final Random _random;

  final ListQueue<Pending> _queue = ListQueue<Pending>();
  String _siteId = '';
  String _appId = '';
  String _endpoint = '';
  String _errorsEndpoint = '';
  int _reportsLeft = maxReports;
  String _session = '';
  int _lastActivity = 0;
  int _screenCount = 0;
  String _screenPath = '';
  String? _visitor;
  int _failures = 0;
  int _retryAt = 0;

  /// True once the saved queue has been read back (the first configure()).
  bool _restored = false;

  /// True when the queue changed since it was last saved.
  bool _dirty = false;

  /// True when reset() was called before configure(), when the saved visitor ID couldn't be cleared yet.
  bool _clearOnConfigure = false;

  /// True while the person has opted out: nothing is tracked and nothing waits to be sent.
  bool _optedOut = false;

  /// Number of events waiting to be sent (for tests).
  int get queued => _queue.length;

  /// True once [configure] has been called.
  bool get _configured => _siteId.isNotEmpty;

  /// True while the person has opted out (see [setOptedOut]).
  bool get optedOut => _optedOut;

  /// The current session's ID, or null when there is none or it ended (30 minutes without an event).
  /// Session replay records under this ID, so a recording and its events share one session.
  String? get activeSession {
    if (_session.isEmpty || _clock() - _lastActivity > sessionMs) return null;
    return _session;
  }

  /// Sets (or changes) the site, app and host. A changed host or site starts sending again at once.
  void configure(String siteId, String appId, String host) {
    _siteId = siteId;
    _appId = appId;
    _endpoint = '$host/v1/app';
    _errorsEndpoint = '$host/v1/errors';
    _failures = 0;
    _retryAt = 0;
    if (_clearOnConfigure) {
      _clearOnConfigure = false;
      _visitors.clear();
    }
    if (!_restored) {
      _restored = true;
      _restore();
    }
  }

  /// A screen view (counted like a page view, path `/<name>`).
  Future<void> screen(String name) async {
    if (_optedOut) return;
    _touchSession();
    _screenCount += 1;
    _screenPath = '/${name.replaceAll(' ', '-')}';
    final e = <String, Object?>{'t': 'pv', 'p': _screenPath, 'n': _screenCount};
    // The session's second screen marks it as not a bounce (counted once, like the website tag).
    if (_screenCount == 2) e['nb'] = 1;
    await _push(e);
  }

  /// A named event with text, number or true/false properties, and optional revenue.
  Future<void> track(String name, Map<String, Object?> props, {double? revenue, String? currency}) async {
    if (_optedOut) return;
    _touchSession();
    final pr = <String, Object?>{};
    props.forEach((k, v) {
      if (v is String || v is bool) {
        pr[k] = v;
      } else if (v is num) {
        // JSON has no NaN or infinity, so such numbers are left out.
        if (v.isFinite) pr[k] = v;
      }
    });
    if (revenue != null && revenue.isFinite) pr['revenue'] = revenue;
    if (currency != null) pr['currency'] = currency;
    await _push(<String, Object?>{'t': 'ev', 'nm': name, 'pr': pr, 'p': _screenPath});
  }

  /// Forgets the visitor ID and ends the session. Events already queued keep the visitor they were tracked as.
  /// Before [configure] the saved ID can't be reached yet, so it is cleared as soon as configure() runs.
  void reset() {
    if (!_configured) _clearOnConfigure = true;
    _visitors.clear();
    _visitor = null;
    _session = '';
  }

  /// Turns opting out on or off. Opting out drops every waiting event (and their saved copy) and ignores new
  /// ones until it is turned off again. The `Analytics` class keeps the choice between app runs.
  void setOptedOut(bool value) {
    _optedOut = value;
    if (!value) return;
    _queue.clear();
    _session = '';
    _dirty = true;
    _save();
  }

  /// Sends what is queued, in batches of one session and visitor each. After a failed send the timer's flushes
  /// wait out the retry delay; a [force]d one (the app's own flush() or going to the background) tries at once.
  /// A batch that couldn't be delivered (offline, 408, 409 "still in progress", 429, 5xx) stays queued with its
  /// batch ID for the next try, no sooner than the service's Retry-After; one the service refused for good (another
  /// 4xx) is dropped and reported, as is the first 5xx of a run of failures. Any 2xx, including "duplicate" (the
  /// service already had this batch), finishes the batch.
  Future<void> flush({bool force = false}) async {
    if (!_configured) return;
    await _sendQueued(force);
    _save();
  }

  /// The sending part of [flush].
  Future<void> _sendQueued(bool force) async {
    var batches = 0;
    while (_queue.isNotEmpty && batches < maxBatchesPerFlush) {
      final now = _clock();
      if (now < _retryAt && !(force && batches == 0)) return;
      while (_queue.isNotEmpty && now - _queue.first.at > maxAgeMs) {
        _queue.removeFirst();
        _dirty = true;
      }
      if (_queue.isEmpty) return;
      final batch = _nextBatch();
      final answer = await _send(_endpoint, _body(batch, now));
      final code = answer?.code;
      if (code == null || code == 408 || code == 409 || code == 429 || code >= 500) {
        _failures += 1;
        final asked = (answer?.retryAfterMs ?? 0).clamp(0, maxRetryAfterMs);
        _retryAt = now + max(_retryDelay(), asked);
        // Offline and "slow down" are normal; a server error is ours, so the first one is reported.
        if (code != null && code >= 500 && _failures == 1) {
          await _report('flush', 'http_$code', 'The service failed a batch with HTTP $code');
        }
        return;
      }
      for (var i = 0; i < batch.length; i++) {
        _queue.removeFirst();
      }
      _dirty = true;
      _failures = 0;
      _retryAt = 0;
      if (code >= 200 && code < 300) _onAnswer?.call(answer!.body);
      // A refusal is a failure of ours or of the app's setup: report it (the batch can't succeed later).
      if (code >= 400) await _report('flush', 'http_$code', 'The service refused a batch with HTTP $code');
      batches += 1;
    }
  }

  /// The wait before the next send after [_failures] failed sends in a row.
  int _retryDelay() {
    final doublings = (_failures - 1).clamp(0, 10);
    return min(firstRetryMs << doublings, maxRetryMs);
  }

  /// The visitor ID: the saved one, else a new random one (saved). Null before [configure].
  /// A privacy request can name this ID to find the person's data.
  String? get visitorId {
    if (!_configured) return null;
    final known = _visitor;
    if (known != null) return known;
    var id = _visitors.get();
    if (id == null) {
      id = _randomHex(32);
      _visitors.set(id);
    }
    _visitor = id;
    return id;
  }

  /// Starts a new session after 30 minutes without activity (or after [reset]).
  void _touchSession() {
    final now = _clock();
    if (_session.isEmpty || now - _lastActivity > sessionMs) {
      _session = _randomHex(32);
      _screenCount = 0;
    }
    _lastActivity = now;
  }

  /// Queues [e], dropping the oldest events beyond [maxQueue], and sends once enough are waiting.
  Future<void> _push(Map<String, Object?> e) async {
    // Each event's own ID ("id"), so the stored data can tell a repeat from a second event (/v1/app keeps it).
    e['id'] = _randomHex(16);
    _queue.addLast(Pending(e, _clock(), _session, visitorId));
    _dirty = true;
    while (_queue.length > maxQueue) {
      _queue.removeFirst();
    }
    if (_queue.length >= sendAt) await flush();
  }

  /// Writes the queue to the store when it changed (after each flush, so at most every 10 seconds, and when the app
  /// goes to the background). An empty queue removes the saved copy.
  void _save() {
    if (!_dirty) return;
    _dirty = false;
    if (_queue.isEmpty) {
      _saved.save(null);
      return;
    }
    final list = [
      for (final p in _queue) {'e': p.event, 'at': p.at, 'sid': p.sid, 'vid': p.vid ?? '', 'b': p.batch ?? ''}, // not sent
    ];
    _saved.save(jsonEncode(list));
  }

  /// Puts the events saved by an earlier app run in front of anything tracked since (they are older), keeping the
  /// newest [maxQueue]. A saved copy that can't be read is dropped rather than failing; events too old to send
  /// are dropped by the next flush.
  void _restore() {
    final text = _saved.load();
    if (text == null) return;
    final earlier = <Pending>[];
    try {
      final list = jsonDecode(text) as List<Object?>;
      for (final item in list) {
        final o = item! as Map<String, Object?>;
        final vid = o['vid'] as String?;
        final p = Pending(
          Map<String, Object?>.from(o['e']! as Map),
          (o['at']! as num).toInt(),
          o['sid']! as String,
          vid == null || vid.isEmpty ? null : vid,
        );
        final b = o['b'] as String?;
        p.batch = b == null || b.isEmpty ? null : b;
        earlier.add(p);
      }
    } catch (_) {
      _saved.save(null);
      return;
    }
    for (final p in earlier.reversed) {
      _queue.addFirst(p);
    }
    while (_queue.length > maxQueue) {
      _queue.removeFirst();
    }
    _dirty = true;
  }

  /// The next batch. A batch tried before is sent again exactly as it was (its ID and the members still queued);
  /// otherwise the first events that share one session and visitor, at most [maxBatch], become a new batch with a
  /// new ID, and the queue is saved at once so the ID is on disk before the batch is sent.
  List<Pending> _nextBatch() {
    final first = _queue.first;
    final id0 = first.batch;
    if (id0 != null) return _queue.takeWhile((p) => p.batch == id0).take(maxBatch).toList();
    final vid = first.vid ?? visitorId;
    final batch = <Pending>[];
    for (final p in _queue) {
      if (batch.length >= maxBatch || p.batch != null || p.sid != first.sid || (p.vid ?? visitorId) != vid) break;
      batch.add(p);
    }
    final id = _randomHex(32);
    for (final p in batch) {
      p.batch = id;
    }
    _dirty = true;
    // Saved before the first send, not after: if the app is killed while that request is in flight (the case
    // batch IDs exist for), the next run must resend these events under this ID, or they'd be counted twice.
    _save();
    return batch;
  }

  /// [n] random hexadecimal characters.
  String _randomHex(int n) => randomHex(_random, n);

  /// The /v1/app body for [batch]: each event gets its age in milliseconds as "o".
  Map<String, Object?> _body(List<Pending> batch, int now) {
    final ev = [
      for (final p in batch) {...p.event, 'o': max(0, now - p.at)},
    ];
    final first = batch.first;
    return <String, Object?>{
      'v': 1,
      'site': _siteId,
      'app': _appId,
      'b': first.batch,
      'sid': first.sid,
      'vid': first.vid ?? visitorId,
      'ev': ev,
      'os': _os,
      'lang': _language(),
      'sv': sdkVersion,
      'lib': sdkLib,
    };
  }

  /// Reports a failure of this SDK itself to the platform (POST /v1/errors): at most 3 an app run, nothing about
  /// the person or their events.
  Future<void> _report(String step, String name, String message) async {
    if (_reportsLeft <= 0) return;
    _reportsLeft -= 1;
    final body = <String, Object?>{
      'v': 1,
      'src': sdkLib,
      'sv': sdkVersion,
      'where': step,
      'name': name,
      'msg': message,
      'site': _siteId,
      'os': '$_os $_osVersion'.trim(),
    };
    await _send(_errorsEndpoint, body);
  }
}

/// [n] random lower-case hexadecimal characters from [random] (use a secure generator on a device).
String randomHex(Random random, int n) {
  const digits = '0123456789abcdef';
  final out = StringBuffer();
  for (var i = 0; i < n; i++) {
    out.write(digits[random.nextInt(16)]);
  }
  return out.toString();
}
