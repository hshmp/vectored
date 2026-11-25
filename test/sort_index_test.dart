import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

final id = Column.ints('id');
final n = Column.ints('n').nullable;
final ts = Column.longs('ts');
final f = Column.floats('f');
final d = Column.doubles('d').nullable;
final s = Column.strings('s').nullable;
final b = Column.bools('b');

const _prefixes = ['', 'shared-prefix-', 'zürich-', 'a', 'B'];

Map<String, Object?> _row(Random random, int i) => {
      'id': i,
      'n': random.nextInt(8) == 0 ? null : random.nextInt(40) - 20,
      'ts': 1700000000000 + random.nextInt(1000) * (random.nextBool() ? 1 : -1),
      'f': (random.nextInt(50) - 25) * 0.5,
      'd': random.nextInt(9) == 0
          ? null
          : [
              -0.0,
              0.0,
              -1.5,
              2.25,
              double.nan,
              1e300,
              -1e300
            ][random.nextInt(7)],
      's': random.nextInt(10) == 0
          ? null
          : '${_prefixes[random.nextInt(_prefixes.length)]}${random.nextInt(30)}',
      'b': random.nextBool(),
    };

DataFrame _frame(List<Map<String, Object?>> rows, {int chunkSize = 64}) {
  final frame = DataFrame([id, n, ts, f, d, s, b], chunkSize: chunkSize);
  for (final row in rows) {
    frame.add((r) => r
      ..set(id, row['id'] as int)
      ..set(n, row['n'] as int?)
      ..set(ts, row['ts'] as int)
      ..set(f, row['f'] as double)
      ..set(d, row['d'] as double?)
      ..set(s, row['s'] as String?)
      ..set(b, row['b'] as bool));
  }
  return frame;
}

/// Reference ordering of one value pair, matching the engine's rules:
/// nulls last (or first), NaN after every number, -0.0 equal to 0.0, text
/// by UTF-8 bytes.
int _compareValues(Object? a, Object? b, SortKey key) {
  if (a == null || b == null) {
    if (a == null && b == null) return 0;
    return (a == null) == key.placesNullsFirst ? -1 : 1;
  }
  int order;
  if (a is double && b is double) {
    if (a.isNaN || b.isNaN) {
      order = a.isNaN && b.isNaN ? 0 : (a.isNaN ? 1 : -1);
    } else {
      order = a == b ? 0 : (a < b ? -1 : 1);
    }
  } else if (a is String && b is String) {
    order = _compareUtf8(a, b);
  } else if (a is bool && b is bool) {
    order = a == b ? 0 : (a ? 1 : -1);
  } else {
    order = (a as Comparable).compareTo(b);
  }
  return key.descending ? -order : order;
}

int _compareUtf8(String a, String b) {
  final x = a.codeUnits.isEmpty ? <int>[] : _utf8(a);
  final y = b.codeUnits.isEmpty ? <int>[] : _utf8(b);
  for (var i = 0; i < x.length && i < y.length; i++) {
    if (x[i] != y[i]) return x[i] - y[i];
  }
  return x.length - y.length;
}

List<int> _utf8(String text) =>
    [for (final rune in text.runes) ..._encodeRune(rune)];

List<int> _encodeRune(int rune) {
  if (rune < 0x80) return [rune];
  if (rune < 0x800) return [0xC0 | (rune >> 6), 0x80 | (rune & 0x3F)];
  if (rune < 0x10000) {
    return [
      0xE0 | (rune >> 12),
      0x80 | ((rune >> 6) & 0x3F),
      0x80 | (rune & 0x3F)
    ];
  }
  return [
    0xF0 | (rune >> 18),
    0x80 | ((rune >> 12) & 0x3F),
    0x80 | ((rune >> 6) & 0x3F),
    0x80 | (rune & 0x3F)
  ];
}

List<Map<String, Object?>> _referenceSort(
    List<Map<String, Object?>> rows, List<SortKey> keys) {
  final indexed = [for (var i = 0; i < rows.length; i++) (i, rows[i])];
  indexed.sort((x, y) {
    for (final key in keys) {
      final order =
          _compareValues(x.$2[key.source.name], y.$2[key.source.name], key);
      if (order != 0) return order;
    }
    return x.$1 - y.$1; // stable
  });
  return [for (final (_, row) in indexed) row];
}

void main() {
  group('sort', () {
    final random = Random(5);
    final rows = [for (var i = 0; i < 700; i++) _row(random, i)];

    for (final keys in [
      [n.asc],
      [n.desc],
      [n.asc.nullsFirst],
      [ts.desc],
      [f.asc],
      [d.asc],
      [d.desc.nullsFirst],
      [s.asc],
      [s.desc],
      [b.asc, n.desc],
      [s.asc, f.desc, ts.asc],
      [f.asc, s.desc.nullsFirst],
    ]) {
      test('matches a stable reference sort by $keys', () {
        final frame = _frame(rows);
        final sorted = frame.sort(keys);
        final expected = _referenceSort(rows, keys);
        expect(sorted.column(id).toList(),
            equals([for (final row in expected) row['id']]));
        expect(sorted.length, equals(rows.length));
      });
    }

    test('text sharing very long prefixes sorts by full content', () {
      final random = Random(2);
      final long = 'x' * 70; // past the 64-byte radix depth
      final words = [
        for (var i = 0; i < 400; i++)
          [
            'customer-${random.nextInt(50)}',
            '$long${random.nextInt(20)}',
            '$long${random.nextInt(20)}-tail',
            'same',
            'sam',
            '',
            'ünïcode-${random.nextInt(5)}',
          ][random.nextInt(7)],
      ];
      final word = Column.strings('word');
      final frame = DataFrame.of([
        id.of([for (var i = 0; i < words.length; i++) i]),
        word.of(words),
      ], chunkSize: 37);
      for (final key in [word.asc, word.desc]) {
        final rows = [
          for (var i = 0; i < words.length; i++) {'id': i, 'word': words[i]}
        ];
        expect(
            frame.sort([key]).column(id).toList(),
            equals([
              for (final row in _referenceSort(rows, [key])) row['id']
            ]),
            reason: '$key');
      }
      expect(frame.index(word).ordered().column(word).toList(),
          equals(frame.sort([word.asc]).column(word).toList()));
    });

    test('large runs of text ending at slice edges sort by full content', () {
      // thousands of rows over few keys, so ties form runs too long for
      // comparisons; keys end just before, at and after 8 and 16 bytes
      final random = Random(9);
      final stems = [
        'abcdefg', 'abcdefgh', 'abcdefghi', //
        'abcdefghijklmno', 'abcdefghijklmnop', 'abcdefghijklmnopq',
        'abcdefgh\u0000', 'abcdefgh\u0000\u0000x',
      ];
      final words = [
        for (var i = 0; i < 6000; i++)
          random.nextInt(25) == 0
              ? null
              : '${stems[random.nextInt(stems.length)]}'
                  '${random.nextBool() ? '' : random.nextInt(3)}',
      ];
      final word = Column.strings('word').nullable;
      final frame = DataFrame.of([
        id.of([for (var i = 0; i < words.length; i++) i]),
        word.of(words),
      ], chunkSize: 512);
      final rows = [
        for (var i = 0; i < words.length; i++) {'id': i, 'word': words[i]}
      ];
      for (final key in [word.asc, word.desc, word.asc.nullsFirst]) {
        expect(
            frame.sort([key]).column(id).toList(),
            equals([
              for (final row in _referenceSort(rows, [key])) row['id']
            ]),
            reason: '$key');
      }
    });

    test('top matches the head of the full sort', () {
      final frame = _frame(rows);
      for (final keys in [
        [n.desc],
        [s.asc, ts.desc],
        [d.asc.nullsFirst]
      ]) {
        final expected = frame.sort(keys).column(id).toList();
        for (final count in [0, 1, 7, 100, 700, 900]) {
          expect(frame.top(count, keys).column(id).toList(),
              equals(expected.take(count).toList()),
              reason: '$keys top $count');
        }
      }
    });

    test('sorts only live rows and keeps running totals', () {
      final frame = _frame(rows.take(100).toList(), chunkSize: 16);
      for (var i = 0; i < 30; i++) {
        frame.deleteRow(i * 2);
      }
      final live = frame.column(id).toList();
      final sorted = frame.sort([id.desc]);
      expect(sorted.column(id).toList(), equals(live.reversed.toList()));
      expect(sorted.sum(f), equals(frame.sum(f)));
      expect(sorted.min(ts), equals(frame.min(ts)));
      expect(sorted.schema.toString(), equals(frame.schema.toString()));
    });

    test('rejects empty and foreign keys', () {
      final frame = _frame(rows.take(3).toList());
      expect(() => frame.sort([]), throwsArgumentError);
      expect(() => frame.sort([Column.ints('nope').asc]), throwsArgumentError);
      expect(() => frame.top(-1, [id.asc]), throwsRangeError);
    });
  });

  group('index', () {
    List<int> idsOf(DataFrameView view) => view.column(id).toList();

    List<int> expectedOrder(
        List<Map<String, Object?>> rows, Column<Object?> column,
        {bool descending = false}) {
      final present = rows.where((row) => row[column.name] != null).toList();
      final key = descending ? column.desc : column.asc;
      return [
        for (final row in _referenceSort(present, [key])) row['id'] as int
      ];
    }

    test('stays correct through adds, deletes, compaction and new columns', () {
      final random = Random(9);
      final rows = [for (var i = 0; i < 300; i++) _row(random, i)];
      final frame = _frame(rows, chunkSize: 32);
      final indexes = {
        for (final column in [n, ts, f, d, s, b]) column: frame.index(column)
      };
      var next = rows.length;

      for (var step = 0; step < 1500; step++) {
        final action = random.nextInt(10);
        if (action < 5) {
          final row = _row(random, next++);
          frame.add((r) => r
            ..set(id, row['id'] as int)
            ..set(n, row['n'] as int?)
            ..set(ts, row['ts'] as int)
            ..set(f, row['f'] as double)
            ..set(d, row['d'] as double?)
            ..set(s, row['s'] as String?)
            ..set(b, row['b'] as bool));
          rows.add(row);
        } else if (action < 9 && rows.isNotEmpty) {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        } else if (step % 7 == 0) {
          frame.compact();
        }

        if (step % 97 == 0) {
          for (final MapEntry(key: column, value: index) in indexes.entries) {
            expect(idsOf(index.ordered()), equals(expectedOrder(rows, column)),
                reason: '${column.name} at step $step');
          }
        }
      }

      frame.addColumn(Column.ints('extra'), 7);
      for (final MapEntry(key: column, value: index) in indexes.entries) {
        expect(idsOf(index.ordered(descending: true)),
            equals(expectedOrder(rows, column, descending: true)),
            reason: '${column.name} descending');
        expect(index.ordered().rowAt(0)['extra'], equals(7));
      }
    });

    test('stays correct through bursts of edits between queries', () {
      // few distinct values, so ties run long; bursts big and small, so
      // new entries settle by insertion, by sorting and by merging
      final random = Random(31);
      Map<String, Object?> row(int i) => {
            'id': i,
            'n': random.nextInt(9) == 0 ? null : random.nextInt(12),
            's': random.nextInt(9) == 0
                ? null
                : '${_prefixes[random.nextInt(_prefixes.length)]}'
                    '${random.nextInt(6)}',
          };
      final rows = [for (var i = 0; i < 2000; i++) row(i)];
      final frame = DataFrame.of([
        id.of([for (final r in rows) r['id'] as int]),
        n.of([for (final r in rows) r['n'] as int?]),
        s.of([for (final r in rows) r['s'] as String?]),
      ], chunkSize: 64);
      final byN = frame.index(n);
      final byS = frame.index(s);
      var next = rows.length;

      void check(String reason) {
        for (final (column, index) in [(n, byN), (s, byS)]) {
          final ascending = expectedOrder(rows, column);
          final descending = expectedOrder(rows, column, descending: true);
          expect(idsOf(index.ordered()), equals(ascending),
              reason: '${column.name} $reason');
          expect(idsOf(index.ordered(descending: true)), equals(descending),
              reason: '${column.name} descending $reason');
          expect(idsOf(index.lowest(7)), equals(ascending.take(7)),
              reason: '${column.name} lowest $reason');
          expect(idsOf(index.highest(7)), equals(descending.take(7)),
              reason: '${column.name} highest $reason');
        }
        final inRange = [
          for (final r in rows)
            if (r['n'] case final int value when value >= 3 && value <= 7) r
        ];
        expect(idsOf(byN.between(3, 7)), equals(expectedOrder(inRange, n)),
            reason: 'between $reason');
      }

      check('as made');
      for (var round = 0; round < 40; round++) {
        final burst = [1, 3, 40, 300, 700][random.nextInt(5)];
        for (var step = 0; step < burst; step++) {
          final action = random.nextInt(20);
          if (action < 15) {
            final at = random.nextInt(rows.length);
            final fresh = row(0);
            if (random.nextBool()) {
              frame.set(n, at, fresh['n'] as int?);
              rows[at]['n'] = fresh['n'];
            } else {
              frame.set(s, at, fresh['s'] as String?);
              rows[at]['s'] = fresh['s'];
            }
          } else if (action < 18) {
            final added = row(next++);
            frame.add((r) => r
              ..set(id, added['id'] as int)
              ..set(n, added['n'] as int?)
              ..set(s, added['s'] as String?));
            rows.add(added);
          } else {
            final at = random.nextInt(rows.length);
            frame.deleteRow(at);
            rows.removeAt(at);
          }
        }
        check('after round $round of $burst');
      }
    });

    test('lowest, highest and between answer from the index', () {
      final price = Column.doubles('price');
      final name = Column.strings('name');
      final frame = DataFrame.of([
        id.of([1, 2, 3, 4, 5, 6]),
        price.of([9.5, 1.0, 4.25, 4.25, 20.0, -3.0]),
        name.of(
            ['pear', 'apple', 'fig', 'banana-split-long', 'banana', 'kiwi']),
      ]);
      final byPrice = frame.index(price);
      expect(idsOf(byPrice.lowest(3)), equals([6, 2, 3]));
      expect(idsOf(byPrice.highest(2)), equals([5, 1]));
      expect(idsOf(byPrice.between(1.0, 9.5)), equals([2, 3, 4, 1]));
      expect(idsOf(byPrice.between(4.3, 9.0)), isEmpty);

      final byName = frame.index(name);
      expect(
          byName.ordered().column(name).toList(),
          equals(
              ['apple', 'banana', 'banana-split-long', 'fig', 'kiwi', 'pear']));
      expect(byName.between('banana', 'fig').column(name).toList(),
          equals(['banana', 'banana-split-long', 'fig']));
      expect(byName.between('bananaz', 'f').column(name).toList(), isEmpty);
      expect(identical(frame.index(price), byPrice), isTrue);

      frame.add((r) => r
        ..set(id, 7)
        ..set(price, 0.5)
        ..set(name, 'cherry'));
      frame.deleteRow(1); // apple
      expect(idsOf(byPrice.lowest(3)), equals([6, 7, 3]));
      expect(byName.lowest(2).column(name).toList(),
          equals(['banana', 'banana-split-long']));
    });

    test('is dropped with its column and refused on shared series', () {
      final frame = DataFrame.of([
        id.of([3, 1, 2])
      ]);
      final idx = frame.index(id);
      expect(idsOf(idx.lowest(1)), equals([1]));
      frame.dropIndex(id);
      expect(identical(frame.index(id), idx), isFalse);

      final shared = DataFrame.fromSeries({
        id: Series.fromInts('id', [1])
      });
      expect(() => shared.index(id), throwsStateError);
      expect(() => frame.index(Column.ints('nope')), throwsArgumentError);
    });
  });

  group('tracking', () {
    final price = Column.doubles('price');
    final qty = Column.ints('qty');

    test('only listed columns keep running totals', () {
      final frame = DataFrame.of([
        price.of([1.5, 2.5, 4.0]),
        qty.of([3, 1, 2]),
      ], tracked: [
        price
      ]);
      expect(frame.isTracked(price), isTrue);
      expect(frame.isTracked(qty), isFalse);
      // untracked columns still answer, by scanning
      expect(frame.sum(qty), equals(6));
      expect(frame.max(qty), equals(3));
      frame.deleteRow(0);
      expect(frame.sum(price), equals(6.5));
      expect(frame.min(qty), equals(1));
      expect(frame.mean(qty), equals(1.5));
    });

    test('tracking can start and stop at any time', () {
      final frame = DataFrame([price, qty], tracked: []);
      for (var i = 0; i < 10; i++) {
        frame.add((r) => r
          ..set(price, i * 1.0)
          ..set(qty, i));
      }
      frame.deleteRow(0);
      expect(frame.isTracked(qty), isFalse);
      frame.track(qty);
      expect(frame.isTracked(qty), isTrue);
      expect(frame.sum(qty), equals(45));
      frame.add((r) => r
        ..set(price, 1.0)
        ..set(qty, 100));
      expect(frame.max(qty), equals(100));
      expect(frame.count(qty), equals(10));
      frame.untrack(qty);
      expect(frame.isTracked(qty), isFalse);
      expect(frame.sum(qty), equals(145));
    });

    test('derived frames keep the tracking choice', () {
      final frame = DataFrame.of([
        price.of([1.0, 2.0]),
        qty.of([1, 2]),
      ], tracked: [
        qty
      ]);
      expect(frame.filter(qty.gt(0)).isTracked(price), isFalse);
      expect(frame.sort([qty.desc]).isTracked(qty), isTrue);
      expect(frame.concat(frame).isTracked(qty), isTrue);
      final added = frame.addColumn(Column.ints('extra'), 1, track: false);
      expect(frame.isTracked(added), isFalse);
      expect(frame.sum(added), equals(2));
    });

    test('rejects tracking on shared series and foreign columns', () {
      final shared = DataFrame.fromSeries({
        qty: Series.fromInts('qty', [1])
      });
      expect(() => shared.track(qty), throwsStateError);
      expect(() => DataFrame([qty], tracked: [Column.ints('nope')]),
          throwsArgumentError);
    });
  });
}
