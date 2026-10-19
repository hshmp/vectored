import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

/// Counts how many values each instrumented monoid has lifted, so tests can
/// see exactly how much work an edit or a read caused.
final lifts = <String, int>{};

CommGroup<num, num, num> countingSum(String name) => CommGroup.of(
      identity: 0,
      lift: (x) {
        lifts[name] = (lifts[name] ?? 0) + 1;
        return x;
      },
      combine: (a, b) => a + b,
      inverse: (a) => -a,
      result: (s) => s,
    );

CommMonoid<num, num?, num?> countingMax(String name) => CommMonoid.of(
      identity: null,
      lift: (x) {
        lifts[name] = (lifts[name] ?? 0) + 1;
        return x;
      },
      combine: (a, b) => a == null ? b : (b == null || a >= b ? a : b),
      result: (s) => s,
    );

double? referenceVariance(List<num> values) {
  if (values.length < 2) return null;
  final mean = values.fold<num>(0, (a, b) => a + b) / values.length;
  return values.fold<num>(0, (a, v) => a + (v - mean) * (v - mean)) /
      (values.length - 1);
}

void main() {
  final x = Column.doubles('x').nullable;
  final g = Column.strings('g');

  setUp(lifts.clear);

  test('built-in derived aggregations match a reference', () {
    final values = [2.0, 4.0, null, 4.0, 5.0, 7.0, 9.0];
    final frame = DataFrame.of([x.of(values)], tracked: []);
    final present = values.whereType<double>().toList();
    expect(frame.compute(Derived.mean.over(x)), equals(31 / 6));
    expect(frame.compute(Derived.variance.over(x)),
        closeTo(referenceVariance(present)!, 1e-12));
    expect(frame.compute(Derived.standardDeviation.over(x)),
        closeTo(sqrt(referenceVariance(present)!), 1e-12));

    final single = DataFrame.of([
      x.of([3.0])
    ]);
    expect(single.compute(Derived.variance.over(x)), isNull);
    expect(DataFrame([x]).compute(Derived.mean.over(x)), isNull);
  });

  test('parts are shared, and default totals already cover the mean', () {
    final frame = DataFrame.of([
      x.of([1.0, 2.0])
    ]);
    expect(frame.isTracked(Derived.mean.over(x)), isTrue);
    expect(frame.isTracked(Derived.variance.over(x)), isFalse);

    frame.track(Derived.variance.over(x));
    // standard deviation needs nothing new
    expect(frame.isTracked(Derived.standardDeviation.over(x)), isTrue);
    expect(frame.isTracked(Monoids.sumOfSquares.over(x)), isTrue);

    // untracking a shared part stops it for everyone
    frame.untrack(Monoids.sumOfSquares.over(x));
    expect(frame.isTracked(Derived.standardDeviation.over(x)), isFalse);
    expect(frame.isTracked(Derived.mean.over(x)), isTrue);
    expect(frame.compute(Derived.variance.over(x)), equals(0.5));
  });

  test('mixed tiers: each part costs only its own tier, reads never scan', () {
    const rows = 5000;
    const chunkSize = 64;
    final sum = countingSum('sum');
    final max = countingMax('max');
    final both = Derived<num, (num, num?)>(
        [sum, max], (r) => (r[0] as num, r[1] as num?));
    final frame = DataFrame.of(
        [
          x.of([for (var i = 0; i < rows; i++) (i % 97).toDouble()])
        ],
        chunkSize: chunkSize,
        tracked: []);
    frame.track(both.over(x));
    expect(lifts, isEmpty, reason: 'tracking is lazy: nothing counted yet');

    // the first read counts the rows once
    expect(frame.compute(both.over(x)), equals((frame.sum(x), 96.0)));
    expect(lifts['sum'], equals(rows));
    expect(lifts['max'], equals(rows));

    lifts.clear();
    expect(frame.compute(both.over(x)), equals((frame.sum(x), 96.0)));
    expect(lifts, isEmpty, reason: 'a warm read lifts nothing');

    frame.deleteRow(rows ~/ 2);
    // the group part undoes one value; the other refolds one chunk only
    expect(lifts['sum'], equals(1));
    expect(lifts['max'], lessThan(chunkSize));

    lifts.clear();
    frame.compute(both.over(x));
    expect(lifts, isEmpty, reason: 'mixing tiers never forces a rescan');

    // only a part that isn't tracked is scanned
    final untracked = countingSum('untracked');
    final partly = Derived<num, num>(
        [sum, untracked], (r) => (r[0] as num) + (r[1] as num));
    lifts.clear();
    frame.compute(partly.over(x));
    expect(lifts['sum'], isNull);
    expect(lifts['untracked'], equals(rows - 1));
  });

  test('groupBy and live groupBy compute derived aggregations per group', () {
    final random = Random(6);
    final frame = DataFrame([g, x], chunkSize: 16);
    final rows = <(String, double?)>[];
    void addRow() {
      final row = (
        'g${random.nextInt(4)}',
        random.nextInt(5) == 0 ? null : random.nextInt(20) * 0.5
      );
      frame.add((r) => r
        ..set(g, row.$1)
        ..set(x, row.$2));
      rows.add(row);
    }

    for (var i = 0; i < 100; i++) {
      addRow();
    }
    final spread =
        Derived.standardDeviation.over(x, into: Column.doubles('sd').nullable);
    final average = Derived.mean.over(x, into: Column.doubles('avg').nullable);
    final live = frame.groupBy([g]).live([spread, average]);

    for (var step = 0; step < 300; step++) {
      if (random.nextBool()) {
        addRow();
      } else {
        final at = random.nextInt(rows.length);
        frame.deleteRow(at);
        rows.removeAt(at);
      }
      if (step % 50 != 0) continue;
      for (final result in [
        frame.groupBy([g]).agg([spread, average]),
        live.toFrame(),
      ]) {
        for (var i = 0; i < result.length; i++) {
          final key = result.get(g, i);
          final values = [
            for (final row in rows)
              if (row.$1 == key && row.$2 != null) row.$2!,
          ];
          final variance = referenceVariance(values);
          final sd = result.get(spread.column, i);
          if (variance == null) {
            expect(sd, isNull);
          } else {
            expect(sd, closeTo(sqrt(variance), 1e-9));
          }
          final avg = result.get(average.column, i);
          if (values.isEmpty) {
            expect(avg, isNull);
          } else {
            expect(avg,
                closeTo(values.reduce((a, b) => a + b) / values.length, 1e-9));
          }
        }
      }
    }
  });

  test('a derived aggregation needs at least one part', () {
    expect(() => Derived<num, int>([], (_) => 0), throwsArgumentError);
  });
}
