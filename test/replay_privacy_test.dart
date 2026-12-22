// Which taps session replay keeps: the cases the four mobile SDKs share (test/data/tap_vectors.json), and real taps
// on a PIN pad, a private area and an ordinary button through the recorder.
// Material is used here only as an app would use it.
// ignore_for_file: deprecated_member_use
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:metricsensei_analytics/src/capture.dart';
import 'package:metricsensei_analytics/src/replay_controller.dart';
import 'package:metricsensei_analytics/src/replay_privacy.dart';
import 'package:metricsensei_analytics/src/tracker.dart';

/// Settings kept in memory.
class _Settings implements SettingsStore {
  /// Starts with the replay settings an earlier run kept, when given.
  _Settings([String? replay]) {
    set(ReplayController.settingsKey, replay);
  }

  final Map<String, String> _values = {};

  @override
  String? get(String key) => _values[key];

  @override
  void set(String key, String? value) => value == null ? _values.remove(key) : _values[key] = value;
}

/// Paints one key of a keypad, or all of them.
class _Key extends CustomPainter {
  const _Key();

  @override
  void paint(Canvas canvas, Size size) => canvas.drawCircle(size.center(Offset.zero), 20, Paint());

  @override
  bool shouldRepaint(_Key old) => false;
}

/// A PIN pad: 1 to 9 in three rows, then the 0 under the 8. Calls [onKey] with the key pressed.
Widget _pad(void Function(int) onKey) {
  Widget key(int n) => SizedBox(width: 90, height: 70, child: TextButton(onPressed: () => onKey(n), child: Text('$n')));
  return Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (var row = 0; row < 3; row++)
        Row(mainAxisSize: MainAxisSize.min, children: [for (var c = 1; c <= 3; c++) key(row * 3 + c)]),
      key(0),
    ],
  );
}

void main() {
  final data = jsonDecode(File('test/data/tap_vectors.json').readAsStringSync()) as Map<String, dynamic>;
  for (final c in (data['cases'] as List).cast<Map<String, dynamic>>()) {
    test('${c['name']}', () {
      final nodes = hideKeypads((c['nodes'] as List).cast<Map<String, Object?>>())!;
      for (final tap in (c['taps'] as List).cast<Map<String, dynamic>>()) {
        final kept = tapAllowed(nodes, (tap['x'] as num).toDouble(), (tap['y'] as num).toDouble());
        expect(kept, tap['keep'], reason: '$tap');
      }
    });
  }

  /// The keys 1 to 9 as boxes of 80 x 60, their centres 100 apart from (60.4, 100).
  List<Map<String, Object?>> nine() => [
        for (var i = 0; i < 9; i++) {'k': 'box', 'x': 20.4 + i % 3 * 100, 'y': 70 + i ~/ 3 * 80, 'w': 80, 'h': 60},
      ];

  test('a place that is not a number makes the screen not whole, so no key is kept', () {
    expect(tapAllowed(hideKeypads(nine())!, 60, 100), isFalse);
    for (final side in ['x', 'y', 'w', 'h']) {
      for (final odd in [double.nan, double.infinity]) {
        final nodes = nine()..add({'k': 'box', 'x': 0, 'y': 500, 'w': 10, 'h': 10, side: odd});
        expect(hideKeypads(nodes), isNull, reason: '$side $odd');
      }
    }
  });

  test('a key alone on the very edge of its column does not stop the search', () {
    final nodes = nine()..add({'k': 'box', 'x': 28.4, 'y': 310, 'w': 80, 'h': 60});
    expect(tapAllowed(hideKeypads(nodes)!, 60, 100), isFalse);
  });

  test('too many labels to look through make the screen not whole', () {
    final nodes = <Map<String, Object?>>[
      for (var i = 0; i < 300; i++)
        {'k': 'text', 'x': i * 37 % 300, 'y': i * 53 % 800, 'w': 20 + i * 7 % 60, 'h': 14 + i % 9},
    ];
    expect(hideKeypads(nodes), isNull);
  });

  group('through the recorder', () {
    late List<Map<String, Object?>> sent;
    late ReplayController controller;
    late ReplayRecorder recorder;
    var now = 1700000000000;

    /// Shows [body] on a phone-sized screen with a recording running.
    Future<void> show(WidgetTester tester, Widget body, {bool answered = true}) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(1170, 2532);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: body)));
      sent = [];
      controller = ReplayController(
        clock: () => now,
        send: (url, body) async {
          sent.add(jsonDecode(jsonEncode(body)) as Map<String, Object?>);
          return const Answer(202);
        },
        store: _Settings(answered ? null : '{"on":true,"sample":100,"maskText":true}'),
        session: () => '0' * 32,
        visitor: () => 'v' * 32,
        os: 'iOS',
      )
        ..configure('MS-APP00001', 'com.acme.shop', 'https://h')
        ..setConsent(true);
      if (answered) controller.applySettings(const ReplaySettings(on: true, sample: 100, maskText: false));
      recorder = ReplayRecorder(controller)
        ..start()
        ..tick();
    }

    /// Ends the recording and returns how many taps were sent.
    Future<int> taps() async {
      recorder.stop();
      await controller.flush();
      return (sent.single['taps']! as List).length;
    }

    testWidgets('no key of a PIN pad opened after the last frame is recorded, the first one included', (tester) async {
      final pressed = <int>[];
      await show(
        tester,
        Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () => showModalBottomSheet<void>(context: context, builder: (_) => _pad(pressed.add)),
              child: const Text('Pay'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Pay')); // an ordinary button: recorded
      await tester.pumpAndSettle();
      for (final key in [0, 4, 7, 9]) {
        await tester.tap(find.text('$key'));
        await tester.pump();
      }
      expect(pressed, [0, 4, 7, 9]);
      expect(await taps(), 1);
    });

    testWidgets('a PIN pad under a zero opacity still takes touches, so its taps are not recorded', (tester) async {
      final pressed = <int>[];
      await show(tester, Center(child: Opacity(opacity: 0, child: _pad(pressed.add))));
      await tester.tap(find.text('5'));
      expect(pressed, [5]);
      expect(await taps(), 0);
      expect('${sent.single['frames']}', isNot(contains('text'))); // and nothing of it is sent
    });

    testWidgets("a tap's time is when the finger went down", (tester) async {
      await show(tester, Center(child: ElevatedButton(onPressed: () {}, child: const Text('Next'))));
      final finger = await tester.startGesture(tester.getCenter(find.text('Next')));
      now += 300;
      await finger.up();
      expect(await taps(), 1);
      expect(((sent.single['taps']! as List).single as Map)['at'], now - 300);
    });

    testWidgets('a PIN pad painted key by key, or as one picture, keeps no tap', (tester) async {
      for (final size in [80.0, 300.0]) {
        await show(
          tester,
          Column(
            children: [
              ElevatedButton(onPressed: () {}, child: const Text('Next')),
              const SizedBox(height: 150), // the row above a pad counts as part of it
              for (var row = 0; row < (size > 100 ? 1 : 3); row++)
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (var i = 0; i < (size > 100 ? 1 : 3); i++)
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: CustomPaint(key: ValueKey('$row$i'), size: Size.square(size), painter: const _Key()),
                      ),
                  ],
                ),
            ],
          ),
        );
        await tester.tap(find.byKey(const ValueKey('00')), warnIfMissed: false);
        await tester.tap(find.text('Next'));
        expect(await taps(), 1);
        expect('${sent.single['frames']}', isNot(contains('grey'))); // only taps are judged by it
      }
    });

    testWidgets('no tap is recorded before the site answered in this run', (tester) async {
      await show(tester, Center(child: ElevatedButton(onPressed: () {}, child: const Text('Next'))), answered: false);
      await tester.tap(find.text('Next'));
      expect(await taps(), 0);
    });

    testWidgets('a tap in a private area is not recorded', (tester) async {
      var pressed = 0;
      await show(
        tester,
        Column(
          children: [
            MsPrivate(child: ElevatedButton(onPressed: () => pressed += 1, child: const Text('Yes, I smoke'))),
            ElevatedButton(onPressed: () => pressed += 1, child: const Text('Next')),
          ],
        ),
      );
      await tester.tap(find.text('Yes, I smoke'));
      await tester.tap(find.text('Next'));
      expect(pressed, 2);
      expect(await taps(), 1);
    });
  });
}
