import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

typedef Order = (int, int?, String, double);
typedef Customer = (int?, String, String, DateTime);
typedef Row = (int?, String);

void main() {
  // orders: id, customer (nullable), region, amount
  final orderId = Column.ints('orderId');
  final customer = Column.ints('customer').nullable;
  final region = Column.strings('region');
  final amount = Column.doubles('amount');

  // customers: customer (nullable), region, name, joined
  final name = Column.strings('name');
  final joined = Column.dates('joined');

  Order randomOrder(Random random, int id) => (
        id,
        random.nextInt(8) == 0 ? null : random.nextInt(12),
        'r${random.nextInt(3)}',
        random.nextInt(1000) / 4,
      );

  Customer randomCustomer(Random random, int i) => (
        random.nextInt(8) == 0 ? null : random.nextInt(12),
        'r${random.nextInt(3)}',
        'c$i',
        DateTime(2020, 1, 1 + random.nextInt(900)),
      );

  DataFrame ordersOf(List<Order> rows) {
    final frame = DataFrame([orderId, customer, region, amount], chunkSize: 7);
    for (final row in rows) {
      frame.add((r) => r
        ..set(orderId, row.$1)
        ..set(customer, row.$2)
        ..set(region, row.$3)
        ..set(amount, row.$4));
    }
    return frame;
  }

  DataFrame customersOf(List<Customer> rows) {
    final frame = DataFrame([customer, region, name, joined], chunkSize: 5);
    for (final row in rows) {
      frame.add((r) => r
        ..set(customer, row.$1)
        ..set(region, row.$2)
        ..set(name, row.$3)
        ..set(joined, row.$4));
    }
    return frame;
  }

  // the reference: a nested loop over live rows
  List<(Order?, Customer?)> reference(
      List<Order> orders, List<Customer> customers, Keep keep,
      {required bool byRegion}) {
    bool matches(Order o, Customer c) =>
        o.$2 != null &&
        c.$1 != null &&
        o.$2 == c.$1 &&
        (!byRegion || o.$3 == c.$2);
    final out = <(Order?, Customer?)>[];
    final matched = <int>{};
    for (final o in orders) {
      var any = false;
      for (var i = 0; i < customers.length; i++) {
        if (!matches(o, customers[i])) continue;
        out.add((o, customers[i]));
        matched.add(i);
        any = true;
      }
      if (!any && keep != Keep.onlyMatches) out.add((o, null));
    }
    if (keep == Keep.everyKey) {
      for (var i = 0; i < customers.length; i++) {
        if (!matched.contains(i)) out.add((null, customers[i]));
      }
    }
    return out;
  }

  test('every keep mode matches a nested-loop reference', () {
    final random = Random(1);
    for (var trial = 0; trial < 12; trial++) {
      final orders = [for (var i = 0; i < 60; i++) randomOrder(random, i)];
      final customers = [
        for (var i = 0; i < 25; i++) randomCustomer(random, i)
      ];
      final left = ordersOf(orders);
      final right = customersOf(customers);
      // deletes leave holes the join must skip
      for (var i = 0; i < 10; i++) {
        final at = random.nextInt(orders.length);
        left.deleteRow(at);
        orders.removeAt(at);
      }
      for (var i = 0; i < 4; i++) {
        final at = random.nextInt(customers.length);
        right.deleteRow(at);
        customers.removeAt(at);
      }
      final otherRegion = region.named('their_region');
      for (final byRegion in [false, true]) {
        for (final keep in Keep.values) {
          final result = byRegion
              ? left.join(right, on: [customer, region], keep: keep)
              : left.join(right,
                  on: [customer],
                  keep: keep,
                  rename: {region: otherRegion.name});
          final expected =
              reference(orders, customers, keep, byRegion: byRegion);
          final reason = 'trial $trial, $keep, by region $byRegion';
          expect(result.length, equals(expected.length), reason: reason);

          final missLeft = keep == Keep.everyKey;
          final missRight = keep != Keep.onlyMatches;
          Column<T?> leftSide<T>(Column<T> c) =>
              missLeft ? c.nullable : c as Column<T?>;
          Column<T?> rightSide<T>(Column<T> c) =>
              missRight ? c.nullable : c as Column<T?>;

          expect(result.values(leftSide(orderId)),
              equals([for (final (o, _) in expected) o?.$1]),
              reason: reason);
          expect(result.values(leftSide(amount)),
              equals([for (final (o, _) in expected) o?.$4]),
              reason: reason);
          expect(result.values(customer),
              equals([for (final (o, c) in expected) o == null ? c!.$1 : o.$2]),
              reason: '$reason: keys taken from whichever side has them');
          expect(result.values(rightSide(name)),
              equals([for (final (_, c) in expected) c?.$3]),
              reason: reason);
          expect(
              result.values(rightSide(joined)),
              equals([
                for (final (_, c) in expected)
                  c == null
                      ? null
                      : DateTime.utc(c.$4.year, c.$4.month, c.$4.day)
              ]),
              reason: reason);
          if (byRegion) {
            // a merged key always has a value from one side or the other
            expect(result.values(region),
                equals([for (final (o, c) in expected) o?.$3 ?? c!.$2]),
                reason: reason);
          } else {
            expect(result.values(rightSide(otherRegion)),
                equals([for (final (_, c) in expected) c?.$2]),
                reason: reason);
          }
          // results are ordinary frames with their own totals
          expect(
              result.sum(leftSide(amount)),
              closeTo(expected.fold<double>(0, (a, e) => a + (e.$1?.$4 ?? 0)),
                  1e-9));
        }
      }
    }
  });

  test('result columns say when values may be missing', () {
    final orders = ordersOf([(1, 7, 'a', 10.0), (2, 8, 'b', 20.0)]);
    final customers = customersOf([(7, 'a', 'ann', DateTime(2021))]);
    final all = orders.join(customers, on: [customer, region]);
    expect(
        all.schema.toString(),
        equals('{orderId: int, customer: int?, region: String, amount: double, '
            'name: String?, joined: Date?}'));
    expect(all.values(name.nullable), equals(['ann', null]));
    expect(() => all.values(name), throwsArgumentError,
        reason: 'the non-null handle no longer fits');
    final matched =
        orders.join(customers, on: [customer, region], keep: Keep.onlyMatches);
    expect(matched.values(name), equals(['ann']));
  });

  test('keys can have other names, be expressions or be dates', () {
    final id = Column.ints('id');
    final label = Column.strings('label');
    final codes = DataFrame.of([
      id.of([0, 1, 2]),
      label.of(['zero', 'one', 'two']),
    ]);
    final orders =
        ordersOf([(10, 4, 'a', 1.0), (11, 5, 'b', 2.0), (12, null, 'c', 3.0)]);
    final byRemainder =
        orders.join(codes, on: [customer.orElse(0) % 3], otherOn: [id]);
    expect(byRemainder.values(label.nullable), equals(['one', 'two', 'zero']));
    expect(byRemainder.values(id.nullable), equals([1, 2, 0]),
        reason: 'expression keys keep the other key column');

    final at = Column.dateTimes('at');
    final day = Column.dates('day');
    final note = Column.strings('note');
    final events = DataFrame.of([
      at.of([DateTime.utc(2024, 3, 9, 23), DateTime.utc(2024, 3, 10, 1)]),
    ]);
    final notes = DataFrame.of([
      day.of([DateTime(2024, 3, 10)]),
      note.of(['sunday']),
    ]);
    expect(
        events.join(notes, on: [at.date], otherOn: [day]).values(note.nullable),
        equals([null, 'sunday']));
  });

  test('bad joins fail before doing any work', () {
    final orders = ordersOf([(1, 1, 'a', 1.0)]);
    final customers = customersOf([(1, 'a', 'ann', DateTime(2021))]);
    expect(() => orders.join(customers, on: [customer]), throwsArgumentError,
        reason: 'region is in both tables');
    expect(() => orders.join(customers, on: []), throwsArgumentError);
    expect(
        () =>
            orders.join(customers, on: [customer], otherOn: [customer, region]),
        throwsArgumentError);
    expect(() => orders.join(customers, on: [amount], otherOn: [customer]),
        throwsArgumentError);
    expect(() => orders.join(customers, on: [orderId], otherOn: [joined]),
        throwsArgumentError);
    expect(() => orders.join(customers, on: [name]), throwsArgumentError,
        reason: 'name is not in orders');
    expect(
        () =>
            orders.join(customers, on: [customer], rename: {region: 'orderId'}),
        throwsArgumentError);
    expect(orders.length, equals(1));
  });

  test('foundIn filters by keys of another table and sees its edits', () {
    final random = Random(2);
    final orders = [for (var i = 0; i < 80; i++) randomOrder(random, i)];
    final customers = [for (var i = 0; i < 10; i++) randomCustomer(random, i)];
    final left = ordersOf(orders);
    final right = customersOf(customers);
    final found = customer.foundIn(right);
    List<int> expected(bool Function(Order o) test) => [
          for (final o in orders)
            if (test(o)) o.$1
        ];
    bool has(Order o) => o.$2 != null && customers.any((c) => c.$1 == o.$2);

    expect(left.filter(found).values(orderId), equals(expected(has)));
    expect(
        left.filter(~found).values(orderId), equals(expected((o) => !has(o))));
    expect(left.filter(found & region.eq('r1')).values(orderId),
        equals(expected((o) => has(o) && o.$3 == 'r1')));

    right.add((r) => r
      ..set(customer, 11)
      ..set(region, 'r0')
      ..set(name, 'new')
      ..set(joined, DateTime(2024)));
    customers.add((11, 'r0', 'new', DateTime(2024)));
    expect(left.filter(found).values(orderId), equals(expected(has)));

    final codes = Column.ints('code');
    final lookup = DataFrame.of([
      codes.of([0, 3])
    ]);
    expect(left.filter(customer.foundIn(lookup, codes)).values(orderId),
        equals(expected((o) => o.$2 == 0 || o.$2 == 3)));
    expect(() => customer.foundIn(right, name).evaluateOn(left),
        throwsArgumentError);
  });

  group('set logic', () {
    final x = Column.ints('x').nullable;
    final y = Column.strings('y');

    DataFrame tableOf(List<Row> rows, {bool flipped = false}) {
      // the same columns in either order
      final frame = DataFrame(flipped ? [y, x] : [x, y], chunkSize: 4);
      for (final row in rows) {
        frame.add((r) => r
          ..set(x, row.$1)
          ..set(y, row.$2));
      }
      return frame;
    }

    List<Row> rowsOf(DataFrame frame) {
      final xs = frame.values(x);
      final ys = frame.values(y);
      return [for (var i = 0; i < xs.length; i++) (xs[i], ys[i])];
    }

    test('count copies, keep row order, nulls equal', () {
      final random = Random(3);
      Row randomRow() => (
            random.nextInt(5) == 0 ? null : random.nextInt(4),
            'v${random.nextInt(3)}',
          );
      for (var trial = 0; trial < 20; trial++) {
        final a = [for (var i = 0; i < 30; i++) randomRow()];
        final b = [for (var i = 0; i < 20; i++) randomRow()];
        final left = tableOf(a);
        final right = tableOf(b, flipped: trial.isOdd);
        for (var i = 0; i < 5; i++) {
          final at = random.nextInt(a.length);
          left.deleteRow(at);
          a.removeAt(at);
        }
        // each row of [a], in order, matched against a copy left in [b]
        final spare = <Row, int>{};
        for (final row in b) {
          spare[row] = (spare[row] ?? 0) + 1;
        }
        final shared = <Row>[];
        final rest = <Row>[];
        for (final row in a) {
          if ((spare[row] ?? 0) > 0) {
            spare[row] = spare[row]! - 1;
            shared.add(row);
          } else {
            rest.add(row);
          }
        }
        // [b]'s rows left over once each copy in [a] has used one up
        final spareA = <Row, int>{};
        for (final row in a) {
          spareA[row] = (spareA[row] ?? 0) + 1;
        }
        final extra = <Row>[];
        for (final row in b) {
          if ((spareA[row] ?? 0) > 0) {
            spareA[row] = spareA[row]! - 1;
          } else {
            extra.add(row);
          }
        }
        expect(rowsOf(left.distinct()), equals(a.toSet().toList()));
        expect(rowsOf(left.union(right)), equals([...a, ...extra]));
        expect(rowsOf(left.symmetricDifference(right)),
            equals([...rest, ...extra]));
        expect(rowsOf(left.intersection(right)), equals(shared));
        expect(rowsOf(left.difference(right)), equals(rest));
        expect(rowsOf(left.union(right).distinct()),
            equals({...a, ...b}.toList()));
        final firstPerY = <String, Row>{};
        for (final row in a) {
          firstPerY.putIfAbsent(row.$2, () => row);
        }
        expect(
            rowsOf(left.distinct(on: [y])), equals(firstPerY.values.toList()));
        expect(
            left.distinct(on: [x % 2]).length,
            equals(
                a.map((r) => r.$1 == null ? null : r.$1! % 2).toSet().length));
      }
    });

    test('whole rows compare with key equality in every tier', () {
      final d = Column.doubles('d').nullable;
      final day = Column.dates('day');
      final note = Column.strings('note');
      final frame = DataFrame.of([
        d.of([0.0, -0.0, double.nan, double.nan, null, null, 1.5, 1.5]),
        day.of([
          for (var i = 0; i < 8; i++) DateTime(2024, 1, i < 6 ? 1 : 2),
        ]),
        // a shared 8-byte prefix forces the full text comparison
        note.of([
          'prefix-a',
          'prefix-a',
          'longer prefix one',
          'longer prefix one',
          '',
          '',
          'longer prefix two',
          'longer prefix one'
        ]),
      ]);
      final rows = frame.distinct();
      expect(rows.length, equals(5));
      expect(
          rows.values(note),
          equals([
            'prefix-a',
            'longer prefix one',
            '',
            'longer prefix two',
            'longer prefix one'
          ]));
      // each distinct row once there: its first copy here matches
      expect(frame.intersection(rows).length, equals(5));
      expect(frame.difference(rows).values(note),
          equals(['prefix-a', 'longer prefix one', '']));
    });

    test('large tables keep the first of every whole row, in order', () {
      // enough rows to split into several partitions, small chunks, and
      // values that are equal without being identical
      final random = Random(41);
      final i = Column.ints('i').nullable;
      final d = Column.doubles('d').nullable;
      final t = Column.strings('t').nullable;
      const doubles = [0.0, -0.0, double.nan, 1.5, 2.5];
      (int?, double?, String?) randomRow() => (
            random.nextInt(9) == 0 ? null : random.nextInt(30),
            random.nextInt(9) == 0
                ? null
                : doubles[random.nextInt(doubles.length)],
            random.nextInt(9) == 0
                ? null
                : 'shared-prefix-${random.nextInt(4)}',
          );
      // equality as the table sees it: -0.0 is 0.0 and every NaN is one
      (int?, Object?, String?) keyOf((int?, double?, String?) row) => (
            row.$1,
            row.$2 == null
                ? null
                : row.$2!.isNaN
                    ? 'nan'
                    : row.$2 == 0
                        ? 0.0
                        : row.$2,
            row.$3,
          );
      final rows = [for (var r = 0; r < 40000; r++) randomRow()];
      final frame = DataFrame.of([
        i.of([for (final row in rows) row.$1]),
        d.of([for (final row in rows) row.$2]),
        t.of([for (final row in rows) row.$3]),
      ], chunkSize: 1000);
      // highest first, so each live index still names the row it did
      final doomed = <int>{};
      while (doomed.length < 3000) {
        doomed.add(random.nextInt(rows.length));
      }
      for (final at in doomed.toList()..sort((a, b) => b.compareTo(a))) {
        frame.deleteRow(at);
      }
      final seen = <(int?, Object?, String?)>{};
      final expected = [
        for (var r = 0; r < rows.length; r++)
          if (!doomed.contains(r) && seen.add(keyOf(rows[r]))) keyOf(rows[r])
      ];
      final distinct = frame.distinct();
      final ds = distinct.values(d);
      final actual = [
        for (var r = 0; r < distinct.length; r++)
          keyOf((distinct.values(i)[r], ds[r], distinct.values(t)[r]))
      ];
      expect(actual, equals(expected));

      // past 64 columns, missing values still tell columns apart
      final wide = [
        for (var k = 0; k < 70; k++) Column.ints('c$k').nullable,
      ];
      final widened = DataFrame.of([
        for (var k = 0; k < 70; k++)
          wide[k].of([
            k == 66 ? null : 0,
            k == 67 ? null : 0,
            k == 66 ? null : 0,
          ]),
      ]);
      expect(widened.distinct().length, equals(2));
    });

    test('results are ordinary frames and mismatched tables are rejected', () {
      final left = tableOf([(1, 'a'), (1, 'a'), (2, 'b')]);
      final distinct = left.distinct();
      expect(distinct.sum(x), equals(3));
      distinct.add((r) => r
        ..set(x, 5)
        ..set(y, 'c'));
      expect(distinct.sum(x), equals(8));
      expect(left.length, equals(3));
      final other = DataFrame.of([
        y.of(['a'])
      ]);
      expect(() => left.union(other), throwsArgumentError);
      expect(() => left.intersection(other), throwsArgumentError);
      expect(() => left.difference(other), throwsArgumentError);
      expect(() => left.distinct(on: []), throwsArgumentError);
    });
  });
}

extension on Condition {
  // filter runs the same checks a join does
  void evaluateOn(DataFrame frame) => frame.filter(this);
}
