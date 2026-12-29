import 'dart:convert';
import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

typedef Row = (int, double?, String);

void main() {
  final n = Column.ints('n');
  final x = Column.doubles('x').nullable;
  final name = Column.strings('name');

  // order-sensitive and not invertible, so it keeps its range tree
  final roster = Monoid<String, String, String>.of(
    identity: '',
    lift: (s) => s,
    combine: (a, b) => a.isEmpty || b.isEmpty ? a + b : '$a,$b',
    result: (s) => s,
  );

  Row randomRow(Random random) => (
        random.nextInt(1 << 20) - (1 << 19),
        random.nextInt(5) == 0 ? null : random.nextInt(1 << 16) / 4,
        'r${random.nextInt(20)}',
      );

  DataFrame frameOf(List<Row> rows, {int chunkSize = 8}) {
    final frame = DataFrame([n, x, name], chunkSize: chunkSize);
    for (final r in rows) {
      frame.add((row) => row
        ..set(n, r.$1)
        ..set(x, r.$2)
        ..set(name, r.$3));
    }
    return frame;
  }

  List<Row> rowsOf(DataFrame frame) => [
        for (var i = 0; i < frame.length; i++)
          (frame.get(n, i), frame.get(x, i), frame.get(name, i)),
      ];

  final aggs = <Agg<Object?>>[
    n.sum(),
    x.sum(),
    n.min(),
    n.max(),
    x.min(),
    x.max(),
    x.mean(),
    Agg.count(),
    x.count(),
    name.min(),
    name.max(),
    name.first(),
    roster.over(name),
    (x * 2).sum(),
    x.max() - x.min(),
  ];

  test('frozen ranges match the range trees of an unfrozen copy', () {
    final random = Random(21);
    for (final size in [0, 1, 31, 32, 33, 70, 200, 520]) {
      final frame = frameOf([for (var i = 0; i < size; i++) randomRow(random)]);
      // deletes and small chunks, so freezing has to pack
      for (var d = 0; d < size ~/ 5; d++) {
        frame.deleteRow(random.nextInt(frame.length));
      }
      final before = [for (final agg in aggs) frame.ranges(agg)];
      final rows = rowsOf(frame);
      frame.freeze();
      expect(rowsOf(frame), equals(rows), reason: 'freezing keeps every row');
      final oracle = frameOf(rows, chunkSize: 5);
      final after = [for (final agg in aggs) frame.ranges(agg)];
      final expected = [for (final agg in aggs) oracle.ranges(agg)];
      final length = rows.length;
      for (var first = 0; first < length; first++) {
        for (var last = first;
            last < length;
            last += 1 + random.nextInt(length > 40 ? 9 : 2)) {
          for (var a = 0; a < aggs.length; a++) {
            final want = expected[a].over(first, last);
            expect(after[a].over(first, last), equals(want),
                reason: '${aggs[a]} over $first..$last');
            expect(before[a].over(first, last), equals(want),
                reason: 'made before freezing: ${aggs[a]}');
          }
        }
      }
      for (var a = 0; a < aggs.length; a++) {
        expect(after[a].all, equals(expected[a].all));
        expect(after[a].buckets(3), equals(expected[a].buckets(3)));
      }
    }
  });

  test('a frozen min over only missing values is null', () {
    final frame = frameOf([(1, null, 'a'), (2, null, 'b'), (3, 4.0, 'c')])
      ..freeze();
    final lows = frame.ranges(x.min());
    expect(lows.over(0, 1), isNull);
    expect(lows.over(1, 2), equals(4.0));
  });

  test('frozen decimal sums stay accurate after huge values', () {
    final amount = Column.doubles('amount');
    final frame = DataFrame([amount], chunkSize: 4);
    for (final v in [1e16, 1.0, 1.0, 2.0, 3.0, -1e16, 0.5, 0.25, 1e300]) {
      frame.add((row) => row.set(amount, v));
    }
    frame.freeze();
    final totals = frame.ranges(amount.sum());
    expect(totals.over(1, 4), equals(7.0));
    expect(totals.over(2, 3), equals(3.0));
    expect(totals.over(0, 7), equals(7.75));
    expect(totals.over(6, 7), equals(0.75));
  });

  test('a frozen table refuses every change and still reads', () {
    final frame = frameOf([(1, 1.0, 'a'), (2, null, 'b'), (3, 3.0, 'c')]);
    final history = frame.history(limit: 10);
    frame.keepLast(100);
    frame.freeze();
    frame.freeze(); // twice is fine
    expect(frame.isFrozen, isTrue);
    expect(history.isClosed, isTrue);
    final refused = <String, void Function()>{
      'add': () => frame.add((row) => row
        ..set(n, 4)
        ..set(name, 'd')),
      'set': () => frame.set(n, 0, 9),
      'update': () => frame.update(0, (row) => row.set(n, 9)),
      'deleteRow': () => frame.deleteRow(0),
      'deleteWhere': () => frame.deleteWhere(n.gt(1)),
      'keepLast': () => frame.keepLast(1),
      'keepWithin': () =>
          frame.keepWithin(const Duration(days: 1), by: Column.dateTimes('t')),
      'history': () => frame.history(limit: 1),
      'addColumn': () => frame.addColumn(Column.ints('m'), n * 2),
      'removeColumn': () => frame.removeColumn(name),
    };
    for (final MapEntry(key: what, value: change) in refused.entries) {
      expect(change, throwsStateError, reason: what);
    }
    expect(frame.addCsv(Stream.value(utf8.encode('n,x,name\n5,1.0,e\n'))),
        throwsStateError);
    frame.compact(); // nothing to do
    expect(
        rowsOf(frame), equals([(1, 1.0, 'a'), (2, null, 'b'), (3, 3.0, 'c')]));
    expect(frame.sum(n), equals(6));
    expect(frame.filter(n.gt(1)).length, equals(2));
  });

  test('a copy of a frozen table edits freely and leaves it as it was', () {
    final frame = frameOf([for (var i = 0; i < 20; i++) (i, i / 2, 'r$i')])
      ..freeze();
    final copy = frame.copy();
    expect(copy.isFrozen, isFalse);
    expect(copy.sum(n), equals(190));
    copy.set(n, 0, 100);
    copy.deleteRow(19);
    copy.add((row) => row
      ..set(n, 1)
      ..set(name, 'new'));
    expect(copy.sum(n), equals(190 + 100 - 19 + 1));
    expect(frame.sum(n), equals(190));
    expect(frame.get(n, 0), equals(0));
    expect(frame.length, equals(20));
    expect(frame.ranges(n.sum()).over(0, 19), equals(190));
  });
}
