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

/// A key is at least this big, in points.
const double _minW = 4;
const double _minH = 8;

/// A key is at most this big, in points, or this share of the window when that is more (bigger things are cards).
const double _maxW = 360;
const double _maxWShare = 0.36;
const double _maxH = 160;
const double _maxHShare = 0.2;

/// Centres this close, in points, are in the same column; in the same row also when they are a quarter key apart.
const double _near = 8;

/// Fewest keys in only two columns that make a keypad: all ten digits, five rows of two.
const int _minKeysOfTwo = 10;

/// Fewest keys that make a keypad: the digits 1 to 9, less two that are made differently or don't show.
const int _minKeys = 7;

/// This many keys in one row are a row of digits, a letter keyboard or a calendar.
const int _longRow = 7;

/// Rows of one keypad are at most this far apart, in points, or this share of the window.
const double _maxPitch = 220;
const double _maxPitchShare = 0.3;

/// A key by itself (a 0) this many rows above or below the others still belongs to them.
const double _loner = 2.5;

/// The most comparisons for one screen: the search runs on the thread the app draws on.
const int _maxWork = 60000;

/// What one search may still spend, and the furthest apart two rows may be.
class _Search {
  /// Makes a search that may spend [work].
  _Search(this.work, this.pitch);

  /// The comparisons left.
  int work;

  /// The furthest apart two rows of one keypad may be, in points.
  final double pitch;

  /// Counts [n] comparisons. False once there were too many: the search is given up.
  bool spend(int n) {
    work -= n;
    return work >= 0;
  }
}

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

/// [nodes] with every keypad replaced by one grey box, on top. The same list when there is none. Null when there was
/// too much to search, or a place that isn't a number: a keypad may be there, so the screen must be treated as one that
/// couldn't be read whole.
List<ReplayNode>? hideKeypads(List<ReplayNode> nodes) {
  // A view scaled by "not a number" has no place, and one such size would make every key look too big.
  if (nodes.any((n) => ['x', 'y', 'w', 'h'].any((side) => !_of(n, side).isFinite))) return null;
  final areas = _keypads(nodes);
  if (areas == null) return null;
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
/// [hideKeypads]). False on anything grey (a keypad, a private area, a web view, a map or anything else that can't be
/// read) and on a password field.
bool tapAllowed(List<ReplayNode> nodes, double x, double y) => !nodes.any((n) {
      final left = _of(n, 'x');
      final top = _of(n, 'y');
      final closed = n['k'] == 'grey' || n['k'] == 'secure';
      return closed && x >= left && x <= left + _of(n, 'w') && y >= top && y <= top + _of(n, 'h');
    });

/// True when [n]'s centre is in [a] and it isn't something bigger behind it (a card, the screen's background).
bool _within(ReplayNode n, _Area a) {
  final w = _of(n, 'w');
  final h = _of(n, 'h');
  final x = _of(n, 'x') + w / 2;
  final y = _of(n, 'y') + h / 2;
  return x >= a.l && x <= a.r && y >= a.t && y <= a.b && w * h <= (a.r - a.l) * (a.b - a.t);
}

/// Every area of [nodes] laid out like a keypad. Only boxes and labels count: a grid of photos isn't one. Null when
/// there was too much to look through.
List<_Area>? _keypads(List<ReplayNode> nodes) {
  // The window reaches at least as far as what is in it.
  var width = 0.0;
  var height = 0.0;
  for (final n in nodes) {
    width = max(width, _of(n, 'x') + _of(n, 'w'));
    height = max(height, _of(n, 'y') + _of(n, 'h'));
  }
  final maxW = max(_maxW, _maxWShare * width);
  final maxH = max(_maxH, _maxHShare * height);
  final cells = <_Cell>[];
  for (final n in nodes) {
    final w = _of(n, 'w');
    final h = _of(n, 'h');
    if ((n['k'] == 'box' || n['k'] == 'text') && w >= _minW && w <= maxW && h >= _minH && h <= maxH) {
      cells.add(_Cell(_of(n, 'x') + w / 2, _of(n, 'y') + h / 2, w, h));
    }
  }
  final found = <_Area>[];
  if (cells.length < _minKeys) return found;
  final search = _Search(_maxWork, max(_maxPitch, _maxPitchShare * height));
  final sizes = <(int, int)>{};
  final seen = <String>{};
  for (final seed in cells) {
    // Widths a fifth apart find the same keys, so only one of them is tried.
    if (!sizes.add(((log(seed.w) / log(1.2)).floor(), seed.h.round()))) continue;
    if (!search.spend(cells.length)) return null;
    // Keys share a height; a label's width depends on its digit ("1" is narrower than "8").
    final alike = <int>[
      for (final (i, c) in cells.indexed)
        if ((c.h - seed.h).abs() <= 0.2 * seed.h && c.w >= 0.5 * seed.w && c.w <= 2 * seed.w) i,
    ];
    if (alike.length < _minKeys || !seen.add(alike.join(' '))) continue;
    if (!_addKeypads([for (final i in alike) cells[i]], search, found)) return null;
  }
  return found;
}

/// Adds the keypads among cells of one size to [found]. False when that was too much work.
bool _addKeypads(List<_Cell> cells, _Search search, List<_Area> found) {
  final rows = _rowsOf(cells);
  final centres = [for (final row in rows) _columnsOf(row)];
  for (final (i, row) in rows.indexed) {
    if (centres[i].length >= _longRow) found.add(_around(row, _near, row.map((c) => c.h).reduce(max)));
  }
  final tried = <String>{};
  for (final template in centres) {
    for (final columns in template.length == 2 ? [template] : _evenRuns(template)) {
      if (!tried.add(columns.map((x) => x.round()).join(' '))) continue;
      if (!search.spend(cells.length + rows.length * columns.length)) return false;
      found.addAll(_gridsIn(rows, centres, columns, search.pitch));
    }
  }
  return true;
}

/// The blocks of rows whose keys stand in [columns] and are enough to be a keypad. [centres] are the rows' centres;
/// rows more than [pitch] apart aren't one block.
List<_Area> _gridsIn(List<List<_Cell>> rows, List<List<double>> centres, List<double> columns, double pitch) {
  final found = <_Area>[];
  var block = <int>[];
  var keys = 0;
  void finish() {
    final area = _keypadArea(rows, centres, block, keys, columns);
    if (area != null) found.add(area);
    block = [];
    keys = 0;
  }

  for (var i = 0; i < rows.length; i++) {
    final count = _matches(centres[i], columns);
    if (count < 2) continue; // a row with one key isn't part of the grid
    if (block.isNotEmpty && rows[i].first.y - rows[block.last].first.y > pitch) finish();
    block.add(i);
    keys += count;
  }
  finish();
  return found;
}

/// The area of the keypad whose [block] of rows has [keys] keys in [columns], or null when they are too few. A key by
/// itself in its row (the 7 when 8 and 9 don't show, the 0) counts too, but only one: a list below isn't more keys.
_Area? _keypadArea(
  List<List<_Cell>> rows,
  List<List<double>> centres,
  List<int> block,
  int keys,
  List<double> columns,
) {
  // One fewer here, for the key by itself.
  if (block.length < 2 || keys < (columns.length == 2 ? _minKeysOfTwo : _minKeys - 1)) return null;
  final top = rows[block.first].first.y;
  final bottom = rows[block.last].first.y;
  final pitch = (bottom - top) / (block.length - 1);
  final step = (columns.last - columns.first) / (columns.length - 1);
  final reach = _loner * pitch;
  final alone = [
    for (final (i, row) in rows.indexed)
      if (row.first.y >= top - reach && row.first.y <= bottom + reach && _matches(centres[i], columns) == 1) row,
  ];
  if (keys + min(alone.length, 1) < _minKeys) return null;
  final pad = _around(_cellsIn([for (final i in block) rows[i]], columns), step / 2, pitch);
  // None when the key stands right on the edge of its column, where the two ways of measuring can differ.
  final loners = _cellsIn(alone, columns);
  return loners.isEmpty ? pad : pad.around(_around(loners, _near, _near));
}

/// How many of [columns] have a centre of [xs] in them; both are sorted. A plain loop: it runs for every row and grid.
int _matches(List<double> xs, List<double> columns) {
  var count = 0;
  var i = 0;
  for (final column in columns) {
    while (i < xs.length && xs[i] < column - _near) {
      i++;
    }
    if (i < xs.length && xs[i] <= column + _near) count++;
  }
  return count;
}

/// The cells of [rows] that stand in one of [columns].
List<_Cell> _cellsIn(List<List<_Cell>> rows, List<double> columns) => [
      for (final row in rows)
        for (final c in row)
          if (columns.any((x) => (c.x - x).abs() <= _near)) c,
    ];

/// Groups [cells] into rows by the height of their centres, top to bottom; each row is sorted left to right.
List<List<_Cell>> _rowsOf(List<_Cell> cells) {
  final rows = <List<_Cell>>[];
  for (final c in [...cells]..sort((a, b) => a.y.compareTo(b.y))) {
    if (rows.isNotEmpty && c.y - rows.last.first.y <= max(_near, rows.last.first.h / 4)) {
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
