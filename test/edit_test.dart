import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

typedef Row = (int, double?, String, DateTime);

void main() {
  final key = Column.ints('key');
  final x = Column.doubles('x').nullable;
  final name = Column.strings('name');
  final day = Column.dates('day');

  // text joined in row order: order-sensitive, not invertible
  final roster = Monoid<String, String, String>.of(
    identity: '',
    lift: (s) => s,
    combine: (a, b) => a.isEmpty || b.isEmpty ? a + b : '$a,$b',
    result: (s) => s,
  );

  Row randomRow(Random random) => (
        random.nextInt(4),
        random.nextInt(5) == 0 ? null : random.nextInt(30) / 2,
        // shared prefixes force text tie-breaks past the sort key
        'customer-${random.nextInt(12)}',
        DateTime.utc(2024, 1, 1 + random.nextInt(20)),
      );

  List<Row> rowsOf(DataFrame frame) {
    final keys = frame.values(key);
    final xs = frame.values(x);
    final names = frame.values(name);
    final days = frame.values(day);
    return [
      for (var i = 0; i < keys.length; i++) (keys[i], xs[i], names[i], days[i]),
    ];
  }

  test('edits keep totals, indexes and live groups current', () {
    final random = Random(17);
    for (var trial = 0; trial < 12; trial++) {
      final frame = DataFrame([key, x, name, day], chunkSize: 8);
      final rows = <Row>[];
      void addRow(Row row) {
        frame.add((r) => r
          ..set(key, row.$1)
          ..set(x, row.$2)
          ..set(name, row.$3)
          ..set(day, row.$4));
        rows.add(row);
      }

      for (var i = 0; i < 40; i++) {
        addRow(randomRow(random));
      }
      // warm everything, so each edit has to keep it current
      final aggs = <Agg<Object?>>[
        x.sum(),
        x.min(),
        x.max(),
        x.mean(),
        x.first(),
        x.last(),
        name.min(),
        name.max(),
        name.first(),
        day.max(),
        roster.over(name),
        (x * 2).sum(),
      ];
      for (final agg in aggs) {
        frame.track(agg);
        frame.compute(agg);
      }
      final indexes = [frame.index(x), frame.index(name), frame.index(day)];
      for (final index in indexes) {
        index.ordered();
      }
      final rosterOf = roster.over(name, into: Column.strings('roster'));
      final live = frame.groupBy([key]).live([
        Agg.count(),
        x.sum(as: 'total'),
        name.max(as: 'top'),
        name.first(as: 'opener'),
        rosterOf,
      ]);
      final byName =
          frame.groupBy([name]).live([x.min(as: 'low'), day.max(as: 'last')]);
      final other = frame.concat(frame);
      final otherRows = rowsOf(other);

      void check() {
        expect(rowsOf(frame), equals(rows));
        // totals: tracked answers match a fresh table of the same rows
        final fresh = DataFrame.of([
          key.of([for (final r in rows) r.$1]),
          x.of([for (final r in rows) r.$2]),
          name.of([for (final r in rows) r.$3]),
          day.of([for (final r in rows) r.$4]),
        ], tracked: []);
        for (final agg in aggs) {
          expect(frame.compute(agg), equals(fresh.compute(agg)),
              reason: '$agg');
        }
        // indexes: ordered like a stable sort, ties in row order
        for (final (index, column) in [
          (indexes[0], x),
          (indexes[1], name),
          (indexes[2], day),
        ]) {
          final expected = fresh.filter(column.isNotNull);
          expect(index.ordered().materialize().values(column),
              equals(expected.sort([column.asc]).values(column)));
          expect(index.ordered().materialize().values(key),
              equals(expected.sort([column.asc]).values(key)));
          expect(index.ordered(descending: true).materialize().values(key),
              equals(expected.sort([column.desc]).values(key)));
        }
        expect(
            indexes[1]
                .between('customer-3', 'customer-6')
                .materialize()
                .values(key),
            equals(fresh
                .filter(name.satisfies((n) =>
                    n.compareTo('customer-3') >= 0 &&
                    n.compareTo('customer-6') <= 0))
                .sort([name.asc]).values(key)));
        // live groups match a one-off grouping of the same rows
        for (final (result, expected) in [
          (
            live.toFrame(),
            fresh.groupBy([key]).agg([
              Agg.count(),
              x.sum(as: 'total'),
              name.max(as: 'top'),
              name.first(as: 'opener'),
              rosterOf,
            ])
          ),
          (
            byName.toFrame(),
            fresh.groupBy([name]).agg([x.min(as: 'low'), day.max(as: 'last')])
          ),
        ]) {
          final a = result.sort([result.schema.first.asc]);
          final b = expected.sort([expected.schema.first.asc]);
          for (final column in a.schema) {
            expect(a.values(column), equals(b.values(column)),
                reason: column.name);
          }
        }
        // a table linked by concat keeps its own values
        expect(rowsOf(other), equals(otherRows));
      }

      for (var step = 0; step < 150; step++) {
        final roll = random.nextInt(10);
        if (rows.isEmpty || roll == 0) {
          addRow(randomRow(random));
        } else if (roll == 1) {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        } else if (roll == 2 && step % 20 == 0) {
          frame.compact();
        } else if (roll < 6) {
          // one cell
          final at = random.nextInt(rows.length);
          final (k, v, n, d) = rows[at];
          final fresh = randomRow(random);
          switch (random.nextInt(4)) {
            case 0:
              frame.set(key, at, fresh.$1);
              rows[at] = (fresh.$1, v, n, d);
            case 1:
              frame.set(x, at, fresh.$2);
              rows[at] = (k, fresh.$2, n, d);
            case 2:
              frame.set(name, at, fresh.$3);
              rows[at] = (k, v, fresh.$3, d);
            default:
              frame.set(day, at, fresh.$4);
              rows[at] = (k, v, n, fresh.$4);
          }
        } else {
          // the whole row, keys included
          final at = random.nextInt(rows.length);
          final fresh = randomRow(random);
          frame.update(
              at,
              (r) => r
                ..set(key, fresh.$1)
                ..set(x, fresh.$2)
                ..set(name, fresh.$3)
                ..set(day, fresh.$4));
          rows[at] = fresh;
        }
        if (step % 10 == 0) check();
      }
      check();
    }
  });

  test('a bad edit changes nothing', () {
    final frame = DataFrame.of([
      key.of([1, 2]),
      x.of([1.5, 2.5]),
      name.of(['a', 'b']),
      day.of([DateTime(2024, 1, 1), DateTime(2024, 1, 2)]),
    ]);
    final total = frame.sum(x);
    // the second value fails, so the first must not apply either
    expect(
        () => frame.update(
            0,
            (r) => r
              ..set(x, 9.0)
              ..set(day, DateTime(2024, 1, 1, 12))),
        throwsArgumentError);
    expect(frame.get(x, 0), equals(1.5));
    expect(frame.sum(x), equals(total));
    expect(() => frame.set(Column.ints('missing'), 0, 1), throwsArgumentError);
    expect(() => frame.set(key, 5, 1), throwsRangeError);
  });

  test('views see edits; filtered copies keep their values', () {
    final frame = DataFrame.of([
      key.of([1, 2, 3]),
      x.of([1.0, 2.0, 3.0]),
      name.of(['a', 'b', 'c']),
      day.of([for (var i = 1; i <= 3; i++) DateTime(2024, 1, i)]),
    ]);
    final view = frame.view(key.gte(2));
    final copy = frame.filter(key.gte(2));
    frame.set(name, 1, 'edited');
    expect(view.get(name, 0), equals('edited'));
    expect(copy.get(name, 0), equals('b'));
  });

  test('single deletes keep row positions right between lookups', () {
    final value = Column.ints('value');
    final random = Random(7);
    final expected = [for (var i = 0; i < 5000; i++) i];
    final frame = DataFrame.of([value.of(expected)], chunkSize: 64);
    for (var step = 0; step < 3000; step++) {
      final pick = random.nextInt(10);
      if (pick < 6 && expected.isNotEmpty) {
        final at = random.nextInt(expected.length);
        frame.deleteRow(at);
        expected.removeAt(at);
      } else if (pick < 8) {
        frame.add((row) => row.set(value, -step));
        expected.add(-step);
      } else if (pick < 9 && expected.isNotEmpty) {
        final target = expected[random.nextInt(expected.length)];
        expect(frame.deleteWhere(value.eq(target)), equals(1));
        expected.remove(target);
      } else if (expected.isNotEmpty) {
        final at = random.nextInt(expected.length);
        expect(frame.get(value, at), equals(expected[at]));
      }
      expect(frame.length, equals(expected.length));
    }
    expect(frame.values(value), equals(expected));
  });
}
