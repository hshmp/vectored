import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  group('DoubleTensor', () {
    final values = [for (var i = 0; i < 23; i++) i * 0.1 + 0.05];

    test('keeps full double precision', () {
      final tensor = DoubleTensor.fromList(values);
      expect(tensor[1], equals(values[1]));
      expect(tensor.sum(), equals(values.fold<double>(0.0, (a, b) => a + b)));
    });

    test('kernels match a list on aligned and misaligned slices', () {
      final a = DoubleTensor.fromList(values);
      final b = DoubleTensor.fromList([for (final v in values) v * 3]);
      // offsets 0/0 share a phase (simd); 1/2 differ (scalar fallback)
      for (final (start, otherStart) in [(0, 0), (1, 1), (1, 2), (3, 0)]) {
        final left = a.slice(start, start + 17);
        final right = b.slice(otherStart, otherStart + 17);
        List<double> list(DoubleTensor t) =>
            [for (var i = 0; i < t.length; i++) t[i]];
        final l = list(left);
        final r = list(right);
        expect(list(left + right),
            equals([for (var i = 0; i < 17; i++) l[i] + r[i]]));
        expect(list(left - right),
            equals([for (var i = 0; i < 17; i++) l[i] - r[i]]));
        expect(list(left * right),
            equals([for (var i = 0; i < 17; i++) l[i] * r[i]]));
        expect(list(left * 2.0), equals([for (final v in l) v * 2.0]));
        expect(left.bounds, equals((l.first, l.last)));
        expect(left.sum(), closeTo(l.fold(0.0, (x, y) => x + y), 1e-12));
      }
    });

    test('in-place ops stay inside the slice', () {
      final tensor = DoubleTensor.fromList([1, 2, 3, 4, 5]);
      tensor.slice(1, 4).add_(DoubleTensor.fromList([10, 10, 10]));
      tensor.slice(3).scale_(2);
      expect(
          [for (var i = 0; i < 5; i++) tensor[i]], equals([1, 12, 13, 28, 10]));
      expect(() => tensor + DoubleTensor.vector(2), throwsArgumentError);
    });
  });

  group('LongTensor', () {
    const big = 1700000000000;

    test('stores and computes beyond 32 bits', () {
      final a = LongTensor.fromList([big, big + 1, big + 2, -big, 5]);
      final b = LongTensor.fromList([1, 2, 3, 4, 5]);
      List<int> list(LongTensor t) => [for (var i = 0; i < t.length; i++) t[i]];
      expect(list(a + b), equals([big + 1, big + 3, big + 5, -big + 4, 10]));
      expect(list(a - b), equals([big - 1, big - 1, big - 1, -big - 4, 0]));
      expect(
          list(a * b), equals([big, 2 * big + 2, 3 * big + 6, -4 * big, 25]));
      expect(a.sum(), equals(big + 3 + 5 + big));
      expect(a.bounds, equals((-big, big + 2)));
    });

    test('slices are views over the same buffer', () {
      final tensor = LongTensor.fromList([1, 2, 3, 4, 5]);
      final window = tensor.slice(1, 4);
      expect(window.sum(), equals(9));
      window.sub_(LongTensor.fromList([1, 1, 1]));
      expect([for (var i = 0; i < 5; i++) tensor[i]], equals([1, 1, 2, 3, 5]));
      expect(() => tensor.slice(4, 6), throwsRangeError);
    });
  });

  group('64-bit series', () {
    test('support nulls, totals and take', () {
      final money = Series.fromDoubles('money', [0.1, null, 0.2]);
      expect(money.sum(), equals(0.1 + 0.2));
      expect(money.mean(), equals((0.1 + 0.2) / 2));
      expect(money.bounds, equals((0.1, 0.2)));
      expect(money.take([2, 1]).valueAt(1), isNull);

      final ids = Series.fromLongs('id', [5000000000, null, 7]);
      expect(ids.sum(), equals(5000000007));
      expect(ids.take([0]).sum(), equals(5000000000));
      expect((ids + Series.fromLongs('d', [1, 1, 1])).valueAt(0), 5000000001);
    });
  });

  group('int columns with any threshold', () {
    test('fractional, infinite and NaN thresholds match a list', () {
      final values = [-3, -1, 0, 2, 3, 5000000000];
      final frame = DataFrame.fromColumns({'x': values}, chunkSize: 4);
      final thresholds = [
        2.5,
        -2.5,
        2,
        0.0,
        double.infinity,
        double.negativeInfinity,
        double.nan,
        4999999999.5,
      ];
      for (final t in thresholds) {
        List<Object?> pick(Condition Function(Col) build) =>
            frame.filter((c) => build(c('x')))['x'].toList();
        expect(pick((x) => x.gt(t)), equals(values.where((v) => v > t)),
            reason: 'gt $t');
        expect(pick((x) => x.gte(t)), equals(values.where((v) => v >= t)),
            reason: 'gte $t');
        expect(pick((x) => x.lt(t)), equals(values.where((v) => v < t)),
            reason: 'lt $t');
        expect(pick((x) => x.lte(t)), equals(values.where((v) => v <= t)),
            reason: 'lte $t');
      }
    });

    test('masks copy whole words at unaligned chunk offsets', () {
      final values = [for (var i = 0; i < 300; i++) i];
      final frame = DataFrame.fromColumns({'x': values}, chunkSize: 37);
      final mask = frame.mask((c) => c('x').gt(100) & c('x').lt(250));
      expect(mask.toIndices(), equals([for (var i = 101; i < 250; i++) i]));

      final bits = Bitset(70)..orAt(5, Bitset.filled(40, true));
      expect(bits.toIndices(), equals([for (var i = 5; i < 45; i++) i]));
      expect(() => bits.orAt(40, Bitset(40)), throwsRangeError);
    });
  });

  group('DataFrame storage picks the smallest exact type', () {
    test('per column kind', () {
      final frame = DataFrame.fromColumns({
        'small': [1, 2, 3],
        'ts': [1700000000000, 1700000000500, 1700000001000],
        'half': [0.5, 1.25, 2.0],
        'money': [0.1, 0.2, 0.3],
        'mixed': [1, 2.5, 16777217],
        'huge': [1, 2.5, 9007199254740993],
      });
      expect(frame.toSeries('small'), isA<IntSeries>());
      expect(frame.toSeries('ts'), isA<LongSeries>());
      expect(frame.toSeries('half'), isA<FloatSeries>());
      expect(frame.toSeries('money'), isA<DoubleSeries>());
      expect(frame.toSeries('mixed'), isA<DoubleSeries>());
      expect(frame.toSeries('huge'), isA<ObjectSeries>());
      expect(frame['money'].toList(), equals([0.1, 0.2, 0.3]));
      expect(frame['huge'][2], equals(9007199254740993));
    });

    test('timestamps filter, group, total and edit at full width', () {
      const t0 = 1700000000000;
      final events = DataFrame.fromColumns({
        'ts': [t0, t0 + 1000, t0 + 2000, t0 + 3000],
        'kind': ['a', 'b', 'a', 'b'],
        'amount': [0.1, 0.2, 0.3, 0.4],
      }, chunkSize: 3);

      expect(events.filter((c) => c('ts').gt(t0 + 500)).length, equals(3));
      expect(events.filter((c) => c('ts').eq(t0 + 2000))['kind'].toList(),
          equals(['a']));
      expect(events.filter((c) => c('amount').gte(0.3)).length, equals(2));
      expect(events.filter((c) => c('amount').eq(0.1)).length, equals(1));
      expect(events.max('ts'), equals(t0 + 3000));

      final byKind =
          events.groupBy(['kind']).agg((g) => [g.sum('amount'), g.max('ts')]);
      expect(byKind['amount_sum'].toList(), equals([0.1 + 0.3, 0.2 + 0.4]));
      expect(byKind['ts_max'].toList(), equals([t0 + 2000, t0 + 3000]));

      events.deleteRow(0);
      events.appendRow({'ts': t0 + 9000, 'kind': 'c', 'amount': 0.7});
      expect(events.min('ts'), equals(t0 + 1000));
      expect(events.sum('amount'), equals(0.2 + 0.3 + 0.4 + 0.7));
      events.compact();
      expect(events.toSeries('ts'), isA<LongSeries>());
      expect(events['ts'].toList(),
          equals([t0 + 1000, t0 + 2000, t0 + 3000, t0 + 9000]));
    });
  });
}
