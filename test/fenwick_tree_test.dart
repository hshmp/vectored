import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  FenwickTree<int> sums(Iterable<int> leaves) => FenwickTree<int>(
      identity: 0,
      combine: (a, b) => a + b,
      inverse: (a) => -a,
      leaves: leaves);

  int sumOf(List<int> leaves, int first, int last) =>
      leaves.sublist(first, last + 1).fold(0, (a, b) => a + b);

  test('every inclusive range matches a plain sum, at every size', () {
    final random = Random(7);
    for (var size = 0; size <= 40; size++) {
      final leaves = [for (var i = 0; i < size; i++) random.nextInt(201) - 100];
      final tree = sums(leaves);
      expect(tree.length, equals(size));
      for (var step = 0; step < 80 && size > 0; step++) {
        if (random.nextBool()) {
          final at = random.nextInt(size);
          leaves[at] = random.nextInt(201) - 100;
          tree[at] = leaves[at];
        }
        final first = random.nextInt(size);
        final last = first + random.nextInt(size - first);
        expect(tree.query(first, last), equals(sumOf(leaves, first, last)));
        expect(tree.total, equals(sumOf(leaves, 0, size - 1)));
      }
      for (var first = 0; first < size; first++) {
        expect(tree[first], equals(leaves[first]));
        for (var last = first; last < size; last++) {
          expect(tree.query(first, last), equals(sumOf(leaves, first, last)));
        }
      }
    }
  });

  test('appends build the same tree as building from all the leaves', () {
    final random = Random(3);
    final tree = sums([]);
    final leaves = <int>[];
    expect(tree.total, equals(0));
    for (var i = 0; i < 130; i++) {
      final leaf = random.nextInt(1000);
      tree.add(leaf);
      leaves.add(leaf);
      if (i % 5 == 0) {
        final at = random.nextInt(leaves.length);
        leaves[at] = random.nextInt(1000);
        tree[at] = leaves[at];
      }
      expect(tree.total, equals(sumOf(leaves, 0, i)));
      for (var first = 0; first <= i; first += 7) {
        expect(tree.query(first, i), equals(sumOf(leaves, first, i)));
      }
    }
    final built = sums(leaves);
    for (var first = 0; first < leaves.length; first += 3) {
      for (var last = first; last < leaves.length; last += 5) {
        expect(tree.query(first, last), equals(built.query(first, last)));
      }
    }
  });

  test('any commutative group works, here XOR', () {
    final random = Random(9);
    final leaves = [for (var i = 0; i < 50; i++) random.nextInt(1 << 30)];
    final tree = FenwickTree<int>(
        identity: 0,
        combine: (a, b) => a ^ b,
        inverse: (a) => a,
        leaves: leaves);
    for (var first = 0; first < 50; first++) {
      for (var last = first; last < 50; last++) {
        expect(tree.query(first, last),
            equals(leaves.sublist(first, last + 1).reduce((a, b) => a ^ b)));
      }
    }
  });

  test('empty ranges and bad bounds', () {
    final tree = sums([4, 9, 2, 7]);
    expect(tree.query(1, 2), equals(11));
    tree[1] = 0;
    expect(tree.query(0, 3), equals(13));
    expect(tree.query(2, 1), equals(0), reason: 'empty range');
    expect(() => tree.query(0, 4), throwsRangeError);
    expect(() => tree.query(-1, 2), throwsRangeError);
    expect(() => tree[4], throwsRangeError);
    expect(() => tree[4] = 1, throwsRangeError);
  });

  test('a decimal sum keeps tiny ranges after huge ones', () {
    const decimal = Monoids.decimalSum;
    final values = [1e16, 1.0, 3.0, -1e16, 0.5, 1e300, 2.0, -1e300, 0.25];
    final tree = FenwickTree<DecimalTotal>(
        identity: decimal.identity,
        combine: decimal.combine,
        inverse: decimal.inverse,
        leaves: [for (final v in values) decimal.lift(v)]);
    expect(decimal.result(tree.query(1, 1)), equals(1.0));
    expect(decimal.result(tree.query(1, 2)), equals(4.0));
    expect(decimal.result(tree.query(4, 4)), equals(0.5));
    expect(decimal.result(tree.query(6, 6)), equals(2.0));
    expect(decimal.result(tree.query(8, 8)), equals(0.25));
    tree[0] = decimal.lift(5.0);
    expect(decimal.result(tree.query(1, 2)), equals(4.0));
    expect(decimal.result(tree[0]), equals(5.0));
  });

  test('plain decimal addition loses tiny ranges, as documented', () {
    final tree = FenwickTree<double>(
        identity: 0,
        combine: (a, b) => a + b,
        inverse: (a) => -a,
        leaves: [1e16, 1.0]);
    // node 2 holds both leaves, and 1e16 + 1 rounds to 1e16
    expect(tree.query(1, 1), equals(0.0));
  });

  test('ranges of decimals stay accurate after huge values', () {
    final amount = Column.doubles('amount');
    final frame = DataFrame([amount], chunkSize: 2);
    for (final v in [1e16, 1.0, 1.0, 2.0, 3.0, -1e16, 0.5, 0.25]) {
      frame.add((row) => row.set(amount, v));
    }
    final totals = frame.ranges(amount.sum());
    expect(totals.over(1, 4), equals(7.0));
    expect(totals.over(2, 3), equals(3.0));
    expect(totals.over(0, 7), equals(7.75));
    frame.set(amount, 0, 2e16);
    expect(totals.over(1, 4), equals(7.0));
    expect(totals.all, equals(1e16 + 7.75));
  });
}
