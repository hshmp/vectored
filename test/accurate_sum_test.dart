import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

// Plain adding drops each 1.0 hidden between 1e16 and -1e16: 1e16 + 1.0
// rounds back to 1e16. Accurate sums keep what rounding dropped, so the
// ones survive however the values are split, edited or grouped.

/// [ones] ones, each wrapped between a 1e16 and a -1e16.
List<double> hiddenOnes(int ones) => [
      for (var i = 0; i < ones; i++) ...[1e16, 1.0, -1e16]
    ];

void main() {
  final x = Column.doubles('x');
  final key = Column.ints('key');

  test('plain adding really does lose these values', () {
    expect(hiddenOnes(5).fold(0.0, (a, b) => a + b), isNot(5.0));
  });

  test('series and tensors sum accurately', () {
    final values = hiddenOnes(400);
    expect(Series.fromDoubles('x', values).sum(), equals(400.0));
    expect(DoubleTensor.fromList(values).sum(), equals(400.0));
    expect(DoubleTensor.fromList(values).mean(), equals(400.0 / values.length));
  });

  test('table sums stay accurate across chunks, edits and deletes', () {
    final frame = DataFrame.of([x.of(hiddenOnes(1000))], chunkSize: 7);
    expect(frame.sum(x), equals(1000.0));
    expect(frame.mean(x), equals(1000.0 / 3000));

    // tracked: deletes and edits update the running total in place
    final tracked =
        DataFrame.of([x.of(hiddenOnes(1000))], chunkSize: 7, tracked: [x]);
    expect(tracked.sum(x), equals(1000.0));
    tracked.deleteRow(1); // the first hidden one
    expect(tracked.sum(x), equals(999.0));
    tracked.set(x, 3, 3.0); // the second hidden one, now 3
    expect(tracked.sum(x), equals(1001.0));
    expect(tracked.view(x.lt(1e17)).sum(x), equals(1001.0));
  });

  test('first sums of chunks with deleted rows are exact', () {
    final whole = Column.longs('whole');
    final frame = DataFrame.of([
      whole.of([for (var i = 0; i < 3000; i++) i]),
      x.of(hiddenOnes(1000)),
    ], chunkSize: 7);
    frame.deleteRow(1); // the first hidden one, and whole 1
    frame.deleteRow(3); // the second hidden one, and whole 4
    expect(frame.sum(x), equals(998.0));
    expect(frame.sum(whole), equals(2999 * 3000 ~/ 2 - 1 - 4));
  });

  test('group sums and means stay accurate, one-off and live', () {
    final rows = hiddenOnes(600);
    final frame = DataFrame.of([
      key.of([for (var i = 0; i < rows.length; i++) (i ~/ 3) % 3]),
      x.of(rows),
    ], chunkSize: 16);
    final total = x.sum();
    final average = x.mean();
    final grouped = frame.groupBy([key]).agg([total, average]);
    expect(grouped.values(total.column), equals([200.0, 200.0, 200.0]));
    expect(grouped.values(average.column),
        equals([200 / 600, 200 / 600, 200 / 600]));

    final live = frame.groupBy([key]).live([total]);
    expect(live.toFrame().values(total.column), equals([200.0, 200.0, 200.0]));
    frame.deleteRow(1); // a hidden one of group 0
    frame.set(x, 3, 5.0); // a hidden one of group 1, now 5
    expect(live.toFrame().values(total.column), equals([199.0, 204.0, 200.0]));
  });

  test('range totals sum accurately inside and across chunks', () {
    final frame = DataFrame.of([x.of(hiddenOnes(500))], chunkSize: 5);
    final ranges = frame.ranges(x.sum());
    expect(ranges.over(0, 1499), equals(500.0));
    expect(ranges.over(3, 1199), equals(399.0));
    expect(ranges.over(0, 3), equals(1.0 + 1e16));
  });

  test('the order values are added in no longer shows in the total', () {
    final random = Random(3);
    final values = [
      for (var i = 0; i < 20000; i++)
        (random.nextDouble() - 0.5) * pow(10, random.nextInt(12)),
    ];
    final expected = Series.fromDoubles('x', values).sum();
    for (var round = 0; round < 5; round++) {
      values.shuffle(random);
      expect(Series.fromDoubles('x', values).sum(), equals(expected));
      final frame = DataFrame.of([x.of(values)], chunkSize: 37 + round);
      expect(frame.sum(x), equals(expected));
    }
  });

  test('sums keep their laws, whole and decimal', () {
    Monoids.verify(Monoids.wholeSum, [0, 1, -7, 1 << 40]);
    Monoids.verify(Monoids.decimalSum, [0.1, 0.2, 1e16, -1e16, 2.5],
        equals: (a, b) =>
            Monoids.decimalSum.result(a) == Monoids.decimalSum.result(b));
    final sum = Monoids.decimalSum;
    final total =
        [1e16, 1.0, -1e16].map(sum.lift).fold(sum.identity, sum.combine);
    expect(sum.result(total), equals(1.0));
  });

  test('plain sums become whole or decimal sums on a column', () {
    final whole = Column.ints('whole');
    final frame = DataFrame.of([
      whole.of([1, 2, 3]),
      x.of([1e16, 1.0, -1e16]),
    ]);
    expect(frame.compute(Monoids.sum.over(whole)), equals(6));
    expect(frame.compute(Monoids.sum.over(x)), equals(1.0));
    expect(frame.compute(x.variance()), isNotNull);
    frame.track(Monoids.sum.over(x));
    expect(frame.isTracked(Monoids.sum.over(x)), isTrue);
    expect(frame.isTracked(Monoids.decimalSum.over(x)), isTrue);
  });
}
