// Widget tests for session replay's capture: what each kind of widget becomes in a frame's node list, and that
// text is sent only where the app unmasked it and the site allows it. Text fields never carry text.
// Material and Cupertino are used here only as an app would use them.
// ignore_for_file: deprecated_member_use
import 'package:flutter/cupertino.dart' show CupertinoTextField;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:metricsensei_analytics/src/capture.dart';

void main() {
  /// Sets a phone-sized screen (390 x 844 logical pixels at 3x) for the test.
  void phone(WidgetTester tester) {
    tester.view.devicePixelRatio = 3;
    tester.view.physicalSize = const Size(1170, 2532);
    addTearDown(tester.view.reset);
  }

  /// Shows [body] in a plain app and returns the nodes captured with [maskText].
  Future<List<Map<String, Object?>>> capture(WidgetTester tester, Widget body, {bool maskText = false}) async {
    phone(tester);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: body)));
    await tester.pumpAndSettle();
    return ReplayCapture.captureApp(maskText: maskText)!;
  }

  /// The nodes of kind [k].
  List<Map<String, Object?>> kind(List<Map<String, Object?>> nodes, String k) => [
        for (final n in nodes)
          if (n['k'] == k) n,
      ];

  testWidgets('a text field is an input with no text, even inside MsUnmask', (tester) async {
    final controller = TextEditingController(text: 'jane@example.com');
    final nodes = await capture(
      tester,
      MsUnmask(
        child: TextField(controller: controller, decoration: const InputDecoration(hintText: 'Email')),
      ),
    );
    final inputs = kind(nodes, 'input');
    expect(inputs, hasLength(1));
    expect(inputs.single.containsKey('tx'), isFalse);
    expect(nodes.every((n) => !n.containsKey('tx')), isTrue); // nor the field's label or hint
    expect(nodes.toString(), isNot(contains('jane')));
  });

  testWidgets('a field that hides its text is secure', (tester) async {
    final nodes = await capture(
      tester,
      MsUnmask(child: TextField(obscureText: true, controller: TextEditingController(text: 'hunter2'))),
    );
    expect(kind(nodes, 'secure'), hasLength(1));
    expect(kind(nodes, 'input'), isEmpty);
    expect(nodes.toString(), isNot(contains('hunter2')));
  });

  testWidgets('a Cupertino text field is an input too', (tester) async {
    final nodes = await capture(
      tester,
      MsUnmask(child: CupertinoTextField(controller: TextEditingController(text: 'secret'), placeholder: 'Name')),
    );
    expect(kind(nodes, 'input'), hasLength(1));
    expect(nodes.every((n) => !n.containsKey('tx')), isTrue);
  });

  testWidgets('text outside MsUnmask is a box with no text', (tester) async {
    final nodes = await capture(tester, const Text('Jane Doe', style: TextStyle(fontSize: 18, color: Color(0xff112233))));
    final text = kind(nodes, 'text').single;
    expect(text.containsKey('tx'), isFalse);
    expect(text['fs'], 18);
    expect(text['fg'], '#112233');
  });

  testWidgets('text inside MsUnmask carries its text', (tester) async {
    final nodes = await capture(tester, const Column(children: [MsUnmask(child: Text('Checkout')), Text('Jane')]));
    final texts = kind(nodes, 'text');
    expect(texts.map((n) => n['tx']).toList(), ['Checkout', null]);
  });

  testWidgets("the site's maskText removes all text, unmasked or not", (tester) async {
    final nodes = await capture(tester, const MsUnmask(child: Text('Checkout')), maskText: true);
    expect(kind(nodes, 'text').single.containsKey('tx'), isFalse);
  });

  testWidgets('long unmasked text is cut to 200 characters', (tester) async {
    final nodes = await capture(tester, MsUnmask(child: Text('x' * 500)));
    expect((kind(nodes, 'text').single['tx']! as String).length, 200);
  });

  testWidgets('places are logical pixels, back to front', (tester) async {
    final nodes = await capture(
      tester,
      const Stack(
        children: [
          Positioned(
            left: 10,
            top: 20,
            width: 100,
            height: 50,
            child: ColoredBox(color: Color(0xff00ff00)),
          ),
          Positioned(left: 30, top: 40, child: Text('on top')),
        ],
      ),
    );
    final box = nodes.firstWhere((n) => n['bg'] == '#00ff00');
    expect([box['k'], box['x'], box['y'], box['w'], box['h']], ['box', 10, 20, 100, 50]);
    expect(nodes.indexOf(box), lessThan(nodes.indexWhere((n) => n['k'] == 'text')));
    // The Scaffold's background is the first (back-most) box, covering the screen.
    final back = nodes.first;
    expect([back['k'], back['w'], back['h']], ['box', 390, 844]);
  });

  testWidgets('decorated boxes give their colour and corner radius', (tester) async {
    final nodes = await capture(
      tester,
      Center(
        child: Container(
          width: 80,
          height: 40,
          decoration: BoxDecoration(color: const Color(0x80ff0000), borderRadius: BorderRadius.circular(8)),
        ),
      ),
    );
    final box = nodes.firstWhere((n) => n['bg'] == '#ff000080');
    expect(box['r'], 8);
    expect(box['w'], 80);
  });

  testWidgets('a private area is one grey box, whatever is in it or around it', (tester) async {
    final controller = TextEditingController(text: '4111');
    for (final wrap in <Widget Function(Widget)>[
      (child) => MsPrivate(child: MsUnmask(child: child)),
      (child) => MsUnmask(child: MsPrivate(child: child)),
    ]) {
      final nodes = await capture(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: wrap(
            SizedBox(
              width: 200,
              height: 100,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  const Text('Diagnosis'),
                  TextField(controller: controller),
                  const Positioned(left: 150, top: 80, width: 100, height: 60, child: ColoredBox(color: Color(0xff0000ff))),
                ],
              ),
            ),
          ),
        ),
      );
      final grey = kind(nodes, 'grey').single;
      // The blue box sticks out of its parent: it is covered too.
      expect([grey['x'], grey['y'], grey['w'], grey['h']], [0, 0, 250, 140]);
      expect(nodes.where((n) => n['k'] == 'text' || n['k'] == 'input' || n['bg'] == '#0000ff'), isEmpty);
    }
  });

  testWidgets('a private area that scrolls covers only what shows', (tester) async {
    final nodes = await capture(
      tester,
      Column(
        children: [
          MsPrivate(
            child: SizedBox(
              height: 200,
              child: SingleChildScrollView(child: Column(children: [for (var i = 0; i < 60; i++) const Text('Answer')])),
            ),
          ),
          const Text('Below'),
        ],
      ),
    );
    expect(kind(nodes, 'grey').single['h'], 200);
    expect(kind(nodes, 'text'), hasLength(1));
  });

  testWidgets('images are placeholders', (tester) async {
    final nodes = await capture(tester, const SizedBox(width: 64, height: 64, child: RawImage(width: 64, height: 64)));
    final img = kind(nodes, 'image').single;
    expect([img['w'], img['h']], [64, 64]);
  });

  testWidgets('textures (video, camera) are grey', (tester) async {
    final nodes = await capture(tester, const SizedBox(width: 200, height: 100, child: Texture(textureId: 7)));
    expect(kind(nodes, 'grey'), hasLength(1));
  });

  testWidgets('invisible things are left out: opacity 0, offstage, zero size, off screen', (tester) async {
    final nodes = await capture(
      tester,
      const Stack(
        children: [
          Opacity(opacity: 0, child: Text('hidden 1')),
          Offstage(child: Text('hidden 2')),
          SizedBox.shrink(child: ColoredBox(color: Color(0xffff0000))),
          Positioned(left: 2000, top: 10, child: Text('far away')),
          Visibility(visible: false, child: Text('hidden 3')),
        ],
      ),
    );
    expect(kind(nodes, 'text'), isEmpty);
    expect(nodes.where((n) => n['bg'] == '#ff0000'), isEmpty);
  });

  testWidgets('a route covered by another one is left out', (tester) async {
    phone(tester);
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: key, home: const Scaffold(body: MsUnmask(child: Text('first screen')))),
    );
    key.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const Scaffold(body: MsUnmask(child: Text('second screen')))),
    );
    await tester.pumpAndSettle();
    final nodes = ReplayCapture.captureApp(maskText: false)!;
    expect(kind(nodes, 'text').map((n) => n['tx']).toList(), ['second screen']);
  });

  testWidgets('the keyboard is one grey box at the bottom', (tester) async {
    phone(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 900); // 300 logical pixels at 3x
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('a'))));
    final nodes = ReplayCapture.captureApp(maskText: false)!;
    final last = nodes.last;
    expect([last['k'], last['x'], last['y'], last['w'], last['h']], ['grey', 0, 544, 390, 300]);
  });

  testWidgets('a screen with too much on it is one grey box, and no tap may be judged by it', (tester) async {
    final nodes = await capture(
      tester,
      Wrap(children: [for (var i = 0; i < 600; i++) const SizedBox(width: 10, height: 10, child: Text('.'))]),
    );
    expect(nodes, [
      {'k': 'grey', 'x': 0.0, 'y': 0.0, 'w': 390.0, 'h': 844.0},
    ]);
    expect(ReplayCapture.forTap(), isNull);
  });

  test('colours are #rrggbb, or #rrggbbaa when partly transparent, nothing when invisible', () {
    expect(colorHex(const Color(0xff0a0b0c)), '#0a0b0c');
    expect(colorHex(const Color(0x400a0b0c)), '#0a0b0c40');
    expect(colorHex(const Color(0x000a0b0c)), isNull);
    expect(colorHex(null), isNull);
  });
}
