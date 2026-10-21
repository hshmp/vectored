import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  // joining text is order-sensitive, so any out-of-order combine shows
  MirrorSegmentTree<String> joined(Iterable<String> leaves) =>
      MirrorSegmentTree<String>(
          identity: '', combine: (a, b) => a + b, leaves: leaves);

  test('every inclusive range matches a plain fold, at every size', () {
    final random = Random(4);
    for (var size = 0; size <= 37; size++) {
      final leaves = [for (var i = 0; i < size; i++) 'abcdefghij'[i % 10]];
      final tree = joined(leaves);
      for (var step = 0; step < 60 && size > 0; step++) {
        if (random.nextBool()) {
          final at = random.nextInt(size);
          leaves[at] = String.fromCharCode(65 + random.nextInt(26));
          tree[at] = leaves[at];
        }
        final first = random.nextInt(size);
        final last = first + random.nextInt(size - first);
        expect(tree.query(first, last),
            equals(leaves.sublist(first, last + 1).join()));
        expect(tree.total, equals(leaves.join()));
      }
      // every single range once
      for (var first = 0; first < size; first++) {
        for (var last = first; last < size; last++) {
          expect(tree.query(first, last),
              equals(leaves.sublist(first, last + 1).join()));
        }
      }
    }
  });

  test('appends grow the tree and keep answers in order', () {
    final tree = joined([]);
    final leaves = <String>[];
    expect(tree.total, equals(''));
    for (var i = 0; i < 100; i++) {
      final leaf = '${i % 10}';
      tree.add(leaf);
      leaves.add(leaf);
      expect(tree.total, equals(leaves.join()));
      expect(
          tree.query(i ~/ 2, i), equals(leaves.sublist(i ~/ 2, i + 1).join()));
    }
    expect(tree.length, equals(100));
    expect(tree[42], equals('2'));
  });

  test('commutative trees read the total from the root', () {
    final peaks = MirrorSegmentTree<int>(
      identity: -1 << 62,
      combine: (a, b) => a > b ? a : b,
      commutative: true,
      leaves: [4, 9, 2, 7],
    );
    expect(peaks.query(1, 2), equals(9));
    peaks[1] = 0;
    expect(peaks.query(0, 3), equals(7));
    expect(peaks.total, equals(7));
    expect(peaks.query(2, 1), equals(-1 << 62), reason: 'empty range');
    expect(() => peaks.query(0, 4), throwsRangeError);
    expect(() => peaks.query(-1, 2), throwsRangeError);
  });
}
