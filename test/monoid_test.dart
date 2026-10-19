import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

// CommGroup: constant-time deletes
final sumOfSquares = CommGroup<num, num, num>.of(
  identity: 0,
  lift: (x) => x * x,
  combine: (a, b) => a + b,
  inverse: (a) => -a,
  result: (s) => s,
);

// CommMonoid: bitwise OR has no inverse
final anyBits = CommMonoid<int, int, int>.of(
  identity: 0,
  lift: (x) => x,
  combine: (a, b) => a | b,
  result: (s) => s,
);

// Monoid: concatenation in row order is not commutative
final joined = Monoid<String, String, String>.of(
  identity: '',
  lift: (x) => '$x;',
  combine: (a, b) => '$a$b',
  result: (s) => s,
);

void main() {
  group('laws', () {
    test('built-ins satisfy their laws', () {
      Monoids.verify(Monoids.count, [1, 'a', true]);
      Monoids.verify(Monoids.sum, [0, 1, -7, 1 << 40]);
      Monoids.verify(Monoids.sumOfSquares, [1, 2, -3]);
      Monoids.verify(Monoids.min<num>(), [3, -1, 2.5]);
      Monoids.verify(Monoids.max<String>(), ['b', 'a', 'c']);
      Monoids.verify(Monoids.first<int>(), [1, 2, 3]);
      Monoids.verify(Monoids.last<int>(), [1, 2, 3]);
      Monoids.verify(sumOfSquares, [1, -2, 3]);
      Monoids.verify(anyBits, [1, 2, 12]);
      Monoids.verify(joined, ['a', 'b']);
    });

    test('first and last are monoids, not commutative ones', () {
      expect(Monoids.first<int>(), isNot(isA<CommMonoid<int, int?, int?>>()));
      expect(Monoids.min<int>(), isA<CommMonoid<int, int?, int?>>());
      expect(Monoids.min<int>(), isNot(isA<CommGroup<int, int?, int?>>()));
      expect(Monoids.sum, isA<CommGroup<num, num, num>>());
    });

    test('broken laws are reported by name', () {
      final subtraction = Monoid<int, int, int>.of(
          identity: 0,
          lift: (x) => x,
          combine: (a, b) => a - b,
          result: (s) => s);
      expect(
          () => Monoids.verify(subtraction, [1, 2]),
          throwsA(isA<MonoidLawError>()
              .having((e) => e.law, 'law', 'left identity')));

      final claimsCommutative = CommMonoid<String, String, String>.of(
          identity: '',
          lift: (x) => x,
          combine: (a, b) => a + b,
          result: (s) => s);
      expect(
          () => Monoids.verify(claimsCommutative, ['a', 'b']),
          throwsA(isA<MonoidLawError>()
              .having((e) => e.law, 'law', 'commutativity')));

      final badInverse = CommGroup<int, int, int>.of(
          identity: 0,
          lift: (x) => x,
          combine: (a, b) => a + b,
          inverse: (a) => a,
          result: (s) => s);
      expect(
          () => Monoids.verify(badInverse, [1]),
          throwsA(
              isA<MonoidLawError>().having((e) => e.law, 'law', 'inverse')));
    });

    test('decimal states can be compared with a tolerance', () {
      final average = CommGroup<double, double, double>.of(
          identity: 0.0,
          lift: (x) => x,
          combine: (a, b) => a + b,
          inverse: (a) => -a,
          result: (s) => s);
      expect(() => Monoids.verify(average, [0.1, 0.2, 0.3]),
          throwsA(isA<MonoidLawError>()));
      Monoids.verify(average, [0.1, 0.2, 0.3],
          equals: (a, b) => (a - b).abs() < 1e-12);
    });
  });

  group('tracked monoids stay current', () {
    final id = Column.ints('id');
    final bits = Column.ints('bits').nullable;
    final name = Column.strings('name');

    test('through random adds, deletes, compaction and derived frames', () {
      final random = Random(4);
      final frame = DataFrame([id, bits, name], chunkSize: 16);
      frame.track(bits, sumOfSquares);
      frame.track(bits, anyBits);
      frame.track(name, joined);
      expect(frame.isTracked(bits, sumOfSquares), isTrue);
      expect(frame.isTracked(name, joined), isTrue);

      final rows = <(int, int?, String)>[];
      void check(DataFrame f, List<(int, int?, String)> expected) {
        final values = expected.map((r) => r.$2).whereType<int>();
        expect(f.fold(bits, sumOfSquares),
            values.fold<num>(0, (a, b) => a + b * b));
        expect(f.fold(bits, anyBits), values.fold<int>(0, (a, b) => a | b));
        expect(f.fold(name, joined), expected.map((r) => '${r.$3};').join());
      }

      for (var step = 0; step < 800; step++) {
        if (rows.isEmpty || random.nextInt(5) < 3) {
          final row = (
            step,
            random.nextInt(6) == 0 ? null : 1 << random.nextInt(20),
            'n$step'
          );
          frame.add((r) => r
            ..set(id, row.$1)
            ..set(bits, row.$2)
            ..set(name, row.$3));
          rows.add(row);
        } else {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        }
        if (step % 50 == 0) check(frame, rows);
        if (step % 170 == 0) frame.compact();
      }
      check(frame, rows);

      // derived frames keep tracking the same monoids
      final sorted = frame.sort([id.desc]);
      expect(sorted.isTracked(bits, anyBits), isTrue);
      check(sorted, rows.reversed.toList());
      final evens = frame.filter((c) => c(id).satisfies((v) => v.isEven));
      check(evens, rows.where((r) => r.$1.isEven).toList());
      final doubled = frame.concat(frame);
      check(doubled, [...rows, ...rows]);
    });

    test('fold scans when nothing is tracked', () {
      final frame = DataFrame.of([
        id.of([1, 2, 3]),
        bits.of([4, null, 6]),
        name.of(['a', 'b', 'c']),
      ], tracked: []);
      expect(frame.isTracked(bits), isFalse);
      expect(frame.fold(bits, sumOfSquares), equals(52));
      expect(frame.fold(name, joined), equals('a;b;c;'));
      expect(frame.fold(name, Monoids.max<String>()), equals('c'));
      expect(frame.fold(bits, Derived.mean), equals(5.0));
      expect(frame.count(name), equals(3));
    });

    test('built-ins are found whatever type argument names them', () {
      final frame = DataFrame.of([
        id.of([3, 1, 2])
      ], tracked: []);
      frame.track(id, Monoids.min<int>());
      expect(frame.isTracked(id, Monoids.min<num>()), isTrue);
      expect(frame.isTracked(id), isFalse);
      frame.track(id);
      expect(frame.isTracked(id), isTrue);
      expect(frame.min(id), equals(1));
      frame.untrack(id, Monoids.min<num>());
      expect(frame.isTracked(id), isFalse);
      expect(frame.min(id), equals(1));
      frame.untrack(id);
      expect(frame.isTracked(id, Monoids.sum), isFalse);
    });

    test('default totals need a numeric column', () {
      final frame = DataFrame([name]);
      expect(() => frame.track(name), throwsArgumentError);
      frame.track(name, Monoids.count);
      frame.add((r) => r.set(name, 'x'));
      expect(frame.count(name), equals(1));
    });
  });

  group('groupBy folds any monoid', () {
    final team = Column.strings('team');
    final score = Column.ints('score').nullable;
    final who = Column.strings('who');

    test('custom monoids match a reference, in row order', () {
      final frame = DataFrame.of([
        team.of(['a', 'b', 'a', 'b', 'a']),
        score.of([3, null, 4, 5, 1]),
        who.of(['ann', 'bo', 'cy', 'di', 'ed']),
      ], chunkSize: 2);
      frame.deleteRow(2);

      final squares = Agg.fold(score, sumOfSquares, Column.longs('sq'));
      final names = Agg.fold(who, joined, Column.strings('names'));
      final count = Agg.fold(score, Monoids.count, Column.ints('scored'));
      final result = frame.groupBy([team]).agg([squares, names, count]);

      expect(result.column(team).toList(), equals(['a', 'b']));
      expect(result.column(squares.column).toList(), equals([10, 25]));
      expect(
          result.column(names.column).toList(), equals(['ann;ed;', 'bo;di;']));
      expect(result.column(count.column).toList(), equals([2, 1]));
      expect(squares.aggregation, same(sumOfSquares));
      expect(Agg.mean(score).aggregation, same(Derived.mean));
    });
  });
}
