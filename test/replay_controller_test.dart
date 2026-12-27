// Unit tests for ReplayController (session replay's logic): consent, settings from the /v1/app answer, the first
// launch, sampling, chunks and their body, the in-memory buffer and every kind of answer from /v1/app/replay.
// A fake clock, a fake sender and a fake settings store stand in for the device.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:metricsensei_analytics/src/replay_controller.dart';
import 'package:metricsensei_analytics/src/tracker.dart';

/// A fake settings store kept in a map.
class FakeSettings implements SettingsStore {
  /// The saved values.
  final Map<String, String> values = {};

  @override
  String? get(String key) => values[key];

  @override
  void set(String key, String? value) => value == null ? values.remove(key) : values[key] = value;
}

void main() {
  const host = 'https://analytics.api.dev.metricsensei.com';
  // bucket("r" + sid): 6 for 32 a's (recorded at sample 10), 42 for 32 zeros (not recorded at sample 10).
  final inSample = 'a' * 32;
  final outOfSample = '0' * 32;
  late int now;
  late List<Map<String, dynamic>> sent;
  late List<String> urls;
  int? answer;
  int? retryAfter;
  late FakeSettings store;
  String? session;
  late ReplayController rc;

  /// A controller sharing this test's clock, sender and store (a new "app launch").
  ReplayController newController() => ReplayController(
        clock: () => now,
        send: (url, body) async {
          urls.add(url);
          sent.add(jsonDecode(jsonEncode(body)) as Map<String, dynamic>);
          final code = answer;
          return code == null ? null : Answer(code, retryAfterMs: retryAfter);
        },
        store: store,
        session: () => session,
        visitor: () => 'v' * 32,
        os: 'iOS',
      );

  /// One small frame's nodes.
  List<Map<String, Object?>> nodes(int i) => [
        {'k': 'box', 'x': 0, 'y': 0, 'w': 390, 'h': 844, 'bg': '#ffffff'},
        {'k': 'text', 'x': 16, 'y': 100 + i, 'w': 200, 'h': 20},
      ];

  /// Adds a frame a second after the last one.
  bool frame(int i) {
    now += 1000;
    return rc.addFrame(nodes(i), sw: 390, sh: 844, screen: 'Home');
  }

  /// A controller with consent, replay on at 100 % and the test session.
  void recording() {
    rc.setConsent(true);
    rc.applyAnswer('{"accepted":1,"replay":{"on":true,"sample":100,"maskText":false}}');
  }

  setUp(() {
    now = 1700000000000;
    sent = [];
    urls = [];
    answer = 202;
    retryAfter = null;
    store = FakeSettings();
    session = inSample;
    rc = newController();
    rc.configure('MS-APP00001', 'com.acme.shop', host);
  });

  test('a first launch records nothing until an answer says on', () async {
    rc.setConsent(true);
    expect(rc.settings.on, isFalse);
    expect(rc.wantsFrame(), isFalse);
    expect(frame(0), isFalse);
    rc.applyAnswer('{"accepted":1,"replay":{"on":true,"sample":100,"maskText":true}}');
    expect(rc.wantsFrame(), isTrue);
    expect(frame(1), isTrue);
  });

  test('without consent nothing is captured or sent', () async {
    rc.applyAnswer('{"replay":{"on":true,"sample":100,"maskText":false}}');
    expect(rc.wantsFrame(), isFalse);
    for (var i = 0; i < 40; i++) {
      expect(frame(i), isFalse);
    }
    rc.addTap(10, 10);
    await rc.flush();
    expect(sent, isEmpty);
  });

  test('consent and settings are kept for the next launch, recording data never is', () async {
    recording();
    for (var i = 0; i < 5; i++) {
      frame(i);
    }
    expect(store.values.keys.toSet(), {ReplayController.consentKey, ReplayController.settingsKey});
    expect(store.values.values.join(), isNot(contains('"n"')));
    final next = newController();
    next.configure('MS-APP00001', 'com.acme.shop', host);
    expect(next.consent, isTrue);
    expect(next.settings.on, isTrue);
    expect(next.settings.maskText, isTrue); // text stays hidden until the site answers in this run
    next.applyAnswer('{"replay":{"on":true,"sample":100,"maskText":false}}');
    expect(next.settings.maskText, isFalse);
    expect(next.wantsFrame(), isTrue);
    expect(next.tab, isNot(rc.tab)); // a new tab per launch
  });

  test('an answer without replay turns it off and drops what was not sent', () async {
    recording();
    for (var i = 0; i < 30; i++) {
      frame(i);
    }
    expect(rc.buffered, 1);
    rc.applyAnswer('{"accepted":1}');
    expect(rc.settings.on, isFalse);
    expect(rc.buffered, 0);
    expect(frame(99), isFalse);
  });

  test('a bad replay field records nothing more than asked', () {
    expect(ReplaySettings.parse('yes').on, isFalse);
    final s = ReplaySettings.parse({'on': true, 'sample': 'x'});
    expect(s.sample, 0);
    expect(s.maskText, isTrue);
    expect(ReplaySettings.parse({'on': true, 'sample': 250}).sample, 100);
  });

  test('withdrawing consent stops capture at once and drops every unsent chunk', () async {
    recording();
    for (var i = 0; i < 31; i++) {
      frame(i);
    }
    expect(rc.buffered, 1);
    rc.setConsent(false);
    expect(rc.buffered, 0);
    expect(rc.wantsFrame(), isFalse);
    await rc.flush();
    expect(sent, isEmpty);
    expect(store.values.containsKey(ReplayController.consentKey), isFalse);
  });

  test('opting out and reset drop the buffer', () async {
    recording();
    for (var i = 0; i < 30; i++) {
      frame(i);
    }
    rc.setOptedOut(true);
    expect(rc.buffered, 0);
    expect(frame(50), isFalse);
    rc.setOptedOut(false);
    for (var i = 0; i < 30; i++) {
      frame(100 + i);
    }
    expect(rc.buffered, 1);
    rc.reset();
    expect(rc.buffered, 0);
    await rc.flush();
    expect(sent, isEmpty);
  });

  test('only sessions in the sample are recorded', () {
    rc.setConsent(true);
    rc.applyAnswer('{"replay":{"on":true,"sample":10,"maskText":true}}');
    expect(rc.wantsFrame(), isTrue);
    session = outOfSample;
    expect(rc.wantsFrame(), isFalse);
    expect(frame(0), isFalse);
    rc.applyAnswer('{"replay":{"on":true,"sample":50,"maskText":true}}');
    expect(rc.wantsFrame(), isTrue);
  });

  test('no session, no recording', () {
    recording();
    session = null;
    expect(rc.wantsFrame(), isFalse);
    expect(frame(0), isFalse);
  });

  test('a chunk body has exactly the contract fields', () async {
    recording();
    final started = now + 1000;
    frame(0);
    rc.addTap(12.34, 56.78);
    frame(1);
    await rc.flush();
    expect(urls.single, '$host/v1/app/replay');
    final b = sent.single;
    expect(b.keys.toSet(), {
      'wv', 'site', 'app', 'sid', 'vid', 'tab', 'seq', 'st', 'os', 'lib', 'sv', 'sw', 'sh', 'frames', 'taps', //
    });
    expect(b['wv'], 1);
    expect(b['site'], 'MS-APP00001');
    expect(b['app'], 'com.acme.shop');
    expect(b['sid'], inSample);
    expect(b['vid'], 'v' * 32);
    expect(RegExp(r'^[0-9a-f]{8}$').hasMatch(b['tab'] as String), isTrue);
    expect(b['seq'], 0);
    expect(b['st'], started);
    expect(b['os'], 'iOS');
    expect(b['lib'], 'flutter');
    expect(b['sv'], '1.1.0');
    expect(b['sw'], 390);
    expect(b['sh'], 844);
    final frames = (b['frames'] as List).cast<Map<String, dynamic>>();
    expect(frames.length, 2);
    expect(frames[0].keys.toSet(), {'at', 's', 'n'});
    expect(frames[0]['s'], 'Home');
    expect(frames[0]['at'], started);
    expect(b['taps'], [
      {'at': started, 'x': 12.3, 'y': 56.8},
    ]);
    expect(utf8.encode(jsonEncode(b)).length, lessThanOrEqualTo(ReplayController.maxBodyBytes));
  });

  test('a frame equal to the last one is skipped, and frames come at most once a second', () {
    recording();
    expect(rc.addFrame(nodes(0), sw: 390, sh: 844, screen: 'A'), isTrue);
    expect(rc.wantsFrame(), isFalse); // the same millisecond
    now += 1000;
    expect(rc.wantsFrame(), isTrue);
    expect(rc.addFrame(nodes(0), sw: 390, sh: 844, screen: 'A'), isFalse);
    expect(rc.addFrame(nodes(0), sw: 390, sh: 844, screen: 'B'), isTrue);
  });

  test('nodes, text and screen names are capped', () async {
    recording();
    final many = [
      for (var i = 0; i < 450; i++) {'k': 'text', 'x': 0, 'y': i, 'w': 10, 'h': 10, 'tx': 'x' * 300},
    ];
    rc.addFrame(many, sw: 390, sh: 844, screen: 's' * 150);
    await rc.flush();
    final f = (sent.single['frames'] as List).single as Map<String, dynamic>;
    expect((f['s'] as String).length, 100);
    final n = (f['n'] as List).cast<Map<String, dynamic>>();
    expect(n.length, 400);
    expect(n.every((x) => (x['tx'] as String).length == 200), isTrue);
    expect(utf8.encode(jsonEncode(sent.single)).length, lessThanOrEqualTo(ReplayController.maxBodyBytes));
  });

  test('a chunk is sealed at 30 frames, or after 10 seconds, and seq counts up', () async {
    recording();
    answer = null; // keep them in the buffer
    for (var i = 0; i < 30; i++) {
      frame(i);
    }
    expect(rc.buffered, 1);
    frame(30);
    now += ReplayController.chunkEveryMs;
    await rc.tick();
    expect(sent.map((b) => b['seq']).toList(), [0]); // the first try of seq 0; seq 1 waits behind it
    expect(rc.buffered, 2);
    answer = 202;
    await rc.flush();
    expect(sent.map((b) => b['seq']).toList(), [0, 0, 1]);
    expect((sent[2]['frames'] as List).length, 1);
  });

  test('big frames are cut into chunks under 256 KB', () async {
    recording();
    final big = [
      for (var i = 0; i < 400; i++) {'k': 'text', 'x': 0, 'y': i, 'w': 10, 'h': 10, 'tx': 'y' * 200},
    ];
    for (var i = 0; i < 10; i++) {
      now += 1000;
      expect(rc.addFrame([{'k': 'box', 'x': i, 'y': 0, 'w': 1, 'h': 1}, ...big.take(399)], sw: 390, sh: 844, screen: 'S'), isTrue);
      await rc.tick(); // sends each chunk as it is sealed
    }
    await rc.flush();
    expect(sent.length, greaterThan(1));
    for (final b in sent) {
      expect(utf8.encode(jsonEncode(b)).length, lessThanOrEqualTo(ReplayController.maxBodyBytes));
    }
    expect(sent.fold<int>(0, (n, b) => n + (b['frames'] as List).length), 10);
  });

  test('at most 3 unsent chunks are kept, the oldest dropped', () async {
    recording();
    answer = null;
    for (var i = 0; i < 30 * 5; i++) {
      frame(i);
    }
    expect(rc.buffered, 3);
    answer = 202;
    await rc.flush();
    expect(sent.map((b) => b['seq']).toList(), [2, 3, 4]);
  });

  test('410 stops capture for this session and drops the buffer', () async {
    recording();
    answer = null;
    for (var i = 0; i < 60; i++) {
      frame(i);
    }
    expect(rc.buffered, 2);
    answer = 410;
    await rc.flush();
    expect(sent.length, 1);
    expect(rc.buffered, 0);
    expect(rc.wantsFrame(), isFalse);
    expect(frame(100), isFalse);
    session = 'b' * 32; // a new session may be recorded again (bucket permitting: sample is 100)
    expect(rc.wantsFrame(), isTrue);
  });

  test('404 stops capture for this app run', () async {
    recording();
    frame(0);
    answer = 404;
    await rc.flush();
    expect(rc.buffered, 0);
    session = 'b' * 32;
    expect(rc.wantsFrame(), isFalse);
    final next = newController(); // the next launch tries again
    next.configure('MS-APP00001', 'com.acme.shop', host);
    expect(next.wantsFrame(), isTrue);
  });

  test('400 and 413 drop only that chunk', () async {
    recording();
    answer = null;
    for (var i = 0; i < 60; i++) {
      frame(i);
    }
    answer = 413;
    await rc.flush(); // forced: the first chunk is tried and dropped, the next one too (413 again)
    expect(rc.buffered, 0);
    answer = 400;
    for (var i = 0; i < 30; i++) {
      frame(100 + i);
    }
    await rc.flush();
    expect(rc.buffered, 0);
    now += 1000;
    expect(rc.wantsFrame(), isTrue); // still recording
  });

  test('offline, 408, 429 and 5xx retry once after 10 seconds, then drop', () async {
    recording();
    frame(0);
    answer = 503;
    await rc.flush();
    expect(sent.length, 1);
    expect(rc.buffered, 1);
    now += ReplayController.retryMs - 1;
    await rc.tick();
    expect(sent.length, 1); // not yet
    now += 1;
    answer = 429;
    await rc.tick();
    expect(sent.length, 2);
    expect(rc.buffered, 0); // the second failure drops it
    expect(sent[0]['seq'], sent[1]['seq']);
  });

  test("a retry waits for the service's Retry-After", () async {
    recording();
    frame(0);
    answer = 429;
    retryAfter = 30000;
    await rc.flush();
    now += ReplayController.retryMs;
    await rc.tick();
    expect(sent.length, 1);
    now += 20000;
    answer = 202;
    await rc.tick();
    expect(sent.length, 2);
    expect(rc.buffered, 0);
  });

  test('a recording stops after 300 chunks', () async {
    recording();
    for (var c = 0; c < ReplayController.maxChunks; c++) {
      for (var i = 0; i < ReplayController.maxFrames; i++) {
        frame(c * 100 + i);
      }
      await rc.tick();
    }
    expect(sent.length, 300);
    expect(sent.last['seq'], 299);
    expect(rc.wantsFrame(), isFalse);
    expect(frame(1), isFalse);
  });

  test('a new session starts a new recording at seq 0', () async {
    recording();
    for (var i = 0; i < 30; i++) {
      frame(i);
    }
    session = 'b' * 32;
    frame(500);
    await rc.flush();
    expect(sent.map((b) => [b['sid'], b['seq']]).toList(), [
      [inSample, 0],
      ['b' * 32, 0],
    ]);
    expect(sent[1]['st'], greaterThan(sent[0]['st'] as int));
  });

  test('a tap on a screen that stood still past its chunk is kept, with that screen', () async {
    recording();
    rc.screenName = 'Home';
    frame(0);
    now += 11000;
    await rc.tick();
    expect(frame(0), isFalse);
    expect(sent, hasLength(1)); // a still screen makes one chunk
    rc.addTap(3, 3);
    rc.addTap(4, 4);
    await rc.flush();
    expect(sent.map((b) => b['seq']).toList(), [0, 1]);
    final first = (sent[0]['frames'] as List).single as Map;
    expect(sent[1]['frames'], [
      {...first, 'at': now},
    ]);
    expect(sent[1]['taps'], [
      {'at': now, 'x': 3, 'y': 3},
      {'at': now, 'x': 4, 'y': 4},
    ]);
  });

  test("a still screen isn't repeated for a tap on another screen or under another text setting", () async {
    recording();
    rc.screenName = 'Home';
    frame(0);
    await rc.flush();
    rc.screenName = 'Next'; // its first frame isn't taken yet
    rc.addTap(1, 1);
    rc.screenName = 'Home';
    rc.applyAnswer('{"accepted":1,"replay":{"on":true,"sample":100,"maskText":true}}');
    rc.addTap(2, 2);
    rc.setConsent(false);
    rc.setConsent(true);
    rc.addTap(3, 3);
    await rc.flush();
    expect(sent, hasLength(1));
  });

  test('taps are only kept while recording', () async {
    rc.addTap(1, 1);
    recording();
    rc.addTap(2, 2); // no frame yet: no recording to attach to
    frame(0);
    rc.addTap(3, 3);
    await rc.flush();
    expect(sent.single['taps'], [
      {'at': now, 'x': 3, 'y': 3},
    ]);
  });
}
