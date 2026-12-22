/// Session replay's capture: turns what is on screen into the contract's flat list of nodes (boxes, masked text,
/// image placeholders, inputs and grey boxes), back to front, in logical pixels. No screenshots and no pixels.
///
/// It walks the element tree from the root (only the elements that are on stage, so routes hidden under another
/// route are left out) and reads each element's render object for its place and size. Widgets tell it what a
/// box is: `MsUnmask` lets static text below it be sent, a text field is always an "input" (or "secure" when it
/// hides its text) and never carries text, everything inside an
/// `MsPrivate` is one grey box, platform views and textures (web views, maps, camera, video) are grey. A screen with
/// too much on it is one grey box.
library;

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'replay_controller.dart';
import 'replay_privacy.dart';

/// Marks the static text below it as safe to show in session replay. Everything else stays masked: text outside
/// an `MsUnmask` is sent as a box only, and text fields can never be unmasked (they never send their text, even
/// inside an `MsUnmask`). When the site's "mask all text" setting is on, no text is sent at all.
///
/// ```dart
/// MsUnmask(child: Text('Checkout'))
/// ```
class MsUnmask extends StatelessWidget {
  /// Wraps [child], whose static text may then appear in session replay.
  const MsUnmask({super.key, required this.child});

  /// The widget whose static text is unmasked.
  final Widget child;

  /// Returns [child] unchanged: the marker only matters to the capture code.
  @override
  Widget build(BuildContext context) => child;
}

/// Hides everything below it in session replay: one grey box, nothing in it is read and no tap on it is recorded.
/// For PIN pads, card and health details, and screens where a choice itself is personal. It wins over [MsUnmask],
/// inside or around it.
///
/// ```dart
/// MsPrivate(child: PinPad())
/// ```
class MsPrivate extends StatelessWidget {
  /// Wraps [child], which then never appears in session replay.
  const MsPrivate({super.key, required this.child});

  /// The private widget.
  final Widget child;

  /// Returns [child] unchanged: the marker only matters to the capture code.
  @override
  Widget build(BuildContext context) => child;
}

/// Builds the node list of one replay frame.
class ReplayCapture {
  ReplayCapture._();

  /// The nodes on screen under [root], back to front. [maskText] true sends no text at all (the site's setting);
  /// [screen] is the screen's size in logical pixels; [keyboard] is the height of the on-screen keyboard (the
  /// view's bottom inset) in logical pixels, sent as one grey box. At most [maxNodes] nodes, text cut to 200.
  static List<Map<String, Object?>> nodes(
    Element root, {
    required bool maskText,
    required Size screen,
    double keyboard = 0,
    int maxNodes = ReplayController.maxNodes,
  }) {
    final walker = _Walker(maskText: maskText, screen: Offset.zero & screen, limit: maxNodes - 1);
    walker.visit(root, unmasked: false, inInput: false);
    // What wasn't looked at may be private, and half a keypad can't be recognised.
    final out = walker.full ? [_node('grey', Offset.zero & screen)] : walker.out;
    if (keyboard > 0) out.add(_keyboard(screen, keyboard));
    return out;
  }

  /// What a tap is judged by: the nodes on screen plus what takes touches without being seen (inside a zero opacity),
  /// with no text. Null when there is no screen yet or it has too much on it to be read whole.
  static List<Map<String, Object?>>? forTap() {
    final app = _app();
    if (app == null) return null;
    final walker = _Walker(maskText: true, screen: Offset.zero & app.screen, limit: ReplayController.maxNodes - 1);
    walker.visit(app.root, unmasked: false, inInput: false);
    if (walker.full) return null;
    return [...walker.out, ...walker.unseen, if (app.keyboard > 0) _keyboard(app.screen, app.keyboard)];
  }

  /// The on-screen keyboard, [height] high at the bottom of [screen].
  static Map<String, Object?> _keyboard(Size screen, double height) =>
      _node('grey', Rect.fromLTWH(0, screen.height - height, screen.width, height));

  /// Captures the app's whole screen now (the implicit view and the root element), or null when there is no
  /// screen yet.
  static List<Map<String, Object?>>? captureApp({required bool maskText}) {
    final app = _app();
    return app == null ? null : nodes(app.root, maskText: maskText, screen: app.screen, keyboard: app.keyboard);
  }

  /// The app's root element, screen size and keyboard height in logical pixels, or null when there is no screen yet.
  static ({Element root, Size screen, double keyboard})? _app() {
    final binding = WidgetsBinding.instance;
    final root = binding.rootElement;
    final view = binding.platformDispatcher.implicitView;
    if (root == null || view == null || view.devicePixelRatio <= 0) return null;
    return (
      root: root,
      screen: view.physicalSize / view.devicePixelRatio,
      keyboard: view.viewInsets.bottom / view.devicePixelRatio,
    );
  }

  /// One node of kind [k] covering [rect], with the optional fields given.
  static Map<String, Object?> _node(String k, Rect rect, {String? bg, String? fg, double? r, double? fs, String? tx}) {
    return <String, Object?>{
      'k': k,
      'x': _round(rect.left),
      'y': _round(rect.top),
      'w': _round(rect.width),
      'h': _round(rect.height),
      'bg': ?bg,
      'fg': ?fg,
      if (r != null && r > 0) 'r': _round(r),
      if (fs != null && fs > 0) 'fs': _round(fs),
      'tx': ?tx,
    };
  }

  /// [v] rounded to one decimal, to keep bodies small.
  static num _round(double v) => (v * 10).roundToDouble() / 10;
}

/// "#rrggbb", or "#rrggbbaa" when [c] is partly transparent; null when it is fully transparent (nothing to draw).
String? colorHex(Color? c) {
  if (c == null) return null;
  final argb = c.toARGB32();
  final a = (argb >> 24) & 0xff;
  if (a == 0) return null;
  final rgb = (argb & 0xffffff).toRadixString(16).padLeft(6, '0');
  return a == 0xff ? '#$rgb' : '#$rgb${a.toRadixString(16).padLeft(2, '0')}';
}

/// One walk over the element tree, collecting nodes into [out].
class _Walker {
  /// Makes a walker for a screen of [screen] that sends text only when [maskText] is false, at most [limit] nodes.
  _Walker({required this.maskText, required this.screen, required this.limit});

  /// True when the site masks all text.
  final bool maskText;

  /// The screen's rectangle; nodes entirely outside it are left out.
  final Rect screen;

  /// The most nodes collected.
  final int limit;

  /// The nodes found so far, back to front.
  final List<Map<String, Object?>> out = [];

  /// Something painted by the app's own code that is bigger than this both ways could hold a keypad.
  static const double _canvas = 100;

  /// What isn't painted but may still take touches (inside a zero opacity), or is painted by the app's own code; only
  /// used to judge taps.
  final List<Map<String, Object?>> unseen = [];

  /// True while looking at something that isn't painted.
  bool _hidden = false;

  /// True once the limit stopped the walk.
  bool get full => out.length >= limit || unseen.length >= limit;

  /// Visits [e] and the elements below it that are on stage. [unmasked] is true below an [MsUnmask]; [inInput] is
  /// true inside a text field (whose hint and label never carry text either).
  void visit(Element e, {required bool unmasked, required bool inInput}) {
    if (full) return;
    final w = e.widget;
    if (w is MsPrivate) {
      final area = _areaCovered(e).intersect(screen);
      if (!area.isEmpty) _add(ReplayCapture._node('grey', area));
      return;
    }
    if (w is MsUnmask) unmasked = true;
    // A text field (Material's TextField, CupertinoTextField, or any field built on EditableText) keeps the
    // state that drives its selection gestures; its hint, label and typed text never carry text.
    if (w is EditableText || (e is StatefulElement && e.state is TextSelectionGestureDetectorBuilderDelegate)) {
      inInput = true;
    }
    if (e is RenderObjectElement) {
      final ro = e.renderObject;
      if (!ro.attached) return;
      if (!_hidden && !_painted(ro)) {
        // Opacity 0 and the like: nothing below shows, but it still takes touches.
        _hidden = true;
        visit(e, unmasked: false, inInput: inInput);
        _hidden = false;
        return;
      }
      if (ro is RenderBox && !_visitBox(ro, w, unmasked: unmasked, inInput: inInput)) return;
    }
    // Only children on stage: a route covered by another one, an Offstage, an inactive IndexedStack child are skipped.
    e.debugVisitOnstageChildren((child) => visit(child, unmasked: unmasked, inInput: inInput));
  }

  /// The screen area [e] and everything on stage below it covers: a child may stick out of its parent, so the
  /// outermost box alone isn't enough to hide a private area. The whole screen when a place can't be worked out.
  Rect _areaCovered(Element e) {
    var area = Rect.zero;
    var cut = false; // true when what is below can't show outside this box (a scroll view, a clip)
    void join(Rect r) {
      if (!r.isEmpty) area = area.isEmpty ? r : area.expandToInclude(r);
    }

    if (e is RenderObjectElement) {
      final ro = e.renderObject;
      try {
        if (ro is RenderBox && ro.attached && ro.hasSize) {
          join(MatrixUtils.transformRect(ro.getTransformTo(null), Offset.zero & ro.size));
          ro.visitChildren((child) => cut = cut || ro.describeApproximatePaintClip(child) != null);
        }
      } catch (_) {
        return screen;
      }
    }
    if (!cut) e.debugVisitOnstageChildren((child) => join(_areaCovered(child)));
    return area;
  }

  /// True when [ro]'s parent paints it (false under a zero opacity, an Offstage, an empty clip...).
  bool _painted(RenderObject ro) {
    final parent = ro.parent;
    if (parent == null) return true;
    try {
      return parent.paintsChild(ro);
    } catch (_) {
      return true;
    }
  }

  /// Adds the node for box [ro] (built by widget [w]), if it draws something visible. Returns false when nothing
  /// below it should be visited (a grey box or a text field covers it all).
  bool _visitBox(RenderBox ro, Widget w, {required bool unmasked, required bool inInput}) {
    if (!ro.hasSize || ro.size.isEmpty) return true;
    final Rect rect;
    try {
      rect = MatrixUtils.transformRect(ro.getTransformTo(null), Offset.zero & ro.size);
    } catch (_) {
      return true;
    }
    if (rect.isEmpty || !rect.overlaps(screen)) return true;

    // Anything that can't be read safely: web views, maps, camera previews, video, payment sheets.
    if (ro is PlatformViewRenderBox || ro is RenderDarwinPlatformView || ro is TextureBox) {
      _add(ReplayCapture._node('grey', rect));
      return false;
    }
    // Text fields: never any text, not even its length; a field that hides its text is "secure".
    if (ro is RenderEditable) {
      _add(ReplayCapture._node(ro.obscureText ? 'secure' : 'input', rect));
      return false;
    }
    if (ro is RenderParagraph) {
      final style = ro.text.style;
      String? tx;
      if (unmasked && !inInput && !maskText) {
        // Placeholders of widgets inside the text (WidgetSpan) are left out.
        tx = ro.text.toPlainText(includeSemanticsLabels: false).replaceAll('￼', '');
        if (tx.length > ReplayController.maxText) tx = tx.substring(0, ReplayController.maxText);
      }
      _add(ReplayCapture._node('text', rect, fg: colorHex(style?.color), fs: style?.fontSize, tx: tx));
      return true;
    }
    if (ro is RenderImage) {
      _add(ReplayCapture._node('image', rect));
      return true;
    }
    if (ro is RenderCustomPaint && ro.child == null && (ro.painter ?? ro.foregroundPainter) != null) {
      // One key of a keypad, or a whole one: what is painted can't be told. Only to judge taps, never sent.
      final big = rect.width > _canvas && rect.height > _canvas;
      _add(ReplayCapture._node(big ? 'grey' : 'box', rect), unseenOnly: true);
      return true;
    }
    if (ro is RenderDecoratedBox) {
      final d = ro.decoration;
      if (d is BoxDecoration) {
        if (d.image != null) {
          _add(ReplayCapture._node('image', rect));
        } else {
          final bg = colorHex(d.color ?? d.gradient?.colors.first);
          final radius = d.borderRadius?.resolve(TextDirection.ltr).topLeft.x;
          if (bg != null || d.border != null) _add(ReplayCapture._node('box', rect, bg: bg, r: radius));
        }
      } else if (d is ShapeDecoration) {
        final bg = colorHex(d.color ?? d.gradient?.colors.first);
        if (d.image != null) {
          _add(ReplayCapture._node('image', rect));
        } else if (bg != null) {
          _add(ReplayCapture._node('box', rect, bg: bg, r: _shapeRadius(d.shape)));
        }
      }
      return true;
    }
    if (w is ColoredBox) {
      final bg = colorHex(w.color);
      if (bg != null) _add(ReplayCapture._node('box', rect, bg: bg));
      return true;
    }
    if (ro is RenderPhysicalModel) {
      final bg = colorHex(ro.color);
      final radius = ro.shape == BoxShape.circle
          ? ro.size.shortestSide / 2
          : ro.borderRadius?.resolve(TextDirection.ltr).topLeft.x;
      if (bg != null) _add(ReplayCapture._node('box', rect, bg: bg, r: radius));
      return true;
    }
    if (ro is RenderPhysicalShape) {
      final bg = colorHex(ro.color);
      final clipper = ro.clipper;
      final radius = clipper is ShapeBorderClipper ? _shapeRadius(clipper.shape) : null;
      if (bg != null) _add(ReplayCapture._node('box', rect, bg: bg, r: radius));
      return true;
    }
    return true;
  }

  /// The corner radius of a rounded rectangle [shape], or null for other shapes.
  double? _shapeRadius(ShapeBorder shape) {
    if (shape is RoundedRectangleBorder) return shape.borderRadius.resolve(TextDirection.ltr).topLeft.x;
    if (shape is ContinuousRectangleBorder) return shape.borderRadius.resolve(TextDirection.ltr).topLeft.x;
    return null;
  }

  /// Adds [node] while there is room; [unseenOnly] keeps it out of the frame.
  void _add(Map<String, Object?> node, {bool unseenOnly = false}) {
    final list = _hidden || unseenOnly ? unseen : out;
    if (list.length < limit) list.add(node);
  }
}

/// Connects a [ReplayController] to the running app: notes when frames are drawn, captures at most once a second
/// when something changed, reports taps, and lets the controller send chunks.
class ReplayRecorder {
  /// Makes a recorder for [controller]; nothing happens until [start].
  ReplayRecorder(this.controller);

  /// The controller that decides what is kept and sends it.
  final ReplayController controller;

  /// True when a frame was drawn since the last capture.
  bool _changed = true;
  bool _started = false;
  Timer? _timer;

  /// Where and when each pointer that may become a recorded tap went down, to tell a tap from a drag.
  final Map<int, ({Offset position, int at})> _downs = {};

  /// Starts watching frames and taps and the one-second capture timer. Safe to call more than once.
  void start() {
    if (_started) return;
    _started = true;
    SchedulerBinding.instance.addPersistentFrameCallback((_) => _changed = true);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => tick());
  }

  /// Stops the timer and tap reports (frame notes stay registered but do nothing harmful).
  void stop() {
    _timer?.cancel();
    _timer = null;
    if (_started) GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
    _started = false;
  }

  /// Captures a frame when one is wanted and the screen changed, then lets the controller send what is due.
  void tick() {
    try {
      if (_changed && controller.wantsFrame()) {
        _changed = false;
        final view = WidgetsBinding.instance.platformDispatcher.implicitView;
        final nodes = ReplayCapture.captureApp(maskText: controller.maskText);
        if (nodes != null && view != null) {
          final size = view.physicalSize / view.devicePixelRatio;
          controller.addFrame(nodes, sw: size.width, sh: size.height);
        }
      }
      unawaited(controller.tick().catchError((Object _) {}));
    } catch (_) {
      // Replay must never break the app.
    }
  }

  /// Reports a tap: a pointer that went up close to where it went down. Whether it may be recorded is decided when
  /// it goes down, by the screen at that moment (the app's reaction shows a frame later at the earliest).
  void _onPointer(PointerEvent event) {
    if (event is PointerDownEvent) {
      if (_mayRecord(event.position)) {
        _downs[event.pointer] = (position: event.position, at: controller.now());
      }
    } else if (event is PointerUpEvent) {
      final down = _downs.remove(event.pointer);
      if (down != null && (event.position - down.position).distance < kTouchSlop) {
        controller.addTap(down.position.dx, down.position.dy, at: down.at);
      }
    } else if (event is PointerCancelEvent) {
      _downs.remove(event.pointer);
    }
  }

  /// True when a tap at [at] can't give away what was typed: the screen could be read whole and [at] is on nothing
  /// grey (a keypad the app draws, a private area, a web view).
  bool _mayRecord(Offset at) {
    try {
      if (!controller.wantsTaps) return false;
      final nodes = ReplayCapture.forTap();
      final seen = nodes == null ? null : hideKeypads(nodes);
      return seen != null && tapAllowed(seen, at.dx, at.dy);
    } catch (_) {
      return false; // replay must never break the app
    }
  }
}
