import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  group('slice-aware tensor kernels', () {
    test('int slices sum only their window', () {
      final tensor = IntTensor.fromList([1, 2, 3, 4, 5]);
      expect(tensor.slice(0, 2).sum(), equals(3));
      expect(tensor.slice(2, 5).sum(), equals(12));
    });

    test('float slices sum and bound only their window', () {
      final tensor = FloatTensor.fromList([1, 2, 3, 4, 5, 6, 7, 8, 9]);
      expect(tensor.slice(0, 2).sum(), equals(3));
      expect(tensor.slice(1, 7).sum(), equals(27));
      expect(tensor.slice(2, 5).bounds, equals((3.0, 5.0)));
    });

    test('allocating ops on slices match list reference', () {
      final a = FloatTensor.fromList([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
      final b = FloatTensor.fromList([10, 20, 30, 40, 50, 60, 70, 80, 90, 1]);
      final left = a.slice(0, 6);
      final right = b.slice(3, 9);
      expect(_floats(left + right), equals([41, 52, 63, 74, 85, 96]));
      expect(_floats(right - left), equals([39, 48, 57, 66, 75, 84]));
      expect(_floats(left * 2.0), equals([2, 4, 6, 8, 10, 12]));
      expect(_floats(left * right), equals([40, 100, 180, 280, 400, 540]));

      final ints = IntTensor.fromList([1, 2, 3, 4, 5, 6, 7]);
      final intLeft = ints.slice(0, 3);
      final intRight = ints.slice(4, 7);
      expect(_ints(intLeft + intRight), equals([6, 8, 10]));
      expect(_ints(intRight - intLeft), equals([4, 4, 4]));
      expect(_ints(intLeft * intRight), equals([5, 12, 21]));
    });

    test('in-place ops on slices leave the rest of the buffer alone', () {
      final floats = FloatTensor.fromList([1, 2, 3, 4, 5, 6]);
      floats.slice(1, 4).sub_(FloatTensor.fromList([1, 1, 1]));
      floats.slice(4, 6).scale_(10);
      expect(_floats(floats), equals([1, 1, 2, 3, 50, 60]));

      final ints = IntTensor.fromList([1, 2, 3, 4, 5]);
      ints.slice(2, 4).sub_(IntTensor.fromList([1, 1]));
      expect(_ints(ints), equals([1, 2, 2, 3, 5]));
    });

    test('mismatched lengths throw in release builds', () {
      expect(
        () => FloatTensor.fromList([1, 2]) + FloatTensor.fromList([1]),
        throwsArgumentError,
      );
      expect(
        () => IntTensor.fromList([1, 2]).add_(IntTensor.fromList([1])),
        throwsArgumentError,
      );
    });
  });

  group('release-mode validation', () {
    test('series reject mismatched index lengths', () {
      expect(
        () => Series.fromInts('x', [1, 2], index: ['a']),
        throwsArgumentError,
      );
      expect(
        () => Series.fromStrings('x', ['a'], index: ['a', 'b']),
        throwsArgumentError,
      );
      expect(
        () => Series.fromObjects('x', [null], index: []),
        throwsArgumentError,
      );
    });

    test('tensor factories reject invalid arguments', () {
      expect(() => FloatTensor.linspace(0, 1, 1), throwsArgumentError);
      expect(() => FloatTensor.arange(0, 1, 0), throwsArgumentError);
    });

    test('large float sums stay close to the float64 reference', () {
      final values = List<double>.filled(1000000, 0.1);
      final reference = values.fold(0.0, (sum, v) => sum + v.toDouble());
      final tensor = FloatTensor.fromList(values);
      expect(tensor.sum(), closeTo(reference, reference * 1e-5));
    });
  });

  group('DataFrame regressions', () {
    final x = Column.ints('x');

    test('uncached sum over chunked owned columns is correct', () {
      final left = DataFrame.of([
        x.of([1, 2, 3])
      ], chunkSize: 2);
      final right = DataFrame.fromSeries({
        x: Series.fromInts('x', [0]),
      });
      expect(left.concat(right).sum(x), equals(6));
      expect(left.concat(right).mean(x), equals(1.5));
    });

    test('deleting non-integral decimal rows keeps stats consistent', () {
      for (final decimals in [Column.floats('d'), Column.doubles('d')]) {
        final frame = DataFrame.of([
          decimals.of([0.1, 0.2, 0.3])
        ]);
        frame.deleteRow(0);
        expect(frame.length, equals(2));
        expect(frame.min(decimals), equals(frame.get(decimals, 0)));
        expect(frame.sum(decimals), closeTo(0.5, 1e-6));
      }
    });

    test('appended decimal rows can be deleted', () {
      final d = Column.floats('d');
      final frame = DataFrame([d]);
      frame.add((row) => row.set(d, 0.1));
      frame.add((row) => row.set(d, 0.7));
      frame.deleteRow(1);
      expect(frame.max(d), equals(frame.get(d, 0)));
    });

    test('large integers survive storage and deletion', () {
      final ts = Column.longs('ts');
      final frame = DataFrame.of([
        ts.of([1700000000000, 1700000000001, 5])
      ]);
      expect(frame.get(ts, 0), equals(1700000000000));
      frame.deleteRow(0);
      expect(frame.min(ts), equals(5));
      expect(frame.max(ts), equals(1700000000001));
      expect(frame.sum(ts), equals(1700000000006));
    });

    test('empty frames start with zero totals', () {
      final name = Column.strings('name');
      final frame = DataFrame([name, x]);
      expect(frame.sum(x), equals(0));
      frame.add((row) => row
        ..set(name, 'a')
        ..set(x, 1));
      expect(frame.sum(x), equals(1));
    });

    test('string search skips nulls', () {
      final name = Column.strings('name').nullable;
      final id = Column.ints('id');
      final frame = DataFrame.of([
        name.of(['alpha', null, 'beta', 'alphabet']),
        id.of([1, 2, 3, 4]),
      ]);
      expect(
        frame.mask((c) => c(name).contains('alpha')).toList(),
        equals([true, false, false, true]),
      );
      expect(
        frame.mask((c) => c(name).contains(RegExp('^b'))).toList(),
        equals([false, false, true, false]),
      );
      expect(frame.filter((c) => c(name).contains('alpha')).sum(id), equals(5));
      expect(frame.view((c) => c(name).contains('alpha')).sum(id), equals(5));
      expect(
        frame
            .view((c) => c(name).contains('a'))
            .filter((c) => c(name).contains('bet')),
        hasLength(2),
      );
    });

    test('filtered stats include every selected chunk', () {
      final tag = Column.strings('tag');
      final big = Column.longs('big');
      final frame = DataFrame.of([
        tag.of(['a', 'a', 'a', 'a']),
        big.of([1, 2, 3, 4]),
      ], chunkSize: 2);
      frame.add((row) => row
        ..set(tag, 'a')
        ..set(big, 5000000000));
      final filtered = frame.filter((c) => c(tag).contains('a'));
      expect(filtered.sum(big), equals(5000000010));
      expect(filtered.max(big), equals(5000000000));
    });

    test('extremes stay right after many deletes on derived frames', () {
      final values = [for (var i = 0; i < 300; i++) (i * 37) % 101];
      final source = DataFrame.of([x.of(values)], chunkSize: 16);
      for (final derived in [
        source.filter((c) => c(x).gte(0)),
        source.concat(source.filter((c) => c(x).lt(50))),
      ]) {
        final reference = derived.column(x).toList();
        while (reference.length > 1) {
          // alternate deleting the current min and max
          final target = reference.length.isEven
              ? reference.reduce((a, b) => a < b ? a : b)
              : reference.reduce((a, b) => a > b ? a : b);
          final index = reference.indexOf(target);
          derived.deleteRow(index);
          reference.removeAt(index);
          expect(derived.min(x),
              equals(reference.reduce((a, b) => a < b ? a : b)));
          expect(derived.max(x),
              equals(reference.reduce((a, b) => a > b ? a : b)));
          expect(
              derived.sum(x), equals(reference.fold<int>(0, (a, b) => a + b)));
        }
      }
    });

    test('compact preserves column types and values', () {
      final label = Column.strings('label');
      final score = Column.floats('score');
      final frame = DataFrame.of([
        label.of(['a', 'b', 'c', 'd', 'e']),
        x.of([1, 2, 3, 4, 5]),
        score.of([0.5, 1.5, 2.5, 3.5, 4.5]),
      ], chunkSize: 2);
      frame.deleteRow(1);
      frame.add((row) => row
        ..set(label, 'f')
        ..set(x, 6)
        ..set(score, 5.5));
      frame.compact();
      expect(frame.physicalLength, equals(5));
      expect(frame.column(label).toList(), equals(['a', 'c', 'd', 'e', 'f']));
      expect(frame.column(x).toList(), equals([1, 3, 4, 5, 6]));
      expect(frame.toSeries(score), isA<FloatSeries>());
      expect(frame.sum(score), closeTo(16.5, 1e-9));
      expect(frame.mask((c) => c(label).contains('f')).count, equals(1));
    });
  });
}

List<double> _floats(FloatTensor tensor) =>
    [for (var i = 0; i < tensor.length; i++) tensor[i]];

List<int> _ints(IntTensor tensor) =>
    [for (var i = 0; i < tensor.length; i++) tensor[i]];
