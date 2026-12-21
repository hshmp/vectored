import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  group('Vector', () {
    final a = Vector([1, 2, 3]);
    final b = Vector([4, 5, 6]);

    test('adds, subtracts, scales and divides number by number', () {
      expect(a + b, Vector([5, 7, 9]));
      expect(b - a, Vector([3, 3, 3]));
      expect(-a, Vector([-1, -2, -3]));
      expect(a * 2, Vector([2, 4, 6]));
      expect(Vector([1, 2]) / 3, Vector([1 / 3, 2 / 3]));
      expect(a.dimensions, 3);
      expect(a[1], 2.0);
      expect(a.toList(), [1.0, 2.0, 3.0]);
    });

    test('dot product, length, projection, unit and distance', () {
      expect(a.dot(b), 32.0);
      expect(Vector([3, 4]).length, 5.0);
      expect(Vector([3, 4]).squaredLength, 25.0);
      expect(Vector([2, 3]).projectOnto(Vector([1, 0])), Vector([2, 0]));
      expect(Vector([2, 2]).projectOnto(Vector([0, 5])), Vector([0, 2]));
      expect(Vector([1, 1]).projectOnto(Vector([1, -1])), Vector([0, 0]));
      expect(() => a.projectOnto(Vector.zero(3)), throwsStateError);
      expect(Vector([3, 4]).unit, Vector([0.6, 0.8]));
      expect(Vector([0, 0]).distanceTo(Vector([3, 4])), 5.0);
      expect(() => Vector.zero(2).unit, throwsStateError);
    });

    test('mismatched lengths throw; equal vectors are equal', () {
      expect(() => a + Vector([1]), throwsArgumentError);
      expect(() => a.dot(Vector([1, 2])), throwsArgumentError);
      expect(Vector.filled(2, 7), Vector([7, 7]));
      expect(Vector.filled(2, 7).hashCode, Vector([7, 7]).hashCode);
      expect(Vector.zero(3) == Vector.zero(2), isFalse);
      expect('${Vector([1, 2])}', 'Vector([1.0, 2.0])');
    });

    test('a vector never changes', () {
      final list = [1.0, 2.0];
      final v = Vector(list);
      list[0] = 9;
      expect(v[0], 1.0);
      final out = v.toList()..[0] = 9;
      expect(out[0], 9.0);
      expect(v[0], 1.0);
    });
  });

  group('RunningTop and RunningBottom', () {
    test('match sorting the whole stream', () {
      final random = Random(2);
      for (final count in [0, 1, 5, 100]) {
        final top = RunningTop<int>(count);
        final bottom = RunningBottom<int>(count);
        final seen = <int>[];
        for (var i = 0; i < 3000; i++) {
          final value = random.nextInt(i.isEven ? 50 : 100000);
          seen.add(value);
          top.add(value);
          bottom.add(value);
          if (i % 250 == 0 || i == 2999) {
            final sorted = [...seen]..sort();
            expect(top.values, sorted.reversed.take(count).toList());
            expect(bottom.values, sorted.take(count).toList());
            expect(top.length, min(count, seen.length));
          }
        }
      }
    });

    test('keep whole records by a field, earlier ties staying', () {
      final worst =
          RunningTop<(String, int)>(2, compare: (a, b) => a.$2.compareTo(b.$2));
      worst.addAll([('a', 5), ('b', 9), ('c', 9), ('d', 1), ('e', 7)]);
      expect(worst.values, [('b', 9), ('c', 9)]);
      expect(worst.threshold, ('c', 9));
      expect(worst.add(('f', 9)), isFalse);
      expect(worst.add(('g', 10)), isTrue);
      expect(worst.values, [('g', 10), ('b', 9)]);
    });

    test('threshold, clear and bad counts', () {
      final top = RunningTop<double>(2);
      expect(top.threshold, isNull);
      top.add(1.5);
      expect(top.threshold, isNull);
      top.add(0.5);
      expect(top.threshold, 0.5);
      top.clear();
      expect(top.isEmpty, isTrue);
      expect(() => RunningTop<int>(-1), throwsRangeError);
    });
  });
}
