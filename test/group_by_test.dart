import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

/// Groups [rows] the slow, obvious way: first-seen order, nulls as a key.
Map<List<Object?>, List<Map<String, Object?>>> _reference(
    List<Map<String, Object?>> rows, List<String> keys) {
  final groups = <String, List<Map<String, Object?>>>{};
  final keyOf = <String, List<Object?>>{};
  for (final row in rows) {
    final key = [for (final k in keys) row[k]];
    final id = key.map((v) => v is double && v == 0 ? 0.0 : v).join('\u0000');
    keyOf.putIfAbsent(id, () => key);
    groups.putIfAbsent(id, () => []).add(row);
  }
  return {for (final id in groups.keys) keyOf[id]!: groups[id]!};
}

void main() {
  final city = Column.strings('city').nullable;
  final store = Column.ints('store').nullable;
  final big = Column.longs('big');
  final price = Column.doubles('price').nullable;
  final open = Column.bools('open').nullable;

  Map<String, Object?> rowFor(Random random) => {
        'city': random.nextInt(9) == 0 ? null : 'city-${random.nextInt(40)}',
        'store': random.nextInt(11) == 0 ? null : random.nextInt(300) - 150,
        'big': random.nextBool()
            ? 5000000000 + random.nextInt(5)
            : random.nextInt(5),
        'price': random.nextInt(13) == 0 ? null : random.nextInt(20) * 0.5,
        'open': random.nextInt(7) == 0 ? null : random.nextBool(),
      };

  DataFrame frameOf(List<Map<String, Object?>> rows, int chunkSize) {
    final frame =
        DataFrame([city, store, big, price, open], chunkSize: chunkSize);
    for (final row in rows) {
      frame.add((r) => r
        ..set(city, row['city'] as String?)
        ..set(store, row['store'] as int?)
        ..set(big, row['big'] as int)
        ..set(price, row['price'] as double?)
        ..set(open, row['open'] as bool?));
    }
    return frame;
  }

  test('matches a reference implementation for every key type', () {
    final random = Random(3);
    var rows = [for (var i = 0; i < 2000; i++) rowFor(random)];
    final frame = frameOf(rows, 64);
    // deleted rows must not create groups or count toward them
    for (var i = 0; i < 300; i++) {
      final index = random.nextInt(rows.length);
      frame.deleteRow(index);
      rows = [...rows]..removeAt(index);
    }

    for (final keys in [
      [city],
      [store],
      [big],
      [price],
      [open],
      [city, store],
      [open, city, price],
    ]) {
      final names = [for (final k in keys) k.name];
      final expected = _reference(rows, names);
      final count = Agg.count();
      final total = price.sum();
      final low = store.min();
      final high = price.max();
      final first = city.first();
      final last = store.last();
      final result =
          frame.groupBy(keys).agg([count, total, low, high, first, last]);

      expect(result.length, equals(expected.length), reason: '$names');
      var g = 0;
      for (final MapEntry(key: key, value: members) in expected.entries) {
        for (var k = 0; k < keys.length; k++) {
          final actual = result.get(keys[k], g);
          final want = key[k];
          if (want is double && want == 0) {
            expect(actual, equals(0.0), reason: '$names group $g');
          } else {
            expect(actual, equals(want), reason: '$names group $g key $k');
          }
        }
        final prices = members.map((r) => r['price']).whereType<double>();
        final stores = members.map((r) => r['store']).whereType<int>();
        final cities = members.map((r) => r['city']).whereType<String>();
        expect(result.get(count.column, g), members.length);
        expect(result.get(total.column, g),
            prices.fold<double>(0, (a, b) => a + b));
        expect(result.get(low.column, g),
            stores.isEmpty ? null : stores.reduce(min));
        expect(result.get(high.column, g),
            prices.isEmpty ? null : prices.reduce(max));
        expect(
            result.get(first.column, g), cities.isEmpty ? null : cities.first);
        expect(result.get(last.column, g), stores.isEmpty ? null : stores.last);
        g++;
      }
    }
  });

  test('nulls form one group and never borrow the placeholder value', () {
    final frame = DataFrame.of([
      store.of([null, 0, null, 5]),
      price.of([0.0, null, -0.0, null]),
    ]);
    final byStore = frame.groupBy([store]).count();
    expect(byStore.column(store).toList(), equals([null, 0, 5]));
    expect(byStore.column(Column.ints('count')).toList(), equals([2, 1, 1]));

    final byPrice = frame.groupBy([price]).count();
    // -0.0 and 0.0 are the same key
    expect(byPrice.column(price).toList(), equals([0.0, null]));
    expect(byPrice.column(Column.ints('count')).toList(), equals([2, 2]));
  });

  test('NaN keys group together', () {
    final d = Column.doubles('d');
    final frame = DataFrame.of([
      d.of([double.nan, 1.0, double.nan])
    ]);
    final counts = frame.groupBy([d]).count();
    expect(counts.length, equals(2));
    expect(counts.get(Column.ints('count'), 0), equals(2));
  });

  test('int keys outside the first chunk range still group correctly', () {
    final k = Column.ints('k');
    // first chunk spans 0..3 (direct array); later chunks go far outside it
    final values = [0, 1, 2, 3, 1000000, -7, 2, 1000000, 99999999, -7];
    final frame = DataFrame.of([k.of(values)], chunkSize: 4);
    final counts = frame.groupBy([k]).count();
    expect(
        counts.column(k).toList(), equals([0, 1, 2, 3, 1000000, -7, 99999999]));
    expect(counts.column(Column.ints('count')).toList(),
        equals([1, 1, 2, 1, 2, 2, 1]));
  });

  test('keys only present in deleted rows do not appear', () {
    final tag = Column.strings('tag');
    final frame = DataFrame.of([
      tag.of(['gone', 'kept', 'gone'])
    ]);
    frame.deleteRow(2);
    frame.deleteRow(0);
    expect(frame.groupBy([tag]).count().column(tag).toList(), equals(['kept']));
  });

  test('handles many distinct text keys across chunks', () {
    final user = Column.strings('user');
    final values = [for (var i = 0; i < 20000; i++) 'user-${(i * 7) % 5003}'];
    final frame = DataFrame.of([user.of(values)], chunkSize: 1000);
    final counts = frame.groupBy([user]).count();
    expect(counts.length, equals(5003));
    expect(counts.column(Column.ints('count')).toList().reduce((a, b) => a + b),
        equals(20000));
    expect(counts.get(user, 0), equals('user-0'));
  });

  test('whole-number keys keep one group as the key range widens', () {
    final random = Random(9);
    final key = Column.longs('key');
    // a small first chunk, then far values, then the gaps between
    final values = <int>[
      for (var i = 0; i < 16; i++) i,
      1 << 40,
      -(1 << 40),
      5000,
      70000,
      for (var i = 0; i < 3000; i++) random.nextInt(200000) - 50000,
      1 << 40,
      5000,
      70000,
      3,
    ];
    // and a wide first chunk, then thousands of dense keys, so the hash
    // table hands over to a direct array part way through
    final wideFirst = <int>[
      1 << 50,
      -(1 << 50),
      for (var i = 0; i < 14; i++) i * 1000003,
      for (var i = 0; i < 5000; i++) random.nextInt(8000),
      1 << 50,
      7,
      1000003,
    ];
    for (final data in [values, wideFirst]) {
      final frame = DataFrame.of([key.of(data)], chunkSize: 16);
      final counts = <int, int>{};
      for (final value in data) {
        counts[value] = (counts[value] ?? 0) + 1;
      }
      final result = frame.groupBy([key]).count();
      expect(result.length, equals(counts.length));
      for (var i = 0; i < result.length; i++) {
        expect(result.get(Agg.count().column, i),
            equals(counts[result.get(key, i)]));
      }
      expect(result.values(key), equals(counts.keys.toList()),
          reason: 'groups keep first-seen order');
    }
  });
}
