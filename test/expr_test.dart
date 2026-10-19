import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

typedef Row = (int?, int, double, double?, String);

void main() {
  final qty = Column.ints('qty').nullable;
  final big = Column.longs('big');
  final price = Column.floats('price');
  final cost = Column.doubles('cost').nullable;
  final region = Column.strings('region');

  // float32 storage, as the frame keeps it
  double f32(double value) => (Float32List(1)..[0] = value)[0];

  Row randomRow(Random random) => (
        random.nextInt(6) == 0 ? null : random.nextInt(21) - 10,
        random.nextInt(1 << 30) * 1024 - (1 << 39),
        f32(random.nextInt(400) / 8),
        random.nextInt(5) == 0 ? null : random.nextInt(100) / 4,
        'r${random.nextInt(3)}',
      );

  void addRow(DataFrame frame, Row row) => frame.add((r) => r
    ..set(qty, row.$1)
    ..set(big, row.$2)
    ..set(price, row.$3)
    ..set(cost, row.$4)
    ..set(region, row.$5));

  DataFrame frameOf(List<Row> rows, {int chunkSize = 8}) {
    final frame =
        DataFrame([qty, big, price, cost, region], chunkSize: chunkSize);
    for (final row in rows) {
      addRow(frame, row);
    }
    return frame;
  }

  group('arithmetic', () {
    test('matches row-by-row Dart arithmetic, nulls propagating', () {
      final random = Random(1);
      final rows = [for (var i = 0; i < 300; i++) randomRow(random)];
      final frame = frameOf(rows);

      void check<T>(Expr<T> expr, T? Function(Row row) reference) {
        final f = Column.doubles('f').nullable;
        final expected = [for (final row in rows) reference(row)];
        // read back through a filter that keeps every row with a value
        final kept = frame.filter(expr.isNotNull).length;
        expect(kept, equals(expected.where((v) => v != null).length),
            reason: '$expr non-null rows');
        final sum = frame.compute(expr.count());
        expect(sum, equals(kept));
        final values = expected.whereType<num>();
        if (values.isNotEmpty) {
          expect(frame.sum(expr as Expr<num?>),
              closeTo(values.fold<num>(0, (a, b) => a + b), 1e-6),
              reason: '$expr sum');
        }
        f.name; // keep the handle type in scope
      }

      check(qty * 3 + 1, (r) => r.$1 == null ? null : r.$1! * 3 + 1);
      check(big - qty, (r) => r.$1 == null ? null : r.$2 - r.$1!);
      check(qty * qty, (r) => r.$1 == null ? null : r.$1! * r.$1!);
      check(price * qty, (r) => r.$1 == null ? null : r.$3 * r.$1!);
      check(price + cost, (r) => r.$4 == null ? null : r.$3 + r.$4!);
      check(cost / 2, (r) => r.$4 == null ? null : r.$4! / 2);
      check(qty / 4, (r) => r.$1 == null ? null : r.$1! / 4);
      check(-qty, (r) => r.$1 == null ? null : -r.$1!);
      check(qty.abs(), (r) => r.$1?.abs());
      check(qty.pow(3), (r) => r.$1 == null ? null : r.$1! * r.$1! * r.$1!);
      check(price.pow(2), (r) => r.$3 * r.$3);
      check(qty.toDouble() * price, (r) => r.$1 == null ? null : r.$1! * r.$3);
      // whole division by zero is missing, never a crash
      check(
          big ~/ qty, (r) => r.$1 == null || r.$1 == 0 ? null : r.$2 ~/ r.$1!);
      check(big % qty, (r) => r.$1 == null || r.$1 == 0 ? null : r.$2 % r.$1!);
      check(qty ~/ 0, (r) => null);
    });

    test('whole numbers stay exact past 2^53', () {
      final x = Column.longs('x');
      final frame = DataFrame.of([
        x.of([(1 << 60) + 1, 3])
      ]);
      expect(frame.max(x * 2), equals(((1 << 60) + 1) * 2));
      expect(frame.compute((x + 1).sum()), equals((1 << 60) + 6));
    });

    test('the left side decides the type; mismatches fail at once', () {
      expect(() => qty * 1.5, throwsArgumentError);
      expect(() => qty + price, throwsArgumentError);
      expect(() => qty + 'x', throwsArgumentError);
      expect(() => price + 'x', throwsArgumentError);
      expect(() => qty.pow(-1), throwsRangeError);
      // decimals on the left take any number
      expect(price * qty, isA<Expr<double?>>());
      expect(qty / price, isA<Expr<double?>>());
    });

    test('equal expressions are equal, so tracking is shared', () {
      expect(price * qty, equals(price * qty));
      expect((price * qty).hashCode, equals((price * qty).hashCode));
      expect(price * qty, isNot(equals(price * 2)));
      expect(qty + 1, isNot(equals(qty - 1)));
    });
  });

  group('conditions on expressions', () {
    test('filters compare expressions with numbers and each other', () {
      final random = Random(2);
      final rows = [for (var i = 0; i < 200; i++) randomRow(random)];
      final frame = frameOf(rows);
      int count(bool Function(Row row) test) => rows.where(test).length;

      expect(frame.filter((price * qty).gt(40)).length,
          equals(count((r) => r.$1 != null && r.$3 * r.$1! > 40)));
      expect(frame.filter(price.gt(cost)).length,
          equals(count((r) => r.$4 != null && r.$3 > r.$4!)));
      expect(frame.filter(price <= cost).length,
          equals(count((r) => r.$4 != null && r.$3 <= r.$4!)));
      expect(frame.filter(qty.lt(big)).length,
          equals(count((r) => r.$1 != null && r.$1! < r.$2)));
      expect(frame.filter((qty >= 0) & (price < 20)).length,
          equals(count((r) => r.$1 != null && r.$1! >= 0 && r.$3 < 20)));
      expect(frame.filter((qty % 2).eq(0)).length,
          equals(count((r) => r.$1 != null && r.$1!.isEven)));
      expect(frame.filter((qty * 2).isIn([4, 6])).length,
          equals(count((r) => r.$1 == 2 || r.$1 == 3)));
      expect(frame.filter((qty + 1).isNull).length,
          equals(count((r) => r.$1 == null)));
      expect(
          frame.view(qty > 5).sum(price),
          closeTo(
              rows
                  .where((r) => (r.$1 ?? -99) > 5)
                  .fold<double>(0, (a, r) => a + r.$3),
              1e-6));
    });

    test('expressions over unknown columns are rejected', () {
      final frame = frameOf([]);
      final missing = Column.ints('missing');
      expect(() => frame.filter((qty + missing).gt(1)), throwsArgumentError);
      expect(() => frame.sum(qty * missing), throwsArgumentError);
      expect(() => frame.track(missing * 2), throwsArgumentError);
    });
  });

  group('tracking expressions', () {
    test('totals of an expression stay current through edits', () {
      final random = Random(3);
      final rows = [for (var i = 0; i < 100; i++) randomRow(random)];
      final frame = frameOf(rows);
      final revenue = price * qty;
      final spread = (big - qty).abs();
      frame.track(revenue);
      frame.track(spread);
      frame.track(revenue.variance());
      expect(frame.isTracked(price * qty), isTrue);
      expect(frame.isTracked(revenue.variance()), isTrue);
      expect(frame.isTracked(price * 2), isFalse);

      void verify() {
        final values = [
          for (final r in rows)
            if (r.$1 != null) r.$3 * r.$1!,
        ];
        final spreads = [
          for (final r in rows)
            if (r.$1 != null) (r.$2 - r.$1!).abs(),
        ];
        expect(frame.sum(revenue),
            closeTo(values.fold<double>(0, (a, b) => a + b), 1e-6));
        expect(frame.count(revenue), equals(values.length));
        expect(frame.min(revenue),
            equals(values.isEmpty ? null : values.reduce(min)));
        expect(frame.max(revenue),
            equals(values.isEmpty ? null : values.reduce(max)));
        expect(
            frame.sum(spread), equals(spreads.fold<int>(0, (a, b) => a + b)));
        expect(frame.max(spread),
            equals(spreads.isEmpty ? null : spreads.reduce(max)));
        if (values.length > 1) {
          final mean = values.reduce((a, b) => a + b) / values.length;
          final variance =
              values.fold<double>(0, (a, v) => a + (v - mean) * (v - mean)) /
                  (values.length - 1);
          expect(frame.compute(revenue.variance()),
              closeTo(variance, 1e-6 * (1 + variance)));
        }
      }

      for (var step = 0; step < 400; step++) {
        if (rows.isEmpty || random.nextInt(3) > 0) {
          final row = randomRow(random);
          addRow(frame, row);
          rows.add(row);
        } else {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        }
        if (step % 97 == 0) frame.compact();
        if (step % 20 == 0) verify();
      }
      verify();

      // copies keep tracking the expression
      final copy = frame.filter(qty.isNotNull);
      expect(copy.isTracked(revenue), isTrue);
      expect(copy.sum(revenue), closeTo(frame.sum(revenue), 1e-6));
      final both = frame.concat(frame);
      expect(both.isTracked(revenue), isTrue);
      expect(both.sum(revenue), closeTo(frame.sum(revenue) * 2, 1e-6));

      frame.untrack(revenue);
      expect(frame.isTracked(revenue), isFalse);
      verify();

      // dropping a column drops tracking that reads it
      frame.removeColumn(big);
      expect(() => frame.isTracked(spread), throwsArgumentError);
    });

    test('text expressions have no default totals', () {
      final frame = frameOf([]);
      expect(() => frame.track(region), throwsArgumentError);
      frame.track(region.max());
      expect(frame.isTracked(region.max()), isTrue);
    });
  });

  group('agg formulas', () {
    test('arithmetic on aggs gives typed results', () {
      final frame = frameOf([
        (1, 10, 2.0, 1.0, 'a'),
        (4, 20, 3.0, null, 'b'),
        (null, 30, 5.0, 2.0, 'a'),
      ]);
      final Agg<int?> range = qty.max() - qty.min();
      final Agg<double?> average = qty.sum() / qty.count();
      final Agg<double?> weighted = (price * qty).sum() / qty.sum();
      final Agg<int?> doubled = big.sum() * 2;
      expect(frame.compute(range), equals(3));
      expect(frame.compute(average), equals(2.5));
      expect(frame.compute(weighted), equals((2.0 + 12.0) / 5));
      expect(frame.compute(doubled), equals(120));
      expect(frame.compute(cost.mean() + 1), equals(2.5));
      expect(
          frame.compute(
              price.max().zip(Agg.count(), (top, rows) => '$top over $rows')),
          equals('5.0 over 3'));
      expect(frame.compute(qty.min().map((v) => v == null ? 'none' : 'min $v')),
          equals('min 1'));
      expect(() => qty.sum() * 1.5, throwsArgumentError);
    });

    test('formulas track and share their parts', () {
      final frame = frameOf([(1, 10, 2.0, 1.0, 'a')]);
      final margin = (price.sum() - cost.sum()) / price.sum();
      expect(frame.isTracked(margin), isTrue, reason: 'default totals');
      final ratio = (qty * qty).sum() / big.sum();
      expect(frame.isTracked(ratio), isFalse);
      frame.track(ratio);
      expect(frame.isTracked(ratio), isTrue);
      expect(frame.isTracked(qty * qty), isFalse, reason: 'only the sum');
      frame.untrack((qty * qty).sum());
      expect(frame.isTracked(ratio), isFalse);
      expect(frame.isTracked(big.sum()), isTrue);
    });

    test('compute reads each distinct part once', () {
      var lifts = 0;
      final counted = CommGroup<num, num, num>.of(
        identity: 0,
        lift: (x) {
          lifts++;
          return x;
        },
        combine: (a, b) => a + b,
        inverse: (a) => -a,
        result: (s) => s,
      );
      final frame = frameOf([
        for (var i = 0; i < 10; i++) (i, i, 1.0, 1.0, 'a'),
      ]);
      final part = counted.over(qty);
      final twice = part.zip(part, (a, b) => a + b);
      expect(frame.compute(twice), equals(90));
      expect(lifts, equals(10));
    });

    test('groupBy and live groupBy run formulas per group', () {
      final random = Random(4);
      final rows = [for (var i = 0; i < 120; i++) randomRow(random)];
      final frame = frameOf(rows, chunkSize: 16);
      final weighted = ((price * qty).sum() / qty.sum()).named('weighted');
      final range = (qty.max() - qty.min()).named('range');
      final revenue = (price * qty).sum(as: 'revenue');
      final aggs = [Agg.count(), weighted, range, revenue];
      final live = frame.groupBy([region]).live(aggs);

      void verify(DataFrame result) {
        for (var i = 0; i < result.length; i++) {
          final key = result.get(region, i);
          final group = rows.where((r) => r.$5 == key).toList();
          final valued = group.where((r) => r.$1 != null).toList();
          expect(result.get(Agg.count().column, i), equals(group.length));
          final total = valued.fold<double>(0, (a, r) => a + r.$3 * r.$1!);
          final units = valued.fold<int>(0, (a, r) => a + r.$1!);
          expect(result.get(revenue.column, i), closeTo(total, 1e-6));
          final w = result.get(weighted.column, i);
          if (valued.isEmpty) {
            expect(w!.isNaN, isTrue, reason: '0 / 0');
            expect(result.get(range.column, i), isNull);
          } else {
            expect(w, closeTo(total / units, 1e-9));
            final values = valued.map((r) => r.$1!);
            expect(result.get(range.column, i),
                equals(values.reduce(max) - values.reduce(min)));
          }
        }
      }

      for (var step = 0; step < 300; step++) {
        if (random.nextBool()) {
          final row = randomRow(random);
          addRow(frame, row);
          rows.add(row);
        } else {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        }
        if (step % 50 == 0) {
          verify(frame.groupBy([region]).agg(aggs));
          verify(live.toFrame());
        }
      }
    });

    test('a group needs a result column for every agg', () {
      final frame = frameOf([(1, 1, 1.0, 1.0, 'a')]);
      final unnamed = qty.sum().map((v) => v * 2);
      expect(() => frame.groupBy([region]).agg([unnamed]), throwsArgumentError);
      expect(() => unnamed.column, throwsStateError);
      final named = qty.sum().map((v) => v * 2, into: Column.longs('twice'));
      expect(
          frame.groupBy([region]).agg([named]).get(named.column, 0), equals(2));
    });
  });

  group('reading, storing, sorting and indexing', () {
    test('values reads live rows of any expression', () {
      final random = Random(5);
      final rows = [for (var i = 0; i < 60; i++) randomRow(random)];
      final frame = frameOf(rows);
      for (var i = 0; i < 10; i++) {
        final at = random.nextInt(rows.length);
        frame.deleteRow(at);
        rows.removeAt(at);
      }
      expect(frame.values(price * qty),
          equals([for (final r in rows) r.$1 == null ? null : r.$3 * r.$1!]));
      expect(frame.values(region), equals([for (final r in rows) r.$5]));
      final List<int?> typed = frame.values(qty + 1);
      expect(typed.length, equals(rows.length));
    });

    test('addColumnFrom stores current values and checks they fit', () {
      final frame = frameOf([
        (2, 1, 1.5, null, 'a'),
        (null, 2, 2.0, 4.0, 'b'),
      ]);
      final revenue =
          frame.addColumnFrom(Column.doubles('revenue').nullable, price * qty);
      expect(frame.column(revenue).toList(), equals([3.0, null]));
      expect(frame.sum(revenue), equals(3.0));
      expect(frame.isTracked(revenue), isTrue);
      final total = frame.addColumnFrom(Column.longs('total'), big + 1);
      expect(frame.column(total).toList(), equals([2, 3]));

      final before = frame.schema.toString();
      // a missing value, a whole/decimal mismatch and an overflow all fail
      // and leave the frame unchanged
      expect(() => frame.addColumnFrom(Column.doubles('x'), price * qty),
          throwsArgumentError);
      expect(() => frame.addColumnFrom(Column.doubles('y'), big + 1),
          throwsArgumentError);
      expect(() => frame.addColumnFrom(Column.ints('z'), big * (1 << 40)),
          throwsArgumentError);
      expect(frame.schema.toString(), equals(before));
      expect(frame.length, equals(2));
    });

    test('sort, top and indexes order by expressions', () {
      final random = Random(6);
      final rows = [for (var i = 0; i < 150; i++) randomRow(random)];
      final frame = frameOf(rows, chunkSize: 16);
      final revenue = price * qty;
      final index = frame.index(revenue);
      expect(frame.index(price * qty), same(index));

      List<double?> expectedOrder({required bool nullsFirst}) {
        final values = [
          for (final r in rows) r.$1 == null ? null : r.$3 * r.$1!
        ];
        final present = values.whereType<double>().toList()
          ..sort((a, b) => b.compareTo(a));
        final missing = values.where((v) => v == null).toList();
        return nullsFirst ? [...missing, ...present] : [...present, ...missing];
      }

      for (var step = 0; step < 200; step++) {
        if (random.nextBool()) {
          final row = randomRow(random);
          addRow(frame, row);
          rows.add(row);
        } else {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        }
        if (step % 40 != 0) continue;
        expect(frame.sort([revenue.desc]).values(revenue),
            equals(expectedOrder(nullsFirst: false)));
        expect(frame.sort([revenue.desc.nullsFirst]).values(revenue),
            equals(expectedOrder(nullsFirst: true)));
        final present =
            expectedOrder(nullsFirst: false).whereType<double>().toList();
        expect(frame.top(5, [revenue.desc]).values(revenue),
            equals(present.take(5)));
        expect(index.highest(5).materialize().values(revenue),
            equals(present.take(5)));
        expect(index.between(-20.0, 20.0).materialize().values(revenue),
            equals(present.reversed.where((v) => v >= -20 && v <= 20)));
      }

      frame.removeColumn(qty);
      expect(() => frame.index(revenue), throwsArgumentError);
    });
  });

  group('orElse and where', () {
    test('fill and choose values row by row, matching a reference', () {
      final random = Random(7);
      final rows = [for (var i = 0; i < 200; i++) randomRow(random)];
      final frame = frameOf(rows);
      final names = Column.strings('names').nullable;
      final labelled = DataFrame.of([
        names.of(['a', null, 'c']),
        qty.of([1, 2, null]),
      ]);

      final Expr<int> filled = qty.orElse(0);
      expect(frame.values(filled), equals([for (final r in rows) r.$1 ?? 0]));
      expect(frame.values(cost.orElse(-1)),
          equals([for (final r in rows) r.$4 ?? -1.0]));
      expect(labelled.values(names.orElse('?')), equals(['a', '?', 'c']));

      final discounted = (price * 0.5).where(qty > 3, otherwise: price);
      expect(
          frame.values(discounted),
          equals([
            for (final r in rows) (r.$1 ?? -99) > 3 ? r.$3 * 0.5 : r.$3,
          ]));
      expect(frame.values(qty.where(qty > 0, otherwise: 0)),
          equals([for (final r in rows) (r.$1 ?? -1) > 0 ? r.$1 : 0]));
      expect(
          frame.values(cost.where(price > 20, otherwise: qty)),
          equals([
            for (final r in rows) r.$3 > 20 ? r.$4 : r.$1?.toDouble(),
          ]));
      expect(labelled.values(names.where(qty.gt(1), otherwise: 'small')),
          equals(['small', null, 'small']));

      expect(() => qty.where(qty > 0, otherwise: 1.5), throwsArgumentError);
      expect(() => qty.where(qty > 0, otherwise: price), throwsArgumentError);
      expect(() => price.where(qty > 0, otherwise: 'x'), throwsArgumentError);
      expect(() => price.where(qty > 0, otherwise: cost), throwsArgumentError,
          reason: 'cost may be missing but price may not');
    });

    test('tracked fills and choices stay correct through deletes', () {
      final random = Random(8);
      final rows = [for (var i = 0; i < 100; i++) randomRow(random)];
      final frame = frameOf(rows);
      final filled = qty.orElse(5) * 2;
      final chosen = qty.where(qty.isNotNull, otherwise: big);
      frame.track(filled);
      frame.track(chosen);
      for (var step = 0; step < 300; step++) {
        if (rows.isEmpty || random.nextInt(3) > 0) {
          final row = randomRow(random);
          addRow(frame, row);
          rows.add(row);
        } else {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        }
        if (step % 30 != 0) continue;
        expect(frame.sum(filled),
            equals(rows.fold<int>(0, (a, r) => a + (r.$1 ?? 5) * 2)));
        final picks = [for (final r in rows) r.$1 ?? r.$2];
        expect(frame.sum(chosen), equals(picks.fold<int>(0, (a, b) => a + b)));
        expect(frame.max(chosen), equals(picks.reduce(max)));
      }
    });
  });
}
