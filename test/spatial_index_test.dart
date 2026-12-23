import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final id = Column.ints('id');
  final x = Column.doubles('x').nullable;
  final y = Column.doubles('y').nullable;

  /// Live rows as (id, x, y), in table order.
  List<(int, double?, double?)> rowsOf(DataFrame frame) => [
        for (var row = 0; row < frame.length; row++)
          (frame.get(id, row), frame.get(x, row), frame.get(y, row)),
      ];

  bool indexed((int, double?, double?) r) =>
      r.$2 != null && r.$3 != null && r.$2!.isFinite && r.$3!.isFinite;

  double distance((int, double?, double?) r, double px, double py) {
    final dx = r.$2! - px;
    final dy = r.$3! - py;
    return dx * dx + dy * dy;
  }

  /// Brute force: ids within the box, in table order.
  List<int> inBox(List<(int, double?, double?)> rows, double l, double b,
          double r, double t) =>
      [
        for (final row in rows)
          if (indexed(row) &&
              row.$2! >= l &&
              row.$2! <= r &&
              row.$3! >= b &&
              row.$3! <= t)
            row.$1,
      ];

  /// Brute force: ids by distance, ties in table order (a stable sort).
  List<int> byDistance(
      List<(int, double?, double?)> rows, double px, double py) {
    final live = [
      for (final row in rows)
        if (indexed(row)) row
    ];
    final order = [for (var i = 0; i < live.length; i++) i]..sort((a, b) {
        final c =
            distance(live[a], px, py).compareTo(distance(live[b], px, py));
        return c != 0 ? c : a.compareTo(b);
      });
    return [for (final i in order) live[i].$1];
  }

  test('queries match brute force through random changes', () {
    final random = Random(9);
    final frame = DataFrame([id, x, y], chunkSize: 16);
    final history = frame.history(limit: 1000);
    // whole-number points make many ties and points on cell edges
    double coordinate() => switch (random.nextInt(40)) {
          0 => -1e15, // far beyond the grid: clamped into edge cells
          1 => double.nan,
          _ => (random.nextInt(41) - 20).toDouble(),
        };
    var next = 0;
    final index = frame.spatialIndex(x, y, cell: 3);
    for (var round = 0; round < 1500; round++) {
      final length = frame.length;
      switch (random.nextInt(12)) {
        case 0 || 1 || 2 || 3:
          final n = next++;
          frame.add((row) => row
            ..set(id, n)
            ..set(x, random.nextInt(15) == 0 ? null : coordinate())
            ..set(y, coordinate()));
        case 4 when length > 0:
          frame.deleteRow(random.nextInt(length));
        case 5 when length > 0:
          frame.set(
              random.nextBool() ? x : y, random.nextInt(length), coordinate());
        case 6:
          history.undo();
        case 7:
          history.redo();
        case 8 when round % 100 == 0:
          frame.compact();
        case 9 when round % 150 == 0:
          frame.keepLast(60 + random.nextInt(40));
        case 10 when round % 200 == 0:
          frame.keepAll();
        case 11:
          frame.deleteWhere(id.lt(next - 120));
      }
      if (round % 3 != 0) continue;
      final rows = rowsOf(frame);
      final px = (random.nextInt(50) - 25).toDouble();
      final py = (random.nextInt(50) - 25).toDouble();
      final w = random.nextInt(20).toDouble();
      final h = random.nextInt(20).toDouble();
      expect(index.within(px, py, px + w, py + h).column(id).toList(),
          inBox(rows, px, py, px + w, py + h),
          reason: 'within, round $round');
      final radius = random.nextInt(12).toDouble();
      final sorted = byDistance(rows, px, py);
      expect(
          index.near(px, py, radius).column(id).toList(),
          [
            for (final n in sorted)
              if (distance(rows.firstWhere((r) => r.$1 == n), px, py) <=
                  radius * radius)
                n,
          ],
          reason: 'near, round $round');
      // a box over the whole world visits the cells in use, not the grid
      expect(index.within(-1e300, -1e300, 1e300, 1e300).column(id).toList(),
          inBox(rows, -1e300, -1e300, 1e300, 1e300),
          reason: 'world, round $round');
      final count = random.nextInt(12);
      expect(index.nearest(px, py, count).column(id).toList(),
          sorted.take(count).toList(),
          reason: 'nearest, round $round');
    }
  });

  test('nearest searches outward and finds far points too', () {
    final frame = DataFrame([id, x, y]);
    final index = frame.spatialIndex(x, y, cell: 1);
    for (final (n, px, py) in [(0, 0.5, 0.5), (1, 3.2, 0.1), (2, 900.0, 0.0)]) {
      frame.add((row) => row
        ..set(id, n)
        ..set(x, px)
        ..set(y, py));
    }
    expect(index.nearest(0, 0, 1).column(id).toList(), [0]);
    expect(index.nearest(3, 0, 2).column(id).toList(), [1, 0]);
    expect(index.nearest(1000, 0, 1).column(id).toList(), [2]);
    expect(index.nearest(0, 0, 10).column(id).toList(), [0, 1, 2]);
    expect(index.nearest(0, 0, 0).length, 0);
    expect(index.near(0, 0, 3.3).column(id).toList(), [0, 1]);
    // a view is a snapshot with every column
    expect(index.within(0, 0, 1, 1).rowAt(0), {'id': 0, 'x': 0.5, 'y': 0.5});
  });

  test('rows streamed in from a .vctr file are found as they arrive', () {
    final original = DataFrame([id, x, y], chunkSize: 16);
    for (var i = 0; i < 100; i++) {
      original.add((row) => row
        ..set(id, i)
        ..set(x, (i % 10).toDouble())
        ..set(y, (i ~/ 10).toDouble()));
    }
    original.deleteWhere(id.lt(30));
    final bytes = original.toVectored(blockRows: 20);
    final stream = VectoredStream();
    var at = 0;
    while (!stream.hasFrame) {
      stream.add(Uint8List.sublistView(bytes, at, at += 64));
    }
    final index = stream.frame.spatialIndex(x, y, cell: 2);
    index.within(0, 0, 0, 0); // built before the rest arrives
    while (at < bytes.length) {
      stream.add(Uint8List.sublistView(bytes, at, min(bytes.length, at += 97)));
    }
    expect(index.within(0, 0, 9, 9).column(id).toList(),
        [for (var i = 30; i < 100; i++) i]);
    expect(index.nearest(0, 0, 1).column(id).toList(), [30]);
  });

  test('the same index comes back, and goes with its columns', () {
    final frame = DataFrame([id, x, y]);
    final index = frame.spatialIndex(x, y, cell: 2);
    expect(frame.spatialIndex(x, y, cell: 2), same(index));
    expect(frame.spatialIndex(x, y, cell: 4), isNot(same(index)));
    expect(() => frame.spatialIndex(x, y, cell: 0), throwsArgumentError);
    expect(
        () => frame.spatialIndex(x, y, cell: double.nan), throwsArgumentError);
    // an expression works as a coordinate
    final shifted = frame.spatialIndex(x + 10, y, cell: 2);
    frame.add((row) => row
      ..set(id, 1)
      ..set(x, 0.0)
      ..set(y, 0.0));
    expect(shifted.within(9, -1, 11, 1).length, 1);
    index.drop();
    expect(frame.spatialIndex(x, y, cell: 2), isNot(same(index)));
    frame.removeColumn(y);
    frame.add((row) => row
      ..set(id, 2)
      ..set(x, 1.0));
    expect(frame.length, 2);
  });
}
