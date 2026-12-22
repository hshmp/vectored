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
      expect(Vector([1, 0]).proj(Vector([2, 3])), Vector([2, 0]));
      expect(Vector([0, 5]).proj(Vector([2, 2])), Vector([0, 2]));
      expect(Vector([1, -1]).proj(Vector([1, 1])), Vector([0, 0]));
      expect(() => Vector.zero(3).proj(a), throwsStateError);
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
      // signed zeros are equal numbers, so equal vectors and the same key
      expect(Vector([0, 1]), Vector([-0.0, 1]));
      expect(
          {
            Vector([0, 1])
          }.contains(Vector([-0.0, 1])),
          isTrue);
      expect(Vector([1, 2]) == Vector([1, 2.5]), isFalse);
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

  group('Vector lanes', () {
    test('match plain arithmetic at every length', () {
      final random = Random(8);
      for (var n = 0; n < 40; n++) {
        final xs = [for (var i = 0; i < n; i++) random.nextDouble() * 10 - 5];
        final ys = [for (var i = 0; i < n; i++) random.nextDouble() * 10 - 5];
        final a = Vector(xs), b = Vector(ys);
        expect((a + b).toList(), [for (var i = 0; i < n; i++) xs[i] + ys[i]]);
        expect((a - b).toList(), [for (var i = 0; i < n; i++) xs[i] - ys[i]]);
        expect((a * 3).toList(), [for (var i = 0; i < n; i++) xs[i] * 3]);
        expect((a / 7).toList(), [for (var i = 0; i < n; i++) xs[i] / 7]);
        expect((-a).toList(), [for (var i = 0; i < n; i++) -xs[i]]);
        var dot = 0.0;
        for (var i = 0; i < n; i++) {
          dot += xs[i] * ys[i];
        }
        expect(a.dot(b), closeTo(dot, 1e-9));
        expect(a.dimensions, n);
      }
    });

    test('the padding of an odd length never leaks', () {
      // 0 × ∞ and 0 / 0 are NaN: in the padding they would make every
      // length NaN instead of infinite
      final odd = Vector([1, 2, 3]);
      expect((odd * double.infinity).length, double.infinity);
      expect((odd / 0).length, double.infinity);
      expect((odd * double.infinity).toList(), everyElement(double.infinity));
      expect((odd * double.nan).dimensions, 3);
      expect(odd / 0 == odd / 0, isTrue);
    });
  });

  group('vectors from tables', () {
    final x = Column.doubles('x');
    final y = Column.doubles('y');
    final weight = Column.ints('weight').nullable;

    test('a column, a row and every row as vectors', () {
      final frame = DataFrame.of([
        x.of([1, 2, 3]),
        y.of([4, 5, 6]),
        weight.of([1, null, 3]),
      ]);
      expect(frame.vector(x), Vector([1, 2, 3]));
      expect(frame.vector(x * 2).dot(frame.vector(y)), 64.0);
      expect(frame.rowVector([x, y], 1), Vector([2, 5]));
      expect(frame.rowVectors([x, y]), [
        Vector([1, 4]),
        Vector([2, 5]),
        Vector([3, 6]),
      ]);
      expect(() => frame.vector(weight), throwsArgumentError);
      expect(frame.vector(weight.orElse(0)), Vector([1, 0, 3]));
      frame.deleteRow(0);
      expect(frame.vector(x), Vector([2, 3]));
      expect(frame.rowVector([x, y], 0), Vector([2, 5]));
    });

    test('rows set from vectors', () {
      final frame = DataFrame([x, y]);
      frame.add((row) => row.setVector([x, y], Vector([7, 8])));
      expect(frame.rowVector([x, y], 0), Vector([7, 8]));
      expect(() => frame.add((row) => row.setVector([x, y], Vector([1]))),
          throwsArgumentError);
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
