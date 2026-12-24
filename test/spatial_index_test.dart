import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/src/rtree.dart';
import 'package:vectored/vectored.dart';

/// A live row: its id and its values by column name.
typedef Row = (int, Map<String, double?>);

void main() {
  final id = Column.ints('id');
  final x = Column.doubles('x').nullable;
  final y = Column.doubles('y').nullable;
  final z = Column.doubles('z').nullable;
  final x2 = Column.doubles('x2').nullable;
  final y2 = Column.doubles('y2').nullable;

  /// Live rows in table order.
  List<Row> rowsOf(DataFrame frame) => [
        for (var row = 0; row < frame.length; row++)
          (
            frame.get(id, row),
            {
              for (final c in [x, y, z, x2, y2]) c.name: frame.get(c, row),
            }
          ),
      ];

  /// The values of [names] in [row], or null if any has no place.
  List<double>? valuesOf(Row row, List<String> names) {
    final values = [for (final name in names) row.$2[name]];
    if (values.any((v) => v == null || !v.isFinite)) return null;
    return [for (final v in values) v!];
  }

  /// Ids of rows [accept] keeps, in table order.
  List<int> where(List<Row> rows, bool Function(Row row) accept) => [
        for (final row in rows)
          if (accept(row)) row.$1
      ];

  /// Ids of rows with a distance, nearest first, ties in table order,
  /// within [reach] or the first [count].
  List<int> byDistance(List<Row> rows, double? Function(Row row) distance,
      {double? reach, int? count}) {
    final found = [
      for (final row in rows)
        if (distance(row) case final d? when reach == null || d <= reach)
          (row.$1, d),
    ];
    final order = [for (var i = 0; i < found.length; i++) i]..sort((a, b) {
        final c = found[a].$2.compareTo(found[b].$2);
        return c != 0 ? c : a.compareTo(b);
      });
    return [for (final i in order.take(count ?? order.length)) found[i].$1];
  }

  double squared(List<double> a, List<double> b) {
    var sum = 0.0;
    for (var k = 0; k < a.length; k++) {
      sum += (a[k] - b[k]) * (a[k] - b[k]);
    }
    return sum;
  }

  double boxGap(List<double> low, List<double> high, List<double> p) {
    var sum = 0.0;
    for (var k = 0; k < p.length; k++) {
      final d = p[k] < low[k]
          ? low[k] - p[k]
          : p[k] > high[k]
              ? p[k] - high[k]
              : 0.0;
      sum += d * d;
    }
    return sum;
  }

  (List<double>, List<double>) boxOf(List<double> a, List<double> b) => (
        [for (var k = 0; k < a.length; k++) min(a[k], b[k])],
        [for (var k = 0; k < a.length; k++) max(a[k], b[k])],
      );

  bool meets(List<double> lowA, List<double> highA, List<double> lowB,
      List<double> highB) {
    for (var k = 0; k < lowA.length; k++) {
      if (lowA[k] > highB[k] || highA[k] < lowB[k]) return false;
    }
    return true;
  }

  double turn(
          double ax, double ay, double bx, double by, double cx, double cy) =>
      (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);

  bool onSegment(List<double> s, double px, double py) =>
      px >= min(s[0], s[2]) &&
      px <= max(s[0], s[2]) &&
      py >= min(s[1], s[3]) &&
      py <= max(s[1], s[3]);

  bool crosses(List<double> s, List<double> t) {
    final d1 = turn(t[0], t[1], t[2], t[3], s[0], s[1]);
    final d2 = turn(t[0], t[1], t[2], t[3], s[2], s[3]);
    final d3 = turn(s[0], s[1], s[2], s[3], t[0], t[1]);
    final d4 = turn(s[0], s[1], s[2], s[3], t[2], t[3]);
    if (d1 * d2 < 0 && d3 * d4 < 0) return true;
    return d1 == 0 && onSegment(t, s[0], s[1]) ||
        d2 == 0 && onSegment(t, s[2], s[3]) ||
        d3 == 0 && onSegment(s, t[0], t[1]) ||
        d4 == 0 && onSegment(s, t[2], t[3]);
  }

  /// A segment meets a box when an end is inside or it crosses an edge.
  bool segmentInBox(List<double> s, List<double> low, List<double> high) {
    bool inside(double px, double py) =>
        px >= low[0] && px <= high[0] && py >= low[1] && py <= high[1];
    if (inside(s[0], s[1]) || inside(s[2], s[3])) return true;
    final (l, b, r, t) = (low[0], low[1], high[0], high[1]);
    return [
      [l, b, r, b],
      [r, b, r, t],
      [r, t, l, t],
      [l, t, l, b],
    ].any((edge) => crosses(s, edge));
  }

  /// Squared distance to the nearer end, or across to the line.
  double segmentGap(List<double> stored, List<double> p) {
    // left end first, lower end first on a tie, as the index keeps it
    final flip = stored[0] > stored[2] ||
        stored[0] == stored[2] && stored[1] > stored[3];
    final s = flip ? [stored[2], stored[3], stored[0], stored[1]] : stored;
    final dx = s[2] - s[0];
    final dy = s[3] - s[1];
    final double line;
    if ((p[0] - s[0]) * dx + (p[1] - s[1]) * dy <= 0) {
      line = squared([s[0], s[1]], p);
    } else if ((p[0] - s[2]) * dx + (p[1] - s[3]) * dy >= 0) {
      line = squared([s[2], s[3]], p);
    } else {
      final across = dx * (p[1] - s[1]) - dy * (p[0] - s[0]);
      line = across * across / (dx * dx + dy * dy);
    }
    final (low, high) = boxOf([s[0], s[1]], [s[2], s[3]]);
    return max(line, boxGap(low, high, p));
  }

  test('every kind of index matches brute force through random changes', () {
    final random = Random(9);
    final frame = DataFrame([id, x, y, z, x2, y2], chunkSize: 16);
    final history = frame.history(limit: 1000);
    // whole numbers make many ties, shared edges and touching segments
    double? coordinate() => switch (random.nextInt(60)) {
          0 => -1e15, // far away: the grid clamps it into its edge cells
          1 => double.nan,
          2 => null,
          _ => (random.nextInt(41) - 20).toDouble(),
        };
    var next = 0;
    final grid = frame.gridIndex(x, y, cell: 3);
    final flat = frame.pointIndex([x, y]);
    final deep = frame.pointIndex([x, y, z]);
    final line = frame.pointIndex([z]);
    final boxes = frame.boxIndex([x, y], [x2, y2]);
    final segments = frame.segmentIndex([x, y], [x2, y2]);
    for (var round = 0; round < 1500; round++) {
      final length = frame.length;
      switch (random.nextInt(12)) {
        case 0 || 1 || 2 || 3:
          final n = next++;
          frame.add((row) {
            row.set(id, n);
            for (final c in [x, y, z, x2, y2]) {
              row.set(c, coordinate());
            }
          });
        case 4 when length > 0:
          frame.deleteRow(random.nextInt(length));
        case 5 when length > 0:
          final columns = [x, y, z, x2, y2];
          frame.set(
              columns[random.nextInt(5)], random.nextInt(length), coordinate());
        case 6:
          history.undo();
        case 7:
          history.redo();
        case 8 when round % 100 == 0:
          frame.compact();
        case 9 when round % 150 == 0:
          frame.keepLast(250 + random.nextInt(100));
        case 10 when round % 200 == 0:
          frame.keepAll();
        case 11:
          frame.deleteWhere(id.lt(next - 400));
      }
      if (round % 3 != 0) continue;
      final rows = rowsOf(frame);
      double at() => (random.nextInt(50) - 25).toDouble();
      final p = [at(), at(), at()];
      final q = [at(), at(), at()];
      final (low, high) = boxOf(p, q);
      final radius = random.nextInt(12).toDouble();
      final count = random.nextInt(12);
      final reason = 'round $round';

      // points, in one, two and three dimensions
      for (final (index, names) in [
        (flat, ['x', 'y']),
        (deep, ['x', 'y', 'z']),
        (line, ['z']),
      ]) {
        final d = names.length;
        final (l, h) = (low.sublist(0, d), high.sublist(0, d));
        final at = p.sublist(0, d);
        expect(
            index.within(q.sublist(0, d), at).column(id).toList(),
            where(rows, (r) {
              final v = valuesOf(r, names);
              return v != null && meets(v, v, l, h);
            }),
            reason: 'within $d, $reason');
        double? distance(Row r) {
          final v = valuesOf(r, names);
          return v == null ? null : squared(v, at);
        }

        expect(index.near(at, radius).column(id).toList(),
            byDistance(rows, distance, reach: radius * radius),
            reason: 'near $d, $reason');
        expect(index.nearest(at, count).column(id).toList(),
            byDistance(rows, distance, count: count),
            reason: 'nearest $d, $reason');
      }

      // the grid answers as the two-dimensional tree does
      expect(grid.within(p.sublist(0, 2), q.sublist(0, 2)).column(id).toList(),
          flat.within(p.sublist(0, 2), q.sublist(0, 2)).column(id).toList(),
          reason: 'grid within, $reason');
      expect(grid.near(p.sublist(0, 2), radius).column(id).toList(),
          flat.near(p.sublist(0, 2), radius).column(id).toList(),
          reason: 'grid near, $reason');
      expect(grid.nearest(p.sublist(0, 2), count).column(id).toList(),
          flat.nearest(p.sublist(0, 2), count).column(id).toList(),
          reason: 'grid nearest, $reason');
      expect(grid.within([-1e300, -1e300], [1e300, 1e300]).column(id).toList(),
          flat.within([-1e300, -1e300], [1e300, 1e300]).column(id).toList(),
          reason: 'grid world, $reason');

      // boxes
      final (l2, h2) = (low.sublist(0, 2), high.sublist(0, 2));
      final p2 = p.sublist(0, 2);
      (List<double>, List<double>)? boxOfRow(Row r) {
        final a = valuesOf(r, ['x', 'y']);
        final b = valuesOf(r, ['x2', 'y2']);
        return a == null || b == null ? null : boxOf(a, b);
      }

      expect(
          boxes.overlapping(p2, q.sublist(0, 2)).column(id).toList(),
          where(rows, (r) {
            final box = boxOfRow(r);
            return box != null && meets(box.$1, box.$2, l2, h2);
          }),
          reason: 'overlapping, $reason');
      expect(
          boxes.containing(p2).column(id).toList(),
          where(rows, (r) {
            final box = boxOfRow(r);
            return box != null && meets(box.$1, box.$2, p2, p2);
          }),
          reason: 'containing, $reason');
      double? toBox(Row r) {
        final box = boxOfRow(r);
        return box == null ? null : boxGap(box.$1, box.$2, p2);
      }

      expect(boxes.near(p2, radius).column(id).toList(),
          byDistance(rows, toBox, reach: radius * radius),
          reason: 'boxes near, $reason');
      expect(boxes.nearest(p2, count).column(id).toList(),
          byDistance(rows, toBox, count: count),
          reason: 'boxes nearest, $reason');

      // segments
      List<double>? segmentOf(Row r) => valuesOf(r, ['x', 'y', 'x2', 'y2']);
      final path = [p[0], p[1], q[0], q[1]];
      expect(
          segments.crossing(p2, q.sublist(0, 2)).column(id).toList(),
          where(rows, (r) {
            final s = segmentOf(r);
            return s != null && crosses(s, path);
          }),
          reason: 'crossing, $reason');
      expect(
          segments.overlapping(p2, q.sublist(0, 2)).column(id).toList(),
          where(rows, (r) {
            final s = segmentOf(r);
            return s != null && segmentInBox(s, l2, h2);
          }),
          reason: 'segments overlapping, $reason');
      double? toSegment(Row r) {
        final s = segmentOf(r);
        return s == null ? null : segmentGap(s, p2);
      }

      expect(segments.near(p2, radius).column(id).toList(),
          byDistance(rows, toSegment, reach: radius * radius),
          reason: 'segments near, $reason');
      expect(segments.nearest(p2, count).column(id).toList(),
          byDistance(rows, toSegment, count: count),
          reason: 'segments nearest, $reason');
    }
  });

  test('the tree keeps its shape through random adds, removes and loads', () {
    final random = Random(4);
    for (final (dims, points) in [(2, true), (3, false), (1, true)]) {
      final tree = RTree(dims, points: points);
      final live = <(int, int), List<double>>{};
      double value() => (random.nextInt(30) - 15).toDouble();
      for (var round = 0; round < 3000; round++) {
        final key = (random.nextInt(4), random.nextInt(300));
        switch (random.nextInt(10)) {
          case < 6:
            final a = [for (var k = 0; k < dims; k++) value()];
            final b = points ? a : [for (final v in a) v + random.nextInt(4)];
            live[key] = [...a, if (!points) ...b];
            tree.insert(key.$1, key.$2, Float64List.fromList(a),
                Float64List.fromList(b));
          case < 9:
            live.remove(key);
            tree.remove(key.$1, key.$2);
          case _ when round % 500 == 0:
            final keys = live.keys.toList();
            tree.load(
                [for (final k in keys) k.$1],
                [for (final k in keys) k.$2],
                Float64List.fromList([for (final k in keys) ...live[k]!]),
                List.filled(keys.length, 0));
        }
        if (round % 50 != 0) continue;
        tree.verify();
        final a = [for (var k = 0; k < dims; k++) value()];
        final b = [for (var k = 0; k < dims; k++) value()];
        final low = Float64List.fromList(
            [for (var k = 0; k < dims; k++) min(a[k], b[k])]);
        final high = Float64List.fromList(
            [for (var k = 0; k < dims; k++) max(a[k], b[k])]);
        List<double> lowOf(List<double> v) => v.sublist(0, dims);
        List<double> highOf(List<double> v) =>
            points ? v : v.sublist(dims, 2 * dims);
        final found = <(int, int)>{};
        tree.search(low, high, (s, r, coords, at, flag) => found.add((s, r)));
        expect(found, {
          for (final MapEntry(:key, :value) in live.entries)
            if (meets(lowOf(value), highOf(value), low, high)) key,
        });
        final count = random.nextInt(20);
        final gaps = [
          for (final v in live.values) boxGap(lowOf(v), highOf(v), a)
        ]..sort();
        final nearest =
            tree.nearest(Float64List.fromList(a), count, (coords, at, flag) {
          final v = coords.sublist(at, at + (points ? dims : 2 * dims));
          return boxGap(lowOf(v), highOf(v), a);
        }, (s, r) => true);
        // every entry as close as the last asked for, ties included
        final take = min(count, gaps.length);
        expect([for (final f in nearest) f.$3],
            take == 0 ? isEmpty : gaps.where((g) => g <= gaps[take - 1]));
      }
      expect(live.isEmpty, tree.isEmpty, reason: '$dims dimensions');
    }
  });

  test('nearest searches outward and finds far points too', () {
    final frame = DataFrame([id, x, y]);
    final grid = frame.gridIndex(x, y, cell: 1);
    final tree = frame.pointIndex([x, y]);
    for (final (n, px, py) in [(0, 0.5, 0.5), (1, 3.2, 0.1), (2, 900.0, 0.0)]) {
      frame.add((row) => row
        ..set(id, n)
        ..set(x, px)
        ..set(y, py));
    }
    for (final SpatialIndex index in [grid, tree]) {
      final nearest = switch (index) {
        GridIndex() => index.nearest,
        PointIndex() => index.nearest,
        _ => throw StateError('$index'),
      };
      expect(nearest([0, 0], 1).column(id).toList(), [0]);
      expect(nearest([3, 0], 2).column(id).toList(), [1, 0]);
      expect(nearest([1000, 0], 1).column(id).toList(), [2]);
      expect(nearest([0, 0], 10).column(id).toList(), [0, 1, 2]);
      expect(nearest([0, 0], 0).length, 0);
    }
    expect(grid.near([0, 0], 3.3).column(id).toList(), [0, 1]);
    expect(tree.near([0, 0], 3.3).column(id).toList(), [0, 1]);
    expect(tree.near([0, 0], -1).length, 0);
    // a view is a snapshot with every column
    expect(tree.within([0, 0], [1, 1]).rowAt(0), {'id': 0, 'x': 0.5, 'y': 0.5});
    expect(grid.within([1, 1], [0, 0]).column(id).toList(), [0]);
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
    final grid = stream.frame.gridIndex(x, y, cell: 2);
    final tree = stream.frame.pointIndex([x, y]);
    grid.within([0, 0], [0, 0]); // built before the rest arrives
    tree.within([0, 0], [0, 0]);
    while (at < bytes.length) {
      stream.add(Uint8List.sublistView(bytes, at, min(bytes.length, at += 97)));
    }
    final all = [for (var i = 30; i < 100; i++) i];
    expect(grid.within([0, 0], [9, 9]).column(id).toList(), all);
    expect(tree.within([0, 0], [9, 9]).column(id).toList(), all);
    expect(grid.nearest([0, 0], 1).column(id).toList(), [30]);
    expect(tree.nearest([0, 0], 1).column(id).toList(), [30]);
  });

  test('the same index comes back, and goes with its columns', () {
    final frame = DataFrame([id, x, y]);
    final grid = frame.gridIndex(x, y, cell: 2);
    expect(frame.gridIndex(x, y, cell: 2), same(grid));
    expect(frame.gridIndex(x, y, cell: 4), isNot(same(grid)));
    expect(() => frame.gridIndex(x, y, cell: 0), throwsArgumentError);
    expect(() => frame.gridIndex(x, y, cell: double.nan), throwsArgumentError);
    final tree = frame.pointIndex([x, y]);
    expect(frame.pointIndex([x, y]), same(tree));
    expect(frame.pointIndex([y, x]), isNot(same(tree)));
    final boxes = frame.boxIndex([x, y], [x, y]);
    expect(frame.boxIndex([x, y], [x, y]), same(boxes));
    final segments = frame.segmentIndex([x, y], [y, x]);
    expect(frame.segmentIndex([x, y], [y, x]), same(segments));
    expect(() => frame.pointIndex([]), throwsArgumentError);
    expect(() => frame.boxIndex([x, y], [x]), throwsArgumentError);
    expect(() => frame.segmentIndex([x], [x, y]), throwsArgumentError);
    expect(() => tree.within([0], [1, 1]), throwsArgumentError);
    expect(() => tree.nearest([0, 0], -1), throwsRangeError);
    // an expression works as a coordinate
    final shifted = frame.pointIndex([x + 10, y]);
    frame.add((row) => row
      ..set(id, 1)
      ..set(x, 0.0)
      ..set(y, 0.0));
    expect(shifted.within([9, -1], [11, 1]).length, 1);
    tree.drop();
    expect(frame.pointIndex([x, y]), isNot(same(tree)));
    frame.removeColumn(y);
    frame.add((row) => row
      ..set(id, 2)
      ..set(x, 1.0));
    expect(frame.length, 2);
  });
}
