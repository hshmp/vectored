@TestOn('vm')
@Tags(['pool'])
library;

import 'dart:math';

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

  test('a closed pool leaves tables on one core', () async {
    final spare = await WorkerPool.start(2);
    final pooled = DataFrame.of(data(4), workers: spare);
    final expected = DataFrame.of(data(4)).filter(n.gt(0)).length;
    expect(pooled.filter(n.gt(0)).length, equals(expected));
    await spare.close();
    expect(pooled.filter(n.gt(0)).length, equals(expected));
  });
}
