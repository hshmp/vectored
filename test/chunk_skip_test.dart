import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final n = Column.ints('n').nullable;
  final x = Column.doubles('x');
  final label = Column.strings('label');

  test('filters skipping chunks by tracked ranges match full scans', () {
    final random = Random(13);
    // values grow with the row, so whole chunks fall outside a range
    List<int?> ns(int rows, int base) => [
          for (var i = 0; i < rows; i++)
            random.nextInt(9) == 0 ? null : base + i + random.nextInt(50)
        ];
    final rows = 5000;
    final values = ns(rows, 0);
    final xs = [for (var i = 0; i < rows; i++) i / 2 - random.nextInt(20)];
    final labels = [for (var i = 0; i < rows; i++) 'r${i % 7}'];
    final tracked = DataFrame.of([n.of(values), x.of(xs), label.of(labels)],
        chunkSize: 128);
    final plain = DataFrame.of([n.of(values), x.of(xs), label.of(labels)],
        chunkSize: 128, tracked: const []);
    // warm the ranges
    tracked.min(n);
    tracked.max(x);

    final conditions = <Condition>[
      n.gt(4000),
      n.gte(4000),
      n.lt(100),
      n.lte(100),
      n.between(1000, 1100),
      n.gt(1 << 40),
      x.gt(2000.5) | n.lt(10),
      (n.gt(3000) & x.lt(1600)) | label.eq('r3') & n.lt(500),
      ~n.gt(4500),
    ];
    void check(String reason) {
      for (final condition in conditions) {
        expect(tracked.filter(condition).values(n),
            equals(plain.filter(condition).values(n)),
            reason: '$reason: $condition');
      }
    }

    check('as made');
    for (var step = 0; step < 300; step++) {
      final at = random.nextInt(tracked.length);
      switch (random.nextInt(3)) {
        case 0:
          final value = random.nextInt(9000) - 1000;
          tracked.set(n, at, value);
          plain.set(n, at, value);
        case 1:
          tracked.deleteRow(at);
          plain.deleteRow(at);
        default:
          final value = random.nextInt(9000);
          tracked.add((row) => row
            ..set(n, value)
            ..set(x, value / 2)
            ..set(label, 'new'));
          plain.add((row) => row
            ..set(n, value)
            ..set(x, value / 2)
            ..set(label, 'new'));
      }
      if (step % 50 == 0) check('after $step edits');
    }
    tracked.compact();
    plain.compact();
    tracked.min(n);
    check('after compacting');
  });
}
