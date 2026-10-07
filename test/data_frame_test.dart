import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

final id = Column.ints('id');
final value = Column.ints('value');
final name = Column.strings('name');
final label = Column.strings('label');

void main() {
  group('DataFrame', () {
    test('stores existing series and supports fast string filtering and sums',
        () {
      final decimal = Column.floats('decimal');
      final frame = DataFrame.fromSeries({
        name:
            Series.fromStrings('name', ['alpha', 'beta', 'alphabet', 'gamma']),
        decimal: Series.fromFloats('decimal', [1, 2, 3, 4]),
        value: Series.fromInts('value', [10, 20, 30, 40]),
      });

      expect(frame.toSeries(name), isA<StringSeries>());
      expect(frame.sum(decimal), equals(10.0));
      expect(frame.sum(value), equals(100));

      final filtered = frame.filter((c) => c(name).contains('alpha'));
      expect(filtered.length, equals(2));
      expect(filtered.column(name).toList(), equals(['alpha', 'alphabet']));
      expect(filtered.sum(value), equals(40));
    });

    test('materialized filters preserve typed columns and update extrema', () {
      final decimal = Column.floats('decimal');
      final frame = DataFrame.of([
        label.of(['hit-one', 'miss', 'hit-two', 'hit-three']),
        value.of([5, 100, 2, 9]),
        decimal.of([1.25, 8.5, 3.75, 9.0]),
      ], chunkSize: 2);

      final filtered = frame.filter((c) => c(label).contains('hit'));

      expect(
          filtered.column(label).toList(), ['hit-one', 'hit-two', 'hit-three']);
      expect(filtered.toSeries(value), isA<IntSeries>());
      expect(filtered.toSeries(decimal), isA<FloatSeries>());
      expect(filtered.sum(value), 16);
      expect(filtered.min(value), 2);
      expect(filtered.max(value), 9);

      filtered.deleteRow(1);
      expect(filtered.sum(value), 14);
      expect(filtered.min(value), 5);
      expect(filtered.max(value), 9);
    });

    test('views use row pointers and can be materialized', () {
      final frame = DataFrame.of([
        label.of(['hit-a', 'skip', 'hit-b', 'hit-c']),
        value.of([3, 50, 4, 7]),
      ], chunkSize: 2);

      final view = frame
          .view((c) => c(label).contains('hit'))
          .filter((c) => c(label).contains('-b'));

      expect(view.length, 1);
      expect(view.column(value).toList(), [4]);
      expect(view.sum(value), 4);
      expect(view.mean(value), 4);
      expect(view.rowAt(0), {'label': 'hit-b', 'value': 4});
      expect(view.get(label, 0), 'hit-b');

      frame.compact();
      expect(view.column(label).toList(), ['hit-b']);
      final materialized = view.materialize();
      expect(materialized.column(label).toList(), ['hit-b']);
      expect(materialized.column(value).toList(), [4]);
      expect(materialized.toSeries(value), isA<IntSeries>());
    });

    test('shares existing series and observes later series mutations', () {
      final ids = Series.fromInts('id', [1, 2]);
      final frame = DataFrame.fromSeries({id: ids});

      ids.tensor[0] = 9;

      expect(frame.column(id).toList(), equals([9, 2]));
      expect(frame.sum(id), equals(11));
      expect(frame.min(id), equals(2));
    });

    test('fromSeries checks series against their columns', () {
      expect(
        () => DataFrame.fromSeries({
          id: Series.fromStrings('id', ['a'])
        }),
        throwsArgumentError,
      );
      expect(
        () => DataFrame.fromSeries({
          id: Series.fromInts('id', [1, null])
        }),
        throwsArgumentError,
      );
      expect(
        DataFrame.fromSeries({
          id.nullable: Series.fromInts('id', [1, null])
        }).length,
        equals(2),
      );
    });

    test('aggregates chunk series and excludes deleted rows', () {
      final frame = DataFrame.of([
        value.of([1, 2, 3, 4, 5]),
        label.of(['a', 'b', 'a', 'b', 'a']),
      ], chunkSize: 2);

      frame.deleteRow(0);
      frame.deleteRow(1);

      expect(frame.sum(value), equals(11));
      final matchMask = frame.mask((c) => c(label).contains('a'));
      expect(matchMask.toList(), equals([false, false, true]));
      expect(frame.filter((c) => c(label).contains('b')).column(value).toList(),
          equals([2, 4]));
    });

    test('caches numeric aggregates across appends, deletes, and compaction',
        () {
      final frame = DataFrame.of([
        value.of([8, 2, 5])
      ], chunkSize: 2);

      expect(frame.sum(value), equals(15));
      expect(frame.count(value), equals(3));
      expect(frame.min(value), equals(2));
      expect(frame.max(value), equals(8));
      expect(frame.mean(value), closeTo(5, 1e-12));

      frame.add((row) => row.set(value, 1));
      expect(frame.sum(value), equals(16));
      expect(frame.count(value), equals(4));
      expect(frame.min(value), equals(1));
      expect(frame.max(value), equals(8));
      expect(frame.mean(value), equals(4));

      frame.deleteRow(3);
      expect(frame.sum(value), equals(15));
      expect(frame.count(value), equals(3));
      expect(frame.min(value), equals(2));
      expect(frame.max(value), equals(8));
      expect(frame.mean(value), equals(5));

      frame.deleteRow(0);
      expect(frame.sum(value), equals(7));
      expect(frame.count(value), equals(2));
      expect(frame.min(value), equals(2));
      expect(frame.max(value), equals(5));
      expect(frame.mean(value), equals(3.5));

      frame.compact();
      expect(frame.sum(value), equals(7));
      expect(frame.count(value), equals(2));
      expect(frame.min(value), equals(2));
      expect(frame.max(value), equals(5));
      expect(frame.mean(value), equals(3.5));
    });

    test('cached aggregates merge on concat and empty extrema are null', () {
      final left = DataFrame.of([
        value.of([1, 9])
      ]);
      final right = DataFrame.of([
        value.of([3, 7])
      ]);
      right.deleteRow(0);

      final joined = left.concat(right);
      expect(joined.sum(value), equals(17));
      expect(joined.count(value), equals(3));
      expect(joined.min(value), equals(1));
      expect(joined.max(value), equals(9));
      expect(joined.mean(value), closeTo(17 / 3, 1e-10));

      final empty = DataFrame([value]);
      expect(empty.sum(value), isZero);
      expect(empty.count(value), isZero);
      expect(empty.min(value), isNull);
      expect(empty.max(value), isNull);
      expect(empty.mean(value), isNull);
    });

    test('extrema frequencies retain duplicate values after deletion', () {
      final frame = DataFrame.of([
        value.of([2, 2, 5]),
      ]);

      frame.deleteRow(0);
      expect(frame.min(value), equals(2));
      expect(frame.max(value), equals(5));
      frame.deleteRow(0);
      expect(frame.min(value), equals(5));
      expect(frame.max(value), equals(5));
      expect(frame.mean(value), equals(5));
    });

    test('recomputes aggregates safely for non-finite numeric values', () {
      final decimal = Column.doubles('decimal');
      final frame = DataFrame.of([
        decimal.of([double.infinity, 1.0]),
      ]);

      frame.deleteRow(0);
      expect(frame.sum(decimal), equals(1.0));
      expect(frame.count(decimal), equals(1));
      expect(frame.min(decimal), equals(1.0));
      expect(frame.max(decimal), equals(1.0));
      expect(frame.mean(decimal), equals(1));
    });

    test('reads columns lazily and appends rows', () {
      final frame = DataFrame.of([
        id.of([1, 2]),
        name.of(['alpha', 'beta']),
      ], chunkSize: 2);

      expect(frame.length, equals(2));
      expect(frame.column(name)[1], equals('beta'));
      expect(frame.get(id, 1), equals(2));
      expect(frame.rowAt(0), equals({'id': 1, 'name': 'alpha'}));

      frame.add((row) => row
        ..set(id, 3)
        ..set(name, 'gamma'));

      expect(frame.length, equals(3));
      expect(frame.column(id).toList(), equals([1, 2, 3]));
      expect(frame.rowAt(2), equals({'id': 3, 'name': 'gamma'}));
    });

    test('buffers appended rows by column and flushes in order', () {
      final frame = DataFrame([id, name], chunkSize: 3);
      for (final (rowId, rowName) in [
        (1, 'alpha'),
        (2, 'beta'),
        (3, 'gamma')
      ]) {
        frame.add((row) => row
          ..set(id, rowId)
          ..set(name, rowName));
      }

      expect(frame.physicalLength, 3);
      expect(frame.physicalChunkCount, 1);
      expect(frame.column(id).toList(), [1, 2, 3]);
      expect(frame.column(name).toList(), ['alpha', 'beta', 'gamma']);
      expect(frame.physicalChunkCount, 1);
    });

    test('a rejected row leaves no trace', () {
      final frame = DataFrame([id, name], chunkSize: 4);
      frame.add((row) => row
        ..set(id, 1)
        ..set(name, 'alpha'));

      expect(() => frame.add((row) => row.set(id, 2)), throwsArgumentError);
      expect(
        () => frame.add((row) => row
          ..set(name, 'big')
          ..set(id, 5000000000)),
        throwsArgumentError,
      );

      frame.add((row) => row
        ..set(id, 3)
        ..set(name, 'gamma'));
      expect(frame.column(id).toList(), equals([1, 3]));
      expect(frame.column(name).toList(), equals(['alpha', 'gamma']));
    });

    test('appends, matches regular expressions, and reuses conditions', () {
      final frame = DataFrame([id, name], chunkSize: 2);
      for (final (rowId, rowName) in [
        (1, 'alpha'),
        (2, 'beta'),
        (3, 'gamma')
      ]) {
        frame.add((row) => row
          ..set(id, rowId)
          ..set(name, rowName));
      }
      frame.deleteRow(1);
      for (final (rowId, rowName) in [(4, 'delta'), (5, 'omega')]) {
        frame.add((row) => row
          ..set(id, rowId)
          ..set(name, rowName));
      }

      Condition startsWithAgd(Columns c) =>
          c(name).contains(RegExp(r'^(a|g|d)'));
      expect(
        frame.mask(startsWithAgd).toList(),
        equals([true, true, true, false]),
      );
      expect(
        frame.filter(startsWithAgd).rowAt(2),
        equals({'id': 4, 'name': 'delta'}),
      );
      expect(
        frame.filter((c) => c(name).contains(RegExp(r'^o'))).rowAt(0),
        equals({'id': 5, 'name': 'omega'}),
      );
    });

    test('rejects unknown and mistyped column handles', () {
      final frame = DataFrame.of([
        id.of([1, 2]),
        name.of(['alpha', 'beta']),
      ]);

      expect(() => frame.filter((c) => c(Column.ints('missing')).eq(1)),
          throwsArgumentError);
      expect(() => frame.sum(Column.longs('id')), throwsArgumentError);
      expect(() => frame.column(Column.strings('id')), throwsArgumentError);
      expect(() => frame.add((row) => row.set(Column.ints('missing'), 1)),
          throwsArgumentError);
    });

    test('empty filtered frames keep their schema and zero totals', () {
      final frame = DataFrame.of([
        id.of([1, 2]),
        name.of(['alpha', 'beta']),
      ]);

      final empty = frame.filter((c) => c(name).contains('missing'));

      expect(empty.length, isZero);
      expect(empty.schema.toString(), equals('{id: int, name: String}'));
      expect(empty.sum(id), equals(0));
    });

    test('deletes rows lazily and compacts on request', () {
      final letter = Column.strings('letter');
      final frame = DataFrame.of([
        id.of([1, 2, 3, 4]),
        letter.of(['a', 'b', 'c', 'd']),
      ], chunkSize: 2);

      frame.deleteRow(1);
      expect(frame.length, equals(3));
      expect(frame.physicalLength, equals(4));
      expect(frame.column(id).toList(), equals([1, 3, 4]));

      frame.compact();
      expect(frame.length, equals(3));
      expect(frame.physicalLength, equals(3));
      expect(frame.column(letter).toList(), equals(['a', 'c', 'd']));
    });

    test('concatenates by sharing sealed chunks without aliasing mutations',
        () {
      final letter = Column.strings('letter');
      final left = DataFrame.of([
        id.of([1, 2]),
        letter.of(['a', 'b']),
      ], chunkSize: 4);
      final right = DataFrame.of([
        letter.of(['c']),
        id.of([3]),
      ], chunkSize: 4);

      final joined = left.concat(right);
      left.add((row) => row
        ..set(id, 4)
        ..set(letter, 'd'));
      right.deleteRow(0);

      expect(joined.column(id).toList(), equals([1, 2, 3]));
      expect(left.column(id).toList(), equals([1, 2, 4]));
      expect(right.column(id).toList(), isEmpty);
    });

    test('self-concatenation keeps repeated rows independently deletable', () {
      final frame = DataFrame.of([
        id.of([1, 2]),
      ]);
      frame.deleteRow(0);

      final doubled = frame.concat(frame);
      expect(doubled.length, equals(2));
      expect(doubled.column(id).toList(), equals([2, 2]));

      doubled.deleteRow(0);
      expect(doubled.column(id).toList(), equals([2]));
      expect(frame.column(id).toList(), equals([2]));
    });

    test('copies existing delete markers when concatenating', () {
      final left = DataFrame.of([
        id.of([1, 2]),
      ]);
      final right = DataFrame.of([
        id.of([3, 4]),
      ]);
      left.deleteRow(0);
      right.deleteRow(1);

      final joined = left.concat(right);
      expect(joined.column(id).toList(), equals([2, 3]));

      joined.deleteRow(0);
      expect(joined.column(id).toList(), equals([3]));
      expect(left.column(id).toList(), equals([2]));
      expect(right.column(id).toList(), equals([3]));
    });

    test('validates schemas and delete indices', () {
      final frame = DataFrame([id, value]);

      expect(() => frame.add((row) => row.set(id, 1)), throwsArgumentError);
      expect(
        () => frame.concat(DataFrame([id, Column.ints('other')])),
        throwsArgumentError,
      );
      expect(
        () => frame.concat(DataFrame([id, Column.longs('value')])),
        throwsArgumentError,
      );
      expect(() => frame.deleteRow(0), throwsRangeError);
      expect(
          () => DataFrame.of([
                id.of([1]),
                value.of([1, 2])
              ]),
          throwsArgumentError);
      expect(() => DataFrame([id, Column.strings('id')]), throwsArgumentError);
      expect(() => DataFrame([]), throwsArgumentError);
      expect(() => Column.ints(''), throwsArgumentError);
    });

    test('shows its schema', () {
      final frame = DataFrame([
        id,
        Column.longs('ts'),
        Column.doubles('price'),
        Column.strings('email').nullable,
        Column.bools('active'),
      ]);
      expect(
        frame.schema.toString(),
        equals('{id: int, ts: long, price: double, email: String?, '
            'active: bool}'),
      );
      expect(frame.schema['email'], equals(Column.strings('email').nullable));
      expect(
          frame.schema.names, equals(['id', 'ts', 'price', 'email', 'active']));
    });
  });
}
