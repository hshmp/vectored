import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

typedef Row = (int, double?, String);

void main() {
  final n = Column.ints('n');
  final x = Column.doubles('x').nullable;
  final name = Column.strings('name');

  // order-sensitive and not invertible
  final roster = Monoid<String, String, String>.of(
    identity: '',
    lift: (s) => s,
    combine: (a, b) => a.isEmpty || b.isEmpty ? a + b : '$a,$b',
    result: (s) => s,
  );

  DataFrame frameOf(List<Row> rows) => DataFrame.of([
        n.of([for (final r in rows) r.$1]),
        x.of([for (final r in rows) r.$2]),
        name.of([for (final r in rows) r.$3]),
      ], tracked: []);

  test('any range matches computing it over just those rows', () {
    final random = Random(12);
    Row randomRow() => (
          random.nextInt(100) - 50,
          random.nextInt(5) == 0 ? null : random.nextInt(40) / 4,
          'r${random.nextInt(20)}',
        );
    for (var trial = 0; trial < 10; trial++) {
      final rows = [for (var i = 0; i < 30; i++) randomRow()];
      final frame = DataFrame([n, x, name], chunkSize: 8);
      for (final r in rows) {
        frame.add((row) => row
          ..set(n, r.$1)
          ..set(x, r.$2)
          ..set(name, r.$3));
      }
      final aggs = <Agg<Object?>>[
        n.sum(),
        x.sum(),
        x.min(),
        x.max(),
        x.mean(),
        Agg.count(),
        x.count(),
        name.first(),
        name.max(),
        roster.over(name),
        (x * 2).sum(),
        x.max() - x.min(),
      ];
      final ranges = [for (final agg in aggs) frame.ranges(agg)];

      void check() {
        expect(frame.length, equals(rows.length));
        for (var probe = 0; probe < 12 && rows.isNotEmpty; probe++) {
          final first = random.nextInt(rows.length);
          final last = first + random.nextInt(rows.length - first);
          final slice = frameOf(rows.sublist(first, last + 1));
          for (var a = 0; a < aggs.length; a++) {
            expect(ranges[a].over(first, last), equals(slice.compute(aggs[a])),
                reason: '${aggs[a]} over $first..$last');
          }
        }
        final whole = frameOf(rows);
        for (var a = 0; a < aggs.length; a++) {
          expect(ranges[a].all, equals(whole.compute(aggs[a])));
        }
      }

      // cold reads, then edits once every tree is warm
      check();
      for (var step = 0; step < 120; step++) {
        final roll = random.nextInt(8);
        if (rows.isEmpty || roll < 3) {
          final r = randomRow();
          frame.add((row) => row
            ..set(n, r.$1)
            ..set(x, r.$2)
            ..set(name, r.$3));
          rows.add(r);
        } else if (roll < 5) {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        } else if (roll == 5 && step % 15 == 0) {
          frame.compact();
        } else {
          final at = random.nextInt(rows.length);
          final r = randomRow();
          frame.update(
              at,
              (row) => row
                ..set(x, r.$2)
                ..set(name, r.$3));
          rows[at] = (rows[at].$1, r.$2, r.$3);
        }
        if (step % 8 == 0) check();
      }
      check();
    }
  });

  test('buckets split the rows evenly, in order', () {
    final level = Column.ints('level');
    final readings = DataFrame.of([
      level.of([for (var i = 0; i < 10; i++) i])
    ], chunkSize: 3);
    final peaks = readings.ranges(level.max());
    expect(peaks.buckets(3), equals([2, 5, 9]));
    expect(peaks.buckets(20), hasLength(10), reason: 'one row per bucket');
    expect(peaks.buckets(0), isEmpty);
    expect(readings.ranges(Agg.count()).buckets(4), equals([2, 3, 2, 3]));
  });

  test('bad ranges throw, empty ranges are empty, closing stops updates', () {
    final frame = DataFrame.of([
      n.of([1, 2, 3]),
      x.of([1.0, null, 3.0]),
      name.of(['a', 'b', 'c']),
    ]);
    final totals = frame.ranges(n.sum());
    expect(totals.over(1, 0), equals(0));
    expect(() => totals.over(0, 3), throwsRangeError);
    expect(() => totals.over(-1, 1), throwsRangeError);
    expect(
        () => frame.ranges(Column.ints('missing').sum()), throwsArgumentError);
    totals.close();
    expect(() => totals.all, throwsStateError);
    frame.deleteRow(0);
    expect(frame.sum(n), equals(5));
  });
}
