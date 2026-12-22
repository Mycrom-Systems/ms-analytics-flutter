/// What replay hides because of where it is on the screen: number pads the app draws itself, and taps that could
/// give away what was typed on one.
///
/// The phone's own keyboard is another window, so its keys never reach the SDK. A PIN pad drawn by the app is made
/// of ordinary buttons: with their places known, tap positions spell the PIN. So a group of boxes laid out like a
/// keypad is sent as one grey box, and a tap that lands on anything grey (a keypad, a private area, a web view, a
/// map) is never kept. When in doubt the tap is dropped.
///
/// The rules are the same in all four SDKs (React Native `privacy.ts`, iOS `ReplayPrivacy.swift`, Android
/// `ReplayPrivacy.kt`), checked by the shared cases in `tap_vectors.json`: change them together.
library;

import 'dart:math';

/// One wireframe node as the contract describes it (see capture.dart).
typedef ReplayNode = Map<String, Object?>;

/// A key is at least this big and at most this big, in points (bigger things are cards or photos).
const double _minW = 4;
const double _maxW = 360;
const double _minH = 8;
const double _maxH = 160;

/// Centres this close, in points, are in the same row or column.
const double _near = 8;

/// Fewest keys that make a keypad: the digits 1 to 9, less one that is made differently (a 1 without letters).
const int _minKeys = 8;

/// This many keys in one row are a row of digits, a letter keyboard or a calendar.
const int _longRow = 7;

/// Rows of one keypad are at most this far apart, in points.
const double _maxPitch = 220;

/// A rectangle in screen points: left, top, right and bottom.
class _Area {
  /// Makes the rectangle from its four sides.
  const _Area(this.l, this.t, this.r, this.b);

  /// The four sides.
  final double l, t, r, b;

  /// True when this and [o] share a point.
  bool touches(_Area o) => l <= o.r && o.l <= r && t <= o.b && o.t <= b;

  /// The rectangle around this and [o].
  _Area around(_Area o) => _Area(min(l, o.l), min(t, o.t), max(r, o.r), max(b, o.b));
}

/// One possible key: its centre and size.
class _Cell {
  /// Makes a key centred at ([x], [y]).
  const _Cell(this.x, this.y, this.w, this.h);

  /// The centre, the width and the height.
  final double x, y, w, h;
}

/// The number under [key] of [n] (0 when it has none).
double _of(ReplayNode n, String key) => (n[key] as num? ?? 0).toDouble();

/// [nodes] with every keypad replaced by one grey box, on top. The same list when there is none.
List<ReplayNode> hideKeypads(List<ReplayNode> nodes) {
  final areas = _keypads(nodes);
  if (areas.isEmpty) return nodes;
  // One box around areas that overlap, so the same pad found twice (keys and their labels) is one box.
  final merged = <_Area>[];
  for (var a in areas) {
    var at = merged.indexWhere(a.touches);
    while (at >= 0) {
      a = a.around(merged.removeAt(at)); // the bigger box may reach one that was passed over: look again
      at = merged.indexWhere(a.touches);
    }
    merged.add(a);
  }
  num tenth(double v) => (v * 10).roundToDouble() / 10;
  return [
    for (final n in nodes)
      if (!merged.any((a) => _within(n, a))) n,
    for (final a in merged)
      <String, Object?>{'k': 'grey', 'x': tenth(a.l), 'y': tenth(a.t), 'w': tenth(a.r - a.l), 'h': tenth(a.b - a.t)},
  ];
}

/// True when a tap at ([x], [y]) may be kept, given the screen as it was when the finger went down ([nodes], after
/// [hideKeypads]). False on anything grey: a keypad, a private area, a web view, a map or anything else that can't
/// be read.
bool tapAllowed(List<ReplayNode> nodes, double x, double y) => !nodes.any((n) {
      final left = _of(n, 'x');
      final top = _of(n, 'y');
      return n['k'] == 'grey' && x >= left && x <= left + _of(n, 'w') && y >= top && y <= top + _of(n, 'h');
    });

/// True when [n]'s centre is in [a] and it isn't something bigger behind it (a card, the screen's background).
bool _within(ReplayNode n, _Area a) {
  final w = _of(n, 'w');
  final h = _of(n, 'h');
  final x = _of(n, 'x') + w / 2;
  final y = _of(n, 'y') + h / 2;
  return x >= a.l && x <= a.r && y >= a.t && y <= a.b && w * h <= (a.r - a.l) * (a.b - a.t);
}

/// Every area of [nodes] laid out like a keypad. Only boxes and labels count: a grid of photos isn't one.
List<_Area> _keypads(List<ReplayNode> nodes) {
  final cells = <_Cell>[];
  for (final n in nodes) {
    final w = _of(n, 'w');
    final h = _of(n, 'h');
    if ((n['k'] == 'box' || n['k'] == 'text') && w >= _minW && w <= _maxW && h >= _minH && h <= _maxH) {
      cells.add(_Cell(_of(n, 'x') + w / 2, _of(n, 'y') + h / 2, w, h));
    }
  }
  if (cells.length < _longRow) return const [];
  final found = <_Area>[];
  final seen = <(int, int)>{};
  for (final seed in cells) {
    if (!seen.add((seed.w.round(), seed.h.round()))) continue;
    // Keys share a height; a label's width depends on its digit ("1" is narrower than "8").
    final alike = [
      for (final c in cells)
        if ((c.h - seed.h).abs() <= 0.2 * seed.h && c.w >= 0.5 * seed.w && c.w <= 2 * seed.w) c,
    ];
    if (alike.length >= _longRow) found.addAll(_keypadsIn(alike));
  }
  return found;
}

/// The keypads among cells of one size.
List<_Area> _keypadsIn(List<_Cell> cells) {
  final rows = _rowsOf(cells);
  return [
    for (final row in rows)
      if (_columnsOf(row).length >= _longRow) _around(row, _near, row.map((c) => c.h).reduce(max)),
    for (final template in rows)
      for (final columns in _evenRuns(_columnsOf(template))) ..._gridsIn(rows, columns),
  ];
}

/// The blocks of rows whose cells stand in [columns] and hold enough keys to be a keypad.
List<_Area> _gridsIn(List<List<_Cell>> rows, List<double> columns) {
  final found = <_Area>[];
  var block = <List<_Cell>>[];
  var keys = 0;
  void finish() {
    if (block.length >= 2 && keys >= _minKeys) {
      final pitch = (block.last.first.y - block.first.first.y) / (block.length - 1);
      final step = (columns.last - columns.first) / (columns.length - 1);
      found.add(_around([for (final row in block) ...row], step / 2, pitch));
    }
    block = [];
    keys = 0;
  }

  for (final row in rows) {
    final inColumns = [
      for (final c in row)
        if (columns.any((x) => (c.x - x).abs() <= _near)) c,
    ];
    final count = _columnsOf(inColumns).length;
    if (count < 2) continue; // a lone cell isn't part of the grid
    if (block.isNotEmpty && row.first.y - block.last.first.y > _maxPitch) finish();
    block.add(inColumns);
    keys += count;
  }
  finish();
  return found;
}

/// Groups [cells] into rows by the height of their centres, top to bottom; each row is sorted left to right.
List<List<_Cell>> _rowsOf(List<_Cell> cells) {
  final rows = <List<_Cell>>[];
  for (final c in [...cells]..sort((a, b) => a.y.compareTo(b.y))) {
    if (rows.isNotEmpty && c.y - rows.last.first.y <= _near) {
      rows.last.add(c);
    } else {
      rows.add([c]);
    }
  }
  for (final row in rows) {
    row.sort((a, b) => a.x.compareTo(b.x));
  }
  return rows;
}

/// The centres of a sorted row, leaving out one drawn on top of another (a button and its label).
List<double> _columnsOf(List<_Cell> row) {
  final xs = <double>[];
  for (final c in row) {
    if (xs.isEmpty || c.x - xs.last > _near) xs.add(c.x);
  }
  return xs;
}

/// The runs of three or more evenly spaced centres in [xs] (the columns a keypad could have).
List<List<double>> _evenRuns(List<double> xs) {
  final runs = <List<double>>[];
  for (var i = 0; i + 2 < xs.length; i++) {
    var low = xs[i + 1] - xs[i];
    var high = low;
    var end = i + 1;
    while (end + 1 < xs.length) {
      final gap = xs[end + 1] - xs[end];
      if (max(high, gap) > 1.35 * min(low, gap)) break;
      low = min(low, gap);
      high = max(high, gap);
      end += 1;
    }
    if (end - i >= 2) runs.add(xs.sublist(i, end + 1));
  }
  return runs;
}

/// The rectangle around [cells], grown by [padX] and [padY] a side (so a lone 0 under the 8 is inside).
_Area _around(List<_Cell> cells, double padX, double padY) => _Area(
      cells.map((c) => c.x - c.w / 2).reduce(min) - padX,
      cells.map((c) => c.y - c.h / 2).reduce(min) - padY,
      cells.map((c) => c.x + c.w / 2).reduce(max) + padX,
      cells.map((c) => c.y + c.h / 2).reduce(max) + padY,
    );
