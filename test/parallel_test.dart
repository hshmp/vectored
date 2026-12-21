@TestOn('vm')
@Tags(['pool'])
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  late WorkerPool pool;
  setUpAll(() async => pool = await WorkerPool.start(4));
  tearDownAll(() => pool.close());

  final n = Column.ints('n');
  final x = Column.doubles('x').nullable;
  final word = Column.strings('word');
  final flag = Column.bools('flag');
  final day = Column.dates('day');
  final at = Column.dateTimes('at');

  // big enough that pooled tables use their workers
  const rows = 90000;

  List<ColumnData<Object?>> data(int seed) {
    final random = Random(seed);
    return [
      n.of([for (var i = 0; i < rows; i++) random.nextInt(1000) - 500]),
      x.of([
        for (var i = 0; i < rows; i++)
          random.nextInt(6) == 0 ? null : random.nextInt(400) / 4,
      ]),
      word.of([for (var i = 0; i < rows; i++) 'item-${random.nextInt(300)}']),
      flag.of([for (var i = 0; i < rows; i++) random.nextBool()]),
      day.of([
        for (var i = 0; i < rows; i++)
          DateTime.utc(2024, 1, 1).add(Duration(days: random.nextInt(400))),
      ]),
      at.of([
        for (var i = 0; i < rows; i++)
          DateTime.utc(2024).add(Duration(minutes: random.nextInt(600000))),
      ]),
    ];
  }

  List<Condition> conditions(DataFrame lookup) => [
        n.gt(100),
        n.between(-50, 50) | x.isNull,
        ~(x.gte(20.5)) & flag.isTrue,
        word.contains('-1'),
        word.startsWith('item-2') & n.lt(0),
        word.isIn(['item-7', 'item-77', 'item-177']),
        word.eq('item-42'),
        day.gte(DateTime.utc(2024, 6, 1)),
        at.hour.between(9, 17),
        (n * 2 + 3).gt(150),
        x.satisfies((v) => v != null && v.round().isEven),
        n.foundIn(lookup),
      ];

  test('pooled tables select exactly the rows one core selects', () {
    final single = DataFrame.of(data(1));
    final pooled = DataFrame.of(data(1), workers: pool);
    final lookup = DataFrame.of([
      n.of([1, 2, 3, 400, -400])
    ]);
    // a table linked to the pooled one's chunks must keep its own values
    final linked = pooled.concat(single);
    final linkedBefore = linked.values(x);

    void same() {
      for (final condition in conditions(lookup)) {
        expect(pooled.mask(condition).toIndices(),
            equals(single.mask(condition).toIndices()));
        final a = pooled.filter(condition);
        final b = single.filter(condition);
        for (final column in [n, x, word, flag, day, at]) {
          expect(a.values(column), equals(b.values(column)),
              reason: '${column.name} after $condition');
        }
        expect(pooled.view(condition).length,
            equals(single.view(condition).length));
      }
    }

    same();
    // deletes and edits after the chunks moved into native memory
    final random = Random(2);
    for (var i = 0; i < 300; i++) {
      final row = random.nextInt(single.length);
      single.deleteRow(row);
      pooled.deleteRow(row);
    }
    for (var i = 0; i < 300; i++) {
      final row = random.nextInt(single.length);
      final value = random.nextInt(1000) - 500;
      single.set(n, row, value);
      pooled.set(n, row, value);
      single.set(word, row, 'item-$value');
      pooled.set(word, row, 'item-$value');
    }
    same();
    expect(pooled.sum(n), equals(single.sum(n)));
    expect(linked.values(x), equals(linkedBefore));
  });

  test('copied rows live on: edit, total and compact them', () {
    final pooled = DataFrame.of(data(5), workers: pool);
    final single = DataFrame.of(data(5));
    final a = pooled.filter(n.gt(-300));
    final b = single.filter(n.gt(-300));
    final random = Random(6);
    for (var i = 0; i < 2000; i++) {
      final row = random.nextInt(b.length);
      if (i.isEven) {
        a.deleteRow(row);
        b.deleteRow(row);
      } else {
        a.set(x, row, i / 8);
        b.set(x, row, i / 8);
      }
    }
    a.compact();
    b.compact();
    for (final column in [n, x, word, flag, day, at]) {
      expect(a.values(column), equals(b.values(column)));
    }
    expect(a.sum(x), equals(b.sum(x)));
    expect(a.filter(word.contains('5')).values(n),
        equals(b.filter(word.contains('5')).values(n)));
  });

  test('tables made from a pooled table use the pool too', () {
    final pooled = DataFrame.of(data(3), workers: pool);
    final single = DataFrame.of(data(3));
    final a = pooled.filter(n.gt(-400)).filter(word.contains('9'));
    final b = single.filter(n.gt(-400)).filter(word.contains('9'));
    expect(a.values(n), equals(b.values(n)));
  });

  void sameGroups(DataFrame a, DataFrame b, String reason) {
    expect(a.length, equals(b.length), reason: reason);
    for (final column in b.schema) {
      // toString, so NaN keys compare equal
      expect(a.values(column).toString(), equals(b.values(column).toString()),
          reason: '${column.name} grouped by $reason');
    }
  }

  test('pooled groups match one core exactly, sums included', () {
    final single = DataFrame.of(data(7));
    final pooled = DataFrame.of(data(7), workers: pool);
    final aggs = [
      Agg.count(),
      n.sum(),
      x.sum(),
      n.mean(),
      x.mean(),
      n.min(),
      x.max(),
      x.count(),
      x.sum().zip(Agg.count(), (total, rows) => total / rows,
          into: Column.doubles('per_row')),
    ];
    final keyings = <List<Expr<Object?>>>[
      [n],
      [x],
      [day],
      [at],
      // not covered by the pool yet: these stay on one core
      [word],
      [n, flag],
      [day.month],
    ];

    void same() {
      for (final keys in keyings) {
        sameGroups(pooled.groupBy(keys).agg(aggs),
            single.groupBy(keys).agg(aggs), '$keys');
      }
    }

    same();
    final random = Random(8);
    for (var i = 0; i < 500; i++) {
      final row = random.nextInt(single.length);
      single.deleteRow(row);
      pooled.deleteRow(row);
    }
    for (var i = 0; i < 500; i++) {
      final row = random.nextInt(single.length);
      final value = random.nextInt(7) == 0 ? null : random.nextInt(800) / 8;
      single.set(x, row, value);
      pooled.set(x, row, value);
    }
    same();
  });

  test('pooled decimal keys group zeros and NaNs as one core does', () {
    final key = Column.doubles('key').nullable;
    final amount = Column.longs('amount');
    List<ColumnData<Object?>> columns() {
      final random = Random(9);
      const specials = [0.0, -0.0, double.nan, null, 1.5, -1.5];
      return [
        key.of([
          for (var i = 0; i < rows; i++)
            random.nextInt(3) == 0
                ? specials[random.nextInt(specials.length)]
                : random.nextInt(5000) / 2,
        ]),
        amount.of([
          for (var i = 0; i < rows; i++) random.nextInt(1 << 30) * 1024 + i
        ]),
      ];
    }

    final aggs = [Agg.count(), amount.sum(), amount.min(), amount.max()];
    sameGroups(DataFrame.of(columns(), workers: pool).groupBy([key]).agg(aggs),
        DataFrame.of(columns()).groupBy([key]).agg(aggs), 'decimal keys');
  });

  test('a fresh table grouped by a column it also sums stays correct', () {
    // the first pooled work on a table moves its columns to native memory;
    // a column used twice, as key and source, once lost its first copy
    for (var seed = 20; seed < 26; seed++) {
      final aggs = [Agg.count(), n.sum(), n.min(), x.sum()];
      sameGroups(
          DataFrame.of(data(seed), workers: pool).groupBy([n]).agg(aggs),
          DataFrame.of(data(seed)).groupBy([n]).agg(aggs),
          'n, fresh table $seed');
    }
  });

  test('pooled whole-number keys with gaps and missing values', () {
    final code = Column.ints('code').nullable;
    final price = Column.doubles('price').nullable;
    List<ColumnData<Object?>> columns(int seed) {
      final random = Random(seed);
      return [
        code.of([
          for (var i = 0; i < rows; i++)
            random.nextInt(9) == 0 ? null : random.nextInt(300) * 7 - 900,
        ]),
        price.of([
          for (var i = 0; i < rows; i++)
            random.nextInt(5) == 0 ? null : random.nextInt(1000) / 8,
        ]),
      ];
    }

    final aggs = [
      Agg.count(),
      price.sum(),
      price.mean(),
      price.min(),
      price.max(),
      price.count(),
    ];
    final pooled = DataFrame.of(columns(30), workers: pool);
    final single = DataFrame.of(columns(30));
    sameGroups(pooled.groupBy([code]).agg(aggs),
        single.groupBy([code]).agg(aggs), 'code');
    final random = Random(31);
    for (var i = 0; i < 2000; i++) {
      final row = random.nextInt(single.length);
      single.deleteRow(row);
      pooled.deleteRow(row);
    }
    sameGroups(pooled.groupBy([code]).agg(aggs),
        single.groupBy([code]).agg(aggs), 'code after deletes');
  });

  test('pooled distinct keeps the rows one core keeps', () {
    final code = Column.ints('code').nullable;
    final serial = Column.longs('serial');
    final price = Column.doubles('price').nullable;
    final random = Random(40);
    List<ColumnData<Object?>> columns() => [
          code.of([
            for (var i = 0; i < rows; i++)
              random.nextInt(9) == 0 ? null : random.nextInt(3000) * 3 - 900,
          ]),
          serial.of([for (var i = 0; i < rows; i++) (i * 7919) % 5000]),
          price.of([
            for (var i = 0; i < rows; i++)
              random.nextInt(5) == 0 ? null : random.nextInt(1000) / 8,
          ]),
        ];
    final data = columns();
    final pooled = DataFrame.of(data, workers: pool);
    final single = DataFrame.of(data);
    void same(String reason) {
      for (final key in [code, serial]) {
        final a = pooled.distinct(on: [key]);
        final b = single.distinct(on: [key]);
        for (final column in [code, serial, price]) {
          expect(a.values(column), equals(b.values(column)),
              reason: '$reason, on ${key.name}, ${column.name}');
        }
      }
    }

    same('as made');
    for (var i = 0; i < 2000; i++) {
      final row = random.nextInt(single.length);
      single.deleteRow(row);
      pooled.deleteRow(row);
    }
    same('after deletes');
  });

  test('pooled decimal sums are accurate however rows are split', () {
    // each 1.0 hides between 1e16 and -1e16, which plain adding loses;
    // groups span every worker's rows, so their totals must merge
    final key = Column.ints('key');
    final amount = Column.doubles('amount');
    const groups = 7;
    final keys = <int>[];
    final amounts = <double>[];
    for (var i = 0; keys.length < rows; i++) {
      final group = i % groups;
      keys.addAll([group, group, group]);
      amounts.addAll([1e16, 1.0, -1e16]);
    }
    final total = amount.sum();
    final average = amount.mean();
    final grouped =
        DataFrame.of([key.of(keys), amount.of(amounts)], workers: pool)
            .groupBy([key]).agg([Agg.count(), total, average]);
    final ones = [
      for (var g = 0; g < groups; g++)
        [for (var i = g; i < keys.length ~/ 3; i += groups) 1].length,
    ];
    expect(grouped.values(key), equals([for (var g = 0; g < groups; g++) g]));
    expect(grouped.values(total.column),
        equals([for (final count in ones) count.toDouble()]));
    expect(grouped.values(average.column),
        equals([for (final count in ones) count / (3 * count)]));
  });

  test('pooled joins match one core exactly', () {
    final label = Column.strings('label');
    final weight = Column.doubles('weight').nullable;
    final ok = Column.bools('ok');
    final random = Random(41);
    // keys -400..399 once, some missing, and 0..299 again for repeats
    final unique = DataFrame.of([
      n.of([for (var k = -400; k < 400; k++) k]),
      label.of([for (var k = -400; k < 400; k++) 'L$k']),
      weight.of([
        for (var k = -400; k < 400; k++) random.nextInt(5) == 0 ? null : k / 8,
      ]),
      ok.of([for (var k = -400; k < 400; k++) k.isEven]),
    ]);
    final repeated = DataFrame.of([
      n.of([for (var k = 0; k < 600; k++) k % 300]),
      label.of([for (var k = 0; k < 600; k++) 'R$k']),
    ]);
    final pooled = DataFrame.of(data(40), workers: pool);
    final single = DataFrame.of(data(40));

    void same(DataFrame other) {
      for (final keep in Keep.values) {
        final a = pooled.join(other, on: [n], keep: keep);
        final b = single.join(other, on: [n], keep: keep);
        expect(a.length, equals(b.length), reason: '$keep');
        for (final column in b.schema) {
          expect(
              a.values(column).toString(), equals(b.values(column).toString()),
              reason: '${column.name} with $keep');
        }
      }
    }

    same(unique);
    same(repeated);
    for (var i = 0; i < 1000; i++) {
      final row = random.nextInt(single.length);
      single.deleteRow(row);
      pooled.deleteRow(row);
    }
    same(unique);
    same(repeated);
  });

  test('pooled text-key joins match one core exactly', () {
    // keys of many lengths, so hashes read whole words and tails, some
    // missing, and some the other table lacks
    final word = Column.strings('word').nullable;
    final tag = Column.strings('tag');
    final random = Random(42);
    String key(int k) => 'k${'x' * (k % 11)}$k';
    List<ColumnData<Object?>> words() => [
          word.of([
            for (var i = 0; i < rows; i++)
              random.nextInt(13) == 0 ? null : key(random.nextInt(2000)),
          ]),
          n.of([for (var i = 0; i < rows; i++) i]),
        ];
    final data = words();
    final pooled = DataFrame.of(data, workers: pool);
    final single = DataFrame.of(data);
    final unique = DataFrame.of([
      word.of([for (var k = 0; k < 1500; k++) key(k)]),
      tag.of([for (var k = 0; k < 1500; k++) 'T$k']),
    ]);
    final repeated = DataFrame.of([
      word.of([
        for (var k = 0; k < 900; k++) k % 7 == 0 ? null : key(k % 450 * 3),
      ]),
      tag.of([for (var k = 0; k < 900; k++) 'R$k']),
    ]);

    void same(DataFrame other, String reason) {
      for (final keep in Keep.values) {
        final a = pooled.join(other, on: [word], keep: keep);
        final b = single.join(other, on: [word], keep: keep);
        expect(a.length, equals(b.length), reason: '$reason, $keep');
        for (final column in b.schema) {
          expect(
              a.values(column).toString(), equals(b.values(column).toString()),
              reason: '${column.name} with $keep, $reason');
        }
      }
    }

    same(unique, 'unique');
    same(repeated, 'repeated');
    for (var i = 0; i < 1000; i++) {
      final row = random.nextInt(single.length);
      single.deleteRow(row);
      pooled.deleteRow(row);
    }
    same(unique, 'unique after deletes');
    same(repeated, 'repeated after deletes');
  });

  test('pooled foundIn selects the rows one core selects', () {
    final code = Column.ints('code').nullable;
    final random = Random(43);
    // keys -500..499 with some missing; lookups cover part of that range,
    // values past both ends, and missing values that never match
    final data = [
      code.of([
        for (var i = 0; i < rows; i++)
          random.nextInt(11) == 0 ? null : random.nextInt(1000) - 500,
      ]),
      n.of([for (var i = 0; i < rows; i++) i]),
    ];
    final pooled = DataFrame.of(data, workers: pool);
    final single = DataFrame.of(data);
    final some = DataFrame.of([
      code.of([for (var k = -300; k < 900; k += 3) k == 0 ? null : k]),
    ]);
    final sparse = DataFrame.of([
      code.of([-2000000000, 7, 2000000000]),
    ]);
    final none = DataFrame.of([code.of(<int?>[])]);

    void same(String reason) {
      for (final (name, other) in [
        ('some', some),
        ('sparse', sparse),
        ('none', none),
      ]) {
        final found = code.foundIn(other);
        for (final (form, condition) in [
          ('found', found),
          ('not found', ~found),
          ('and', found & n.gt(rows ~/ 2)),
          ('or', ~found | n.lt(100)),
        ]) {
          expect(pooled.filter(condition).values(n),
              equals(single.filter(condition).values(n)),
              reason: '$reason, $name, $form');
        }
      }
    }

    same('as made');
    for (var i = 0; i < 1000; i++) {
      final row = random.nextInt(single.length);
      single.deleteRow(row);
      pooled.deleteRow(row);
    }
    same('after deletes');
  });

  test('pooled text foundIn selects the rows one core selects', () {
    final name = Column.strings('name').nullable;
    final random = Random(44);
    // names of many lengths, some missing on both sides
    String text(int k) => 'n${'y' * (k % 9)}$k';
    final data = [
      name.of([
        for (var i = 0; i < rows; i++)
          random.nextInt(10) == 0 ? null : text(random.nextInt(3000)),
      ]),
      n.of([for (var i = 0; i < rows; i++) i]),
    ];
    final pooled = DataFrame.of(data, workers: pool);
    final single = DataFrame.of(data);
    final some = DataFrame.of([
      name.of([for (var k = 0; k < 4000; k += 3) k % 10 == 0 ? null : text(k)]),
    ]);
    final none = DataFrame.of([name.of(<String?>[])]);

    void same(String reason) {
      for (final (label, other) in [('some', some), ('none', none)]) {
        final found = name.foundIn(other);
        for (final (form, condition) in [
          ('found', found),
          ('not found', ~found),
          ('and', found & n.gt(rows ~/ 2)),
        ]) {
          expect(pooled.filter(condition).values(n),
              equals(single.filter(condition).values(n)),
              reason: '$reason, $label, $form');
        }
      }
    }

    same('as made');
    for (var i = 0; i < 1000; i++) {
      final row = random.nextInt(single.length);
      single.deleteRow(row);
      pooled.deleteRow(row);
    }
    same('after deletes');
  });

  test('pooled sorts match one core exactly and keep their totals', () {
    final pooled = DataFrame.of(data(45), workers: pool, tracked: [x]);
    final single = DataFrame.of(data(45), tracked: [x]);
    void same(String reason) {
      for (final keys in [
        [word.asc],
        [x.desc.nullsFirst, n.asc],
        [day.asc, at.desc],
        [flag.asc, word.desc],
      ]) {
        final a = pooled.sort(keys);
        final b = single.sort(keys);
        for (final column in [n, x, word, flag, day, at]) {
          expect(a.values(column), equals(b.values(column)),
              reason: '$reason, $keys, ${column.name}');
        }
        expect(a.sum(x), equals(b.sum(x)), reason: '$reason, $keys, sum');
        expect(a.max(n), equals(b.max(n)), reason: '$reason, $keys, max');
        // the sorted copy is an ordinary table: edits keep totals current
        a.set(x, 0, 1000.0);
        b.set(x, 0, 1000.0);
        expect(a.sum(x), equals(b.sum(x)), reason: '$reason, $keys, edit');
      }
    }

    same('as made');
    final random = Random(46);
    for (var i = 0; i < 1000; i++) {
      final row = random.nextInt(single.length);
      single.deleteRow(row);
      pooled.deleteRow(row);
    }
    same('after deletes');
  });

  test('a closed pool leaves tables on one core', () async {
    final spare = await WorkerPool.start(2);
    final pooled = DataFrame.of(data(4), workers: spare);
    final expected = DataFrame.of(data(4)).filter(n.gt(0)).length;
    expect(pooled.filter(n.gt(0)).length, equals(expected));
    await spare.close();
    expect(pooled.filter(n.gt(0)).length, equals(expected));
  });

  test('bytes columns: pooled filters, sorts, groups and joins match one core',
      () {
    final key = Column.bytes('key').nullable;
    final random = Random(7);
    final columns = [
      n.of([for (var i = 0; i < rows; i++) random.nextInt(1000)]),
      key.of([
        for (var i = 0; i < rows; i++)
          random.nextInt(9) == 0
              ? null
              : Uint8List.fromList([
                  for (var b = random.nextInt(5); b > 0; b--) random.nextInt(4)
                ]),
      ]),
    ];
    final single = DataFrame.of(columns);
    final pooled = DataFrame.of(columns, workers: pool);
    final total = n.sum();
    final lookup = DataFrame.of([
      key.of([
        Uint8List(0),
        Uint8List.fromList([1, 2]),
        null
      ]),
      Column.ints('tag').of([1, 2, 3]),
    ]);
    for (final frame in [single, pooled]) {
      expect(frame.filter(key.eq(Uint8List.fromList([3]))).length,
          single.filter(key.eq(Uint8List.fromList([3]))).length);
    }
    expect(pooled.filter(n.gt(500)).values(key),
        equals(single.filter(n.gt(500)).values(key)));
    expect(pooled.sort([key.asc, n.asc]).values(key),
        equals(single.sort([key.asc, n.asc]).values(key)));
    expect(pooled.sort([key.asc, n.asc]).values(n),
        equals(single.sort([key.asc, n.asc]).values(n)));
    final a = pooled.groupBy([key]).agg([total]).sort([key.asc]);
    final b = single.groupBy([key]).agg([total]).sort([key.asc]);
    expect(a.values(key), equals(b.values(key)));
    expect(a.values(total.column), equals(b.values(total.column)));
    final tag = Column.ints('tag').nullable;
    expect(pooled.join(lookup, on: [key]).values(tag),
        equals(single.join(lookup, on: [key]).values(tag)));
    expect(pooled.join(lookup, on: [key]).values(key),
        equals(single.join(lookup, on: [key]).values(key)));
  });
}
