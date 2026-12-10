// Unit tests for Tracker (the SDK's event logic): batches as /v1/app reads them, sessions, the queue's limits,
// retries after failed sends and the SDK's own failure reports. A fake clock and a fake sender stand in for the
// device. The same cases as the Android SDK's TrackerTest.kt.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:metricsensei_analytics/src/tracker.dart';

/// One request the fake sender received.
class Sent {
  /// Records a request to [url] with [body].
  Sent(this.url, this.body);

  /// Where it went.
  final String url;

  /// What it held (a JSON copy, so later changes don't show).
  final Map<String, dynamic> body;
}

/// A fake visitor store: [saved] is the saved ID.
class FakeVisitors implements VisitorStore {
  /// The saved ID, null when there is none.
  String? saved;

  @override
  String? get() => saved;

  @override
  void set(String id) => saved = id;

  @override
  void clear() => saved = null;
}

/// The fake saved-queue file: [file] is its text, null when there is none.
class FakeDisk implements QueueStore {
  /// The saved text.
  String? file;

  /// How many times it was written.
  int writes = 0;

  @override
  String? load() => file;

  @override
  void save(String? text) {
    file = text;
    writes += 1;
  }
}

void main() {
  const host = 'https://analytics.api.dev.metricsensei.com';
  late int now;
  late List<Sent> sent;
  int? answer;
  int? retryAfter;
  late FakeVisitors store;
  late FakeDisk disk;
  late Tracker tracker;

  /// A tracker sharing this test's clock, sender and stores, not configured yet (a new "app run").
  Tracker newTracker({Sender? send}) => Tracker(
        clock: () => now,
        send: send ??
            (url, body) async {
              sent.add(Sent(url, jsonDecode(jsonEncode(body)) as Map<String, dynamic>));
              final code = answer;
              return code == null ? null : Answer(code, retryAfterMs: retryAfter);
            },
        visitors: store,
        saved: disk,
        os: 'Android',
        osVersion: '15',
        language: () => 'en-US',
      );

  /// Batches sent to /v1/app (not failure reports).
  List<Map<String, dynamic>> batches() => [for (final s in sent) if (s.url.endsWith('/v1/app')) s.body];

  /// Failure reports sent to /v1/errors.
  List<Map<String, dynamic>> reports() => [for (final s in sent) if (s.url.endsWith('/v1/errors')) s.body];

  /// The events of batch [b].
  List<Map<String, dynamic>> ev(Map<String, dynamic> b) => (b['ev'] as List).cast<Map<String, dynamic>>();

  final hex32 = RegExp(r'^[0-9a-f]{32}$');

  setUp(() {
    now = 1700000000000;
    sent = [];
    answer = 202;
    retryAfter = null;
    store = FakeVisitors();
    disk = FakeDisk();
    tracker = newTracker();
    tracker.configure('MS-APP00001', 'com.acme.shop', host);
  });

  test('a batch has the fields v1 app reads and each event its age', () async {
    await tracker.screen('Home Page');
    now += 1500;
    await tracker.track('Purchase', {'plan': 'pro', 'seats': 3, 'trial': true}, revenue: 49.9, currency: 'USD');
    await tracker.flush();
    final body = batches().single;
    expect(body.keys.toSet(), {'v', 'site', 'app', 'b', 'sid', 'vid', 'ev', 'os', 'lang', 'sv', 'lib'});
    expect(body['v'], 1);
    expect(body['site'], 'MS-APP00001');
    expect(body['app'], 'com.acme.shop');
    expect(body['os'], 'Android');
    expect(body['lang'], 'en-US');
    expect(body['sv'], '1.0.0');
    expect(body['lib'], 'flutter');
    expect(hex32.hasMatch(body['sid'] as String), isTrue);
    expect(hex32.hasMatch(body['vid'] as String), isTrue);
    final pv = ev(body)[0];
    expect(pv['t'], 'pv');
    expect(pv['p'], '/Home-Page');
    expect(pv['n'], 1);
    expect(pv['o'], 1500);
    expect(pv.containsKey('at'), isFalse);
    expect(pv.keys.toSet(), {'t', 'p', 'n', 'id', 'o'});
    final e = ev(body)[1];
    expect(e.keys.toSet(), {'t', 'nm', 'pr', 'p', 'id', 'o'});
    expect(e['t'], 'ev');
    expect(e['nm'], 'Purchase');
    expect(e['p'], '/Home-Page');
    expect(e['o'], 0);
    expect(e['pr'], {'plan': 'pro', 'seats': 3, 'trial': true, 'revenue': 49.9, 'currency': 'USD'});
    expect(tracker.queued, 0);
  });

  test("numbers JSON can't hold are left out instead of failing the event", () async {
    await tracker.track('Odd', {'bad': double.nan, 'inf': double.infinity, 'ok': 1, 'list': [1]}, revenue: double.nan);
    await tracker.flush();
    expect((ev(batches().single)[0]['pr'] as Map).keys.toSet(), {'ok'});
  });

  test('the second screen of a session marks it not a bounce, once', () async {
    await tracker.screen('A');
    await tracker.screen('B');
    await tracker.screen('C');
    await tracker.flush();
    final e = ev(batches().single);
    expect(e[0].containsKey('nb'), isFalse);
    expect(e[1]['nb'], 1);
    expect(e[2].containsKey('nb'), isFalse);
  });

  test('30 minutes without activity starts a new session, sent in its own batch', () async {
    await tracker.screen('A');
    now += Tracker.sessionMs + 1;
    await tracker.screen('B');
    await tracker.flush();
    expect(batches().length, 2);
    expect(batches()[0]['sid'], isNot(batches()[1]['sid']));
    expect(ev(batches()[1])[0]['n'], 1);
  });

  test('reset makes a new visitor but queued events keep the one they were tracked as', () async {
    await tracker.screen('A');
    tracker.reset();
    await tracker.screen('B');
    await tracker.flush();
    expect(batches().length, 2);
    expect(batches()[0]['vid'], isNot(batches()[1]['vid']));
    expect(batches()[1]['vid'], store.saved);
  });

  test('the visitor ID is kept between runs', () async {
    store.saved = 'b' * 32;
    await tracker.screen('A');
    await tracker.flush();
    expect(batches().single['vid'], 'b' * 32);
  });

  test('events from before configure wait and then go with the saved visitor', () async {
    final early = newTracker();
    store.saved = 'c' * 32;
    await early.screen('A');
    await early.flush();
    expect(sent, isEmpty);
    early.configure('MS-APP00001', 'com.acme.shop', 'https://h');
    await early.flush();
    expect(batches().single['vid'], 'c' * 32);
  });

  test('20 waiting events send at once and batches hold at most 50', () async {
    for (var i = 0; i < 19; i++) {
      await tracker.track('e$i', {});
    }
    expect(sent, isEmpty);
    await tracker.track('e19', {});
    expect(ev(batches().single).length, 20);
    sent.clear();
    answer = null; // offline, so events pile up past one batch
    for (var i = 0; i < 120; i++) {
      await tracker.track('x$i', {});
    }
    answer = 202;
    now += Tracker.maxRetryMs;
    await tracker.flush();
    expect(batches().every((b) => ev(b).length <= Tracker.maxBatch), isTrue);
    expect(batches().skip(1).fold<int>(0, (n, b) => n + ev(b).length), 120);
    expect(tracker.queued, 0);
  });

  test('offline keeps the events and retries after a growing wait', () async {
    answer = null;
    await tracker.screen('A');
    await tracker.flush();
    expect(sent.length, 1);
    expect(tracker.queued, 1);
    await tracker.flush(); // inside the wait: no request
    expect(sent.length, 1);
    now += Tracker.firstRetryMs;
    await tracker.flush();
    expect(sent.length, 2);
    now += Tracker.firstRetryMs; // the second wait is twice as long
    await tracker.flush();
    expect(sent.length, 2);
    now += Tracker.firstRetryMs;
    answer = 202;
    await tracker.flush();
    expect(sent.length, 3);
    expect(tracker.queued, 0);
    expect(reports(), isEmpty); // being offline is never reported
  });

  test('the wait never goes past five minutes', () async {
    answer = null;
    await tracker.screen('A');
    for (var i = 0; i < 12; i++) {
      await tracker.flush();
      now += Tracker.maxRetryMs;
    }
    expect(sent.length, 12);
  });

  test('429 and 5xx keep the batch, a 5xx is reported once per run of failures', () async {
    await tracker.screen('A');
    answer = 429;
    await tracker.flush();
    expect(tracker.queued, 1);
    expect(reports(), isEmpty);
    answer = 503;
    now += Tracker.maxRetryMs;
    await tracker.flush();
    now += Tracker.maxRetryMs;
    await tracker.flush();
    expect(tracker.queued, 1);
    expect(reports(), isEmpty); // the 503s came after a 429 in the same run of failures
    answer = 202;
    now += Tracker.maxRetryMs;
    await tracker.flush();
    answer = 500;
    await tracker.screen('B');
    await tracker.flush();
    now += Tracker.maxRetryMs;
    await tracker.flush();
    expect(reports().length, 1);
    expect(reports().single['name'], 'http_500');
  });

  test('a refusal drops the batch and is reported without anything about the person', () async {
    answer = 404;
    await tracker.screen('A');
    await tracker.flush();
    expect(tracker.queued, 0);
    final r = reports().single;
    expect(r.keys.toSet(), {'v', 'src', 'sv', 'where', 'name', 'msg', 'site', 'os'});
    expect(r['v'], 1);
    expect(r['src'], 'flutter');
    expect(r['sv'], '1.0.0');
    expect(r['where'], 'flush');
    expect(r['name'], 'http_404');
    expect(r['site'], 'MS-APP00001');
    expect(r['os'], 'Android 15');
  });

  test('at most three reports an app run', () async {
    answer = 400;
    for (var i = 0; i < 5; i++) {
      await tracker.screen('S$i');
      await tracker.flush();
    }
    expect(reports().length, 3);
  });

  test('the queue keeps the newest 1000 events', () async {
    answer = null;
    await tracker.flush(); // nothing queued: no request, no wait
    await tracker.track('first', {});
    await tracker.flush(); // starts the wait, so pushes don't send
    for (var i = 0; i < Tracker.maxQueue + 10; i++) {
      await tracker.track('e$i', {});
    }
    expect(tracker.queued, Tracker.maxQueue);
    answer = 202;
    now += Tracker.maxRetryMs;
    await tracker.flush();
    // batches[0] was the offline try; the oldest 11 ("first", e0..e9) were dropped.
    expect(ev(batches()[1])[0]['nm'], 'e10');
  });

  test('events older than 86,000 seconds are dropped, not sent with a wrong time', () async {
    answer = null;
    await tracker.screen('Old');
    await tracker.flush();
    now += Tracker.maxAgeMs + 1;
    await tracker.screen('New');
    answer = 202;
    await tracker.flush();
    final e = ev(batches().last);
    expect(e.length, 1);
    expect(e[0]['p'], '/New');
  });

  test('configure again clears the wait so a new host is tried at once', () async {
    answer = null;
    await tracker.screen('A');
    await tracker.flush();
    answer = 202;
    tracker.configure('MS-APP00001', 'com.acme.shop', 'https://analytics.api.metricsensei.com');
    await tracker.flush();
    expect(sent.last.url, 'https://analytics.api.metricsensei.com/v1/app');
    expect(tracker.queued, 0);
  });

  test("a forced flush tries at once despite the wait, the timer's doesn't", () async {
    answer = null;
    await tracker.screen('A');
    await tracker.flush();
    await tracker.flush();
    expect(sent.length, 1);
    answer = 202;
    await tracker.flush(force: true);
    expect(sent.length, 2);
    expect(tracker.queued, 0);
  });

  test('waiting events survive a restart and go out after configure', () async {
    answer = null;
    await tracker.screen('A');
    await tracker.flush();
    expect(disk.file, contains('/A'));
    expect(disk.file, isNot(contains('"o"'))); // saved without an offset
    final next = newTracker();
    await next.screen('B'); // tracked before configure in the new run: goes after the saved one
    answer = 202;
    now += 1000;
    next.configure('MS-APP00001', 'com.acme.shop', 'https://h');
    await next.flush();
    final pages = [for (final b in batches()) for (final e in ev(b)) e['p']];
    expect(pages, ['/A', '/A', '/B']); // the offline try, then the restored one, then the new one
    expect(batches().skip(1).map((b) => b['sid']).toSet().length, 2); // two sessions, two batches
    expect(disk.file, isNull); // everything sent: the saved copy is gone
  });

  test('the file is written once per flush, not per event', () async {
    for (var i = 0; i < 5; i++) {
      await tracker.track('e$i', {});
    }
    expect(disk.writes, 0);
    answer = null;
    await tracker.flush();
    // Once before the send (the new batch ID) and that's it: the failed send changed nothing more.
    expect(disk.writes, 1);
    await tracker.flush(); // nothing changed
    expect(disk.writes, 1);
  });

  test("a saved file that can't be read is dropped", () {
    disk.file = '{not json';
    final next = newTracker();
    next.configure('MS-APP00001', 'com.acme.shop', 'https://h');
    expect(disk.file, isNull);
    expect(next.queued, 0);
  });

  test('saved events too old to send are dropped after a restart', () async {
    answer = null;
    await tracker.screen('A');
    await tracker.flush();
    now += Tracker.maxAgeMs + 1;
    answer = 202;
    final next = newTracker();
    next.configure('MS-APP00001', 'com.acme.shop', 'https://h');
    await next.flush();
    expect(batches().length, 1); // only the first offline try
    expect(disk.file, isNull);
  });

  test('reset before configure still forgets the saved visitor', () async {
    store.saved = 'd' * 32;
    final next = newTracker();
    next.reset(); // the store isn't ready yet on a device: preferences are opened by configure()
    store.saved = 'd' * 32; // stands in for the copy a real store couldn't clear yet
    next.configure('MS-APP00001', 'com.acme.shop', 'https://h');
    await next.screen('A');
    await next.flush();
    final vid = batches().single['vid'];
    expect(vid, isNot('d' * 32));
    expect(vid, store.saved);
  });

  test('every event has its own ID and every batch one ID', () async {
    await tracker.screen('A');
    await tracker.track('e', {});
    await tracker.flush();
    final body = batches().single;
    expect(hex32.hasMatch(body['b'] as String), isTrue);
    final ids = [for (final e in ev(body)) e['id'] as String];
    expect(ids.every(RegExp(r'^[0-9a-f]{16}$').hasMatch), isTrue);
    expect(ids[0], isNot(ids[1]));
    await tracker.screen('B');
    await tracker.flush();
    expect(batches()[0]['b'], isNot(batches()[1]['b']));
  });

  test('a retried batch keeps its ID and its members, even with new events waiting', () async {
    answer = null;
    await tracker.screen('A');
    await tracker.screen('B');
    await tracker.flush();
    await tracker.screen('C'); // same session: would join the batch if it weren't fixed
    answer = 202;
    await tracker.flush(force: true);
    final b = batches();
    expect(b.length, 3);
    expect(b[0]['b'], b[1]['b']);
    expect(ev(b[0])[0]['id'], ev(b[1])[0]['id']);
    expect(ev(b[1]).length, 2);
    expect(ev(b[2])[0]['p'], '/C');
    expect(b[1]['b'], isNot(b[2]['b']));
  });

  test('a new batch ID is saved before the send, so a kill mid-send resends it under the same ID', () async {
    // The app is killed while the first request is in flight: the saved queue is whatever was saved by then.
    String? fileAtSend;
    final dying = newTracker(
      send: (url, body) async {
        if (url.endsWith('/v1/app') && fileAtSend == null) fileAtSend = disk.file;
        sent.add(Sent(url, jsonDecode(jsonEncode(body)) as Map<String, dynamic>));
        return null;
      },
    );
    dying.configure('MS-APP00001', 'com.acme.shop', host);
    for (var i = 0; i < 3; i++) {
      await dying.screen('S$i');
    }
    sent.clear();
    await dying.flush(force: true);
    final firstId = batches().single['b'] as String;
    expect(fileAtSend, contains(firstId));

    disk.file = fileAtSend;
    sent.clear();
    answer = 202;
    tracker = newTracker();
    tracker.configure('MS-APP00001', 'com.acme.shop', host);
    await tracker.flush(force: true);
    expect(batches().single['b'], firstId);
    expect(ev(batches().single).length, 3);
  });

  test('a batch keeps its ID across a restart', () async {
    answer = null;
    await tracker.screen('A');
    await tracker.flush();
    final first = batches().single;
    final next = newTracker();
    answer = 202;
    next.configure('MS-APP00001', 'com.acme.shop', 'https://h');
    await next.flush();
    expect(batches().last['b'], first['b']);
    expect(ev(batches().last)[0]['id'], ev(first)[0]['id']);
  });

  test('a duplicate answer finishes the batch', () async {
    await tracker.screen('A');
    answer = 202; // the service says {"accepted":0,"duplicate":true}: it already counted this batch
    await tracker.flush();
    expect(tracker.queued, 0);
    expect(reports(), isEmpty);
  });

  test("409 in progress is retried after the service's Retry-After and never reported", () async {
    await tracker.screen('A');
    answer = 409;
    retryAfter = 30000;
    await tracker.flush();
    expect(tracker.queued, 1);
    now += Tracker.firstRetryMs; // our own wait is over, the service's isn't
    await tracker.flush();
    expect(sent.length, 1);
    now += 20000;
    answer = 202;
    retryAfter = null;
    await tracker.flush();
    expect(sent.length, 2);
    expect(batches()[0]['b'], batches()[1]['b']);
    expect(tracker.queued, 0);
    expect(reports(), isEmpty);
  });

  test('a Retry-After longer than an hour is capped', () async {
    await tracker.screen('A');
    answer = 503;
    retryAfter = 24 * 3600 * 1000;
    await tracker.flush();
    answer = 202;
    now += Tracker.maxRetryAfterMs;
    await tracker.flush();
    expect(tracker.queued, 0);
  });

  test('nothing is sent before configure', () async {
    final t = newTracker();
    for (var i = 0; i < 25; i++) {
      await t.track('e', {});
    }
    await t.flush();
    expect(sent, isEmpty);
    expect(store.saved, isNull);
  });

  // Flutter additions (not in Tracker.kt): opting out, the replay answer hook and the replay session.

  test('opting out drops waiting events and ignores new ones until opting in', () async {
    answer = null;
    await tracker.screen('A');
    await tracker.flush();
    expect(disk.file, isNotNull);
    tracker.setOptedOut(true);
    expect(tracker.queued, 0);
    expect(disk.file, isNull);
    await tracker.screen('B');
    expect(tracker.queued, 0);
    tracker.setOptedOut(false);
    await tracker.screen('C');
    expect(tracker.queued, 1);
  });

  test('a 2xx answer body is handed on for the replay settings', () async {
    final bodies = <String?>[];
    final t = Tracker(
      clock: () => now,
      send: (url, body) async => const Answer(202, body: '{"accepted":1,"replay":{"on":true}}'),
      visitors: store,
      saved: disk,
      os: 'iOS',
      osVersion: '18.1',
      language: () => 'en-US',
      onAnswer: bodies.add,
    );
    t.configure('MS-APP00001', 'com.acme.shop', host);
    await t.screen('A');
    await t.flush();
    expect(bodies, ['{"accepted":1,"replay":{"on":true}}']);
  });

  test('the active session ends after 30 minutes and with reset', () async {
    expect(tracker.activeSession, isNull);
    await tracker.screen('A');
    final sid = tracker.activeSession;
    expect(hex32.hasMatch(sid!), isTrue);
    now += Tracker.sessionMs + 1;
    expect(tracker.activeSession, isNull);
    await tracker.screen('B');
    expect(tracker.activeSession, isNot(sid));
    tracker.reset();
    expect(tracker.activeSession, isNull);
  });
}
