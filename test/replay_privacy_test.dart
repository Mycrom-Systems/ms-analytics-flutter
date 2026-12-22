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
  final Map<String, String> _values = {};

  @override
  String? get(String key) => _values[key];

  @override
  void set(String key, String? value) => value == null ? _values.remove(key) : _values[key] = value;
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
      final nodes = hideKeypads((c['nodes'] as List).cast<Map<String, Object?>>());
      for (final tap in (c['taps'] as List).cast<Map<String, dynamic>>()) {
        final kept = tapAllowed(nodes, (tap['x'] as num).toDouble(), (tap['y'] as num).toDouble());
        expect(kept, tap['keep'], reason: '$tap');
      }
    });
  }

  group('through the recorder', () {
    late List<Map<String, Object?>> sent;
    late ReplayController controller;
    late ReplayRecorder recorder;
    var now = 1700000000000;

    /// Shows [body] on a phone-sized screen with a recording running.
    Future<void> show(WidgetTester tester, Widget body) async {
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
        store: _Settings(),
        session: () => '0' * 32,
        visitor: () => 'v' * 32,
        os: 'iOS',
      )
        ..configure('MS-APP00001', 'com.acme.shop', 'https://h')
        ..setConsent(true)
        ..applySettings(const ReplaySettings(on: true, sample: 100, maskText: false));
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
