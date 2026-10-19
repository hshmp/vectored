import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final x = Column.doubles('x').nullable;
  final n = Column.ints('n');

  test('totals are right whenever they are first read', () {
    final random = Random(11);
    for (var trial = 0; trial < 20; trial++) {
      final frame = DataFrame([x, n], chunkSize: 8);
      final rows = <(double?, int)>[];
      // the first read lands at a random point among the edits
      final firstRead = random.nextInt(200);
      for (var step = 0; step < 200; step++) {
        if (rows.isEmpty || random.nextInt(3) > 0) {
          final row = (
            random.nextInt(4) == 0 ? null : random.nextInt(50) / 2,
            random.nextInt(100) - 50
          );
          frame.add((r) => r
            ..set(x, row.$1)
            ..set(n, row.$2));
          rows.add(row);
        } else {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        }
        if (step % 61 == 60) frame.compact();
        if (step < firstRead) continue;
        final xs = rows.map((r) => r.$1).whereType<double>().toList();
        final ns = rows.map((r) => r.$2).toList();
        expect(frame.sum(x), equals(xs.fold<double>(0, (a, b) => a + b)));
        expect(frame.count(x), equals(xs.length));
        expect(frame.min(n), equals(ns.isEmpty ? null : ns.reduce(min)));
        expect(frame.max(x), equals(xs.isEmpty ? null : xs.reduce(max)));
      }
    }
  });

  test('copies, filters and stacks read correct totals warm or cold', () {
    DataFrame build() => DataFrame.of([
          x.of([1.0, null, 3.0, 4.0]),
          n.of([5, 6, 7, 8]),
        ], chunkSize: 2);
    final cold = build();
    final warm = build()..sum(x);
    for (final frame in [cold, warm]) {
      frame.deleteRow(0);
      expect(frame.sort([n.desc]).sum(n), equals(21));
      expect(frame.filter(n.gt(6)).max(x), equals(4.0));
      expect(frame.concat(cold).sum(n), equals(21 + cold.sum(n)));
      expect(
          frame.concat(warm).min(n), equals(min(frame.min(n)!, warm.min(n)!)));
    }
    // warm totals keep following edits
    warm.add((r) => r
      ..set(x, 10.0)
      ..set(n, 1));
    expect(warm.sum(x), equals(17.0));
    expect(warm.min(n), equals(1));
    expect(warm.isTracked(x), isTrue);
    expect(cold.isTracked(x), isTrue, reason: 'tracked, just not yet counted');
  });
}
