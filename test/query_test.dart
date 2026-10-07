import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  group('Bitset', () {
    test('sets, counts and lists flags across word boundaries', () {
      final bits = Bitset(70)
        ..set(0)
        ..set(31)
        ..set(32)
        ..set(69);
      expect(bits.count, equals(4));
      expect(bits.toIndices(), equals([0, 31, 32, 69]));
      expect(bits.indices.toList(), equals([0, 31, 32, 69]));
      expect(bits[31], isTrue);
      expect(bits[33], isFalse);
      bits.clear(31);
      expect(bits.count, equals(3));
    });

    test('invert keeps unused tail bits clear', () {
      final bits = Bitset(5)..set(1);
      expect((~bits).toIndices(), equals([0, 2, 3, 4]));
      expect(Bitset.filled(33, true).count, equals(33));
    });

    test('finds the nth cleared flag across words', () {
      final bits = Bitset(100);
      for (var i = 0; i < 100; i += 3) {
        bits.set(i);
      }
      final cleared = [
        for (var i = 0; i < 100; i++)
          if (!bits[i]) i
      ];
      for (var n = 0; n < cleared.length; n++) {
        expect(bits.nthClear(n), equals(cleared[n]));
      }
      expect(() => bits.nthClear(cleared.length), throwsRangeError);
    });

    test('copies a prefix with a clean tail', () {
      final bits = Bitset.filled(70, true);
      final head = bits.prefix(33);
      expect(head.length, equals(33));
      expect(head.count, equals(33));
      expect(bits.prefix(0).count, isZero);
    });

    test('combines with and, or and andNot', () {
      final a = Bitset.fromBools([true, true, false, false]);
      final b = Bitset.fromBools([true, false, true, false]);
      expect((a & b).toList(), equals([true, false, false, false]));
      expect((a | b).toList(), equals([true, true, true, false]));
      expect(a.copy().andNot(b).toList(), equals([false, true, false, false]));
      expect(() => a.and(Bitset(3)), throwsArgumentError);
    });
  });

  group('row lookup', () {
    test('every read path agrees with a list under random edits', () {
      final v = Column.ints('v');
      final random = Random(7);
      final reference = [for (var i = 0; i < 500; i++) i];
      final frame = DataFrame.of([v.of(reference)], chunkSize: 37);
      for (var step = 0; step < 400; step++) {
        if (random.nextInt(3) == 0) {
          frame.add((row) => row.set(v, 1000 + step));
          reference.add(1000 + step);
        } else {
          final index = random.nextInt(reference.length);
          frame.deleteRow(index);
          reference.removeAt(index);
        }
      }

      expect(frame.length, equals(reference.length));
      expect(frame.column(v).toList(), equals(reference));
      for (var i = 0; i < reference.length; i += 7) {
        expect(frame.column(v)[i], equals(reference[i]));
        expect(frame.rowAt(i), equals({'v': reference[i]}));
      }
      frame.compact();
      expect(frame.column(v).toList(), equals(reference));
    });
  });

  group('nullable series', () {
    test('typed series keep nulls as flags', () {
      final ints = Series.fromInts('x', [1, null, 3]);
      expect(ints, isA<IntSeries>());
      expect(ints.nullCount, equals(1));
      expect(ints.valueAt(1), isNull);
      expect(ints.sum(), equals(4));
      expect(ints.mean(), equals(2.0));

      final floats = Series.fromFloats('y', [null, -2.5, 4.0]);
      expect(floats.bounds, equals((-2.5, 4.0)));
      expect((floats + Series.fromFloats('z', [1, 1, null])).nullCount, 2);

      final text = Series.fromStrings('s', ['a', null]);
      expect(text.data, equals(['a', null]));
      expect(text.take([1, 0]).data, equals([null, 'a']));
    });

    test('bool series pack flags and nulls', () {
      final flags = Series.fromBools('f', [true, null, false, true]);
      expect(flags.trueCount, equals(2));
      expect(flags.valueAt(1), isNull);
      expect(flags.take([3, 1]).valueAt(1), isNull);
    });

    test('frames store nullable columns as typed series', () {
      final n = Column.ints('n').nullable;
      final f = Column.bools('f').nullable;
      final s = Column.strings('s').nullable;
      final frame = DataFrame.of([
        n.of([1, null, 3]),
        f.of([true, null, false]),
        s.of(['a', 'b', null]),
      ]);
      expect(frame.toSeries(n), isA<IntSeries>());
      expect(frame.toSeries(f), isA<BoolSeries>());
      expect(frame.toSeries(s), isA<StringSeries>());
      expect(frame.column(n).toList(), equals([1, null, 3]));
      expect(frame.rowAt(1), equals({'n': null, 'f': null, 's': 'b'}));
      expect(frame.count(n), equals(2));
      expect(frame.mean(n), equals(2.0));
      expect(frame.min(n), equals(1));

      frame.deleteRow(1);
      expect(frame.sum(n), equals(4));
      frame.compact();
      expect(frame.column(s).toList(), equals(['a', null]));
    });

    test('unset nullable columns are stored as null', () {
      final n = Column.ints('n');
      final note = Column.strings('note').nullable;
      final frame = DataFrame([n, note]);
      frame.add((row) => row.set(n, 1));
      frame.add((row) => row
        ..set(n, 2)
        ..set(note, 'hi'));
      expect(frame.column(note).toList(), equals([null, 'hi']));
    });

    test('views skip nulls in totals', () {
      final tag = Column.strings('tag');
      final v = Column.ints('v').nullable;
      final frame = DataFrame.of([
        tag.of(['x', 'x', 'y']),
        v.of([2, null, 6]),
      ]);
      final view = frame.view((c) => c(tag).eq('x'));
      expect(view.sum(v), equals(2));
      expect(view.mean(v), equals(2.0));
      expect(view.column(v).toList(), equals([2, null]));
    });
  });

  group('conditions', () {
    final name = Column.strings('name').nullable;
    final age = Column.ints('age').nullable;
    final score = Column.floats('score');
    final admin = Column.bools('admin').nullable;
    late DataFrame people;

    setUp(() {
      people = DataFrame.of([
        name.of(['ada', 'grace', 'linus', 'barbara', null]),
        age.of([36, 45, 29, 52, null]),
        score.of([0.1, 0.5, 0.9, 0.3, 0.7]),
        admin.of([true, false, false, true, null]),
      ], chunkSize: 2);
    });

    List<String?> names(DataFrame frame) => frame.column(name).toList();

    test('text matching by literal, regex and anchors', () {
      expect(names(people.filter((c) => c(name).contains('a'))),
          equals(['ada', 'grace', 'barbara']));
      expect(names(people.filter((c) => c(name).contains(RegExp(r'a$')))),
          equals(['ada', 'barbara']));
      expect(names(people.filter((c) => c(name).startsWith('gr'))),
          equals(['grace']));
      expect(names(people.filter((c) => c(name).endsWith('us'))),
          equals(['linus']));
      expect(names(people.filter((c) => c(name).eq('ada'))), equals(['ada']));
    });

    test('a pattern variable swaps literal and regex search', () {
      List<String?> search(Pattern pattern) =>
          names(people.filter((c) => c(name).contains(pattern)));
      expect(search('ra'), equals(['grace', 'barbara']));
      expect(search(RegExp(r'^[gl]')), equals(['grace', 'linus']));
    });

    test('numeric comparisons on ints and floats', () {
      expect(names(people.filter((c) => c(age).gt(40))),
          equals(['grace', 'barbara']));
      expect(names(people.filter((c) => c(age).lte(36))),
          equals(['ada', 'linus']));
      expect(names(people.filter((c) => c(age).between(29, 36))),
          equals(['ada', 'linus']));
      // stored float32 0.1 is not greater than 0.1
      expect(people.filter((c) => c(score).gt(0.1)).length, equals(4));
      expect(people.filter((c) => c(score).eq(0.3)).length, equals(1));
      expect(people.filter((c) => c(score).gte(0.5)).length, equals(3));
    });

    test('combining with and, or and not', () {
      expect(
        names(people.filter(
            (c) => c(age).gt(30) & c(name).contains('a') & ~c(admin).isTrue)),
        equals(['grace']),
      );
      expect(
        names(people.filter((c) => c(name).eq('ada') | c(name).eq('linus'))),
        equals(['ada', 'linus']),
      );
    });

    test('nulls, booleans, membership and custom tests', () {
      expect(people.filter((c) => c(name).isNull).length, equals(1));
      expect(people.filter((c) => c(age).isNotNull).length, equals(4));
      expect(people.filter((c) => c(age).eq(null)).length, equals(1));
      expect(names(people.filter((c) => c(admin).isTrue)),
          equals(['ada', 'barbara']));
      expect(names(people.filter((c) => c(admin).isFalse)),
          equals(['grace', 'linus']));
      expect(names(people.filter((c) => c(name).neq('ada'))),
          equals(['grace', 'linus', 'barbara']));
      expect(names(people.filter((c) => c(age).isIn([29, 52]))),
          equals(['linus', 'barbara']));
      expect(
          people.filter((c) => c(name).isIn(['ada', null])).length, equals(2));
      expect(
        names(people.filter((c) => c(name).satisfies((v) => v!.length == 5))),
        equals(['grace', 'linus']),
      );
    });

    test('mask, view and filter agree and skip deleted rows', () {
      people.deleteRow(0);
      Condition hasA(Columns c) => c(name).contains('a');
      expect(people.mask(hasA).toList(), equals([true, false, true, false]));
      expect(people.view(hasA).length, equals(2));
      expect(names(people.filter(hasA)), equals(['grace', 'barbara']));
      expect(
        people.view(hasA).filter((c) => c(age).gt(50)).column(name).toList(),
        equals(['barbara']),
      );
    });

    test('rejects handles that do not match the frame', () {
      expect(() => people.filter((c) => c(Column.ints('nope')).eq(1)),
          throwsArgumentError);
      // same name, but the frame declares it nullable
      expect(() => people.filter((c) => c(Column.ints('age')).gt(3)),
          throwsArgumentError);
      expect(() => people.filter((c) => c(Column.longs('age').nullable).gt(3)),
          throwsArgumentError);
    });

    test('filter results keep typed columns and cached totals', () {
      final adults = people.filter((c) => c(age).gte(36));
      expect(adults.toSeries(age), isA<IntSeries>());
      expect(adults.toSeries(admin), isA<BoolSeries>());
      expect(adults.sum(age), equals(133));
      expect(adults.max(age), equals(52));
    });
  });

  group('columns can be added and removed', () {
    test('new columns get typed handles and fill values', () {
      final id = Column.ints('id');
      final frame = DataFrame.of([
        id.of([1, 2, 3])
      ], chunkSize: 2);
      final shared = frame.concat(DataFrame.of([
        id.of([4])
      ]));
      frame.deleteRow(0);

      final score = frame.addColumn(Column.doubles('score'), 0.5);
      final note = frame.addColumn(Column.strings('note').nullable, null);
      expect(frame.schema.toString(),
          equals('{id: int, score: double, note: String?}'));
      expect(frame.column(score).toList(), equals([0.5, 0.5]));
      expect(frame.column(note).toList(), equals([null, null]));
      expect(frame.sum(score), equals(1.0));

      frame.add((row) => row
        ..set(id, 9)
        ..set(score, 2.0));
      expect(frame.column(score).toList(), equals([0.5, 0.5, 2.0]));
      expect(() => frame.add((row) => row.set(id, 10)), throwsArgumentError);

      // other frames sharing the chunks keep their own schema
      expect(shared.schema.names, equals(['id']));
      expect(shared.column(id).toList(), equals([1, 2, 3, 4]));

      frame.removeColumn(score);
      expect(frame.schema.names, equals(['id', 'note']));
      expect(() => frame.column(score), throwsArgumentError);
      expect(frame.rowAt(2), equals({'id': 9, 'note': null}));
    });
  });

  group('groupBy', () {
    final region = Column.strings('region').nullable;
    final rep = Column.strings('rep');
    final units = Column.ints('units').nullable;
    final price = Column.floats('price');
    late DataFrame sales;

    setUp(() {
      sales = DataFrame.of([
        region.of(['north', 'south', 'north', 'east', 'south', null]),
        rep.of(['ann', 'bob', 'ann', 'cid', 'dee', 'eve']),
        units.of([10, 4, null, 7, 6, 1]),
        price.of([2.5, 3.0, 1.5, 4.0, 2.0, 1.0]),
      ], chunkSize: 4);
    });

    test('aggregates per group in first-seen order', () {
      final count = Agg.count();
      final total = Agg.sum(units);
      final average = Agg.mean(units);
      final cheapest = Agg.min(price);
      final dearest = Agg.max(price);
      final result = sales
          .groupBy([region]).agg([count, total, average, cheapest, dearest]);
      expect(
        result.schema.toString(),
        equals('{region: String?, count: int, units_sum: long, '
            'units_mean: double?, price_min: float, price_max: float}'),
      );
      expect(result.column(region).toList(),
          equals(['north', 'south', 'east', null]));
      expect(result.column(count.column).toList(), equals([2, 2, 1, 1]));
      expect(result.column(total.column).toList(), equals([10, 10, 7, 1]));
      expect(result.column(average.column).toList(),
          equals([10.0, 5.0, 7.0, 1.0]));
      expect(result.column(cheapest.column).toList(),
          equals([1.5, 2.0, 4.0, 1.0]));
      expect(
          result.column(dearest.column).toList(), equals([2.5, 3.0, 4.0, 1.0]));
    });

    test('groups by several keys with first, last and custom names', () {
      final result = sales.groupBy([region, rep]).agg([
        Agg.count(as: 'n'),
        Agg.first(units, as: 'firstUnits'),
        Agg.last(price),
      ]);
      expect(result.length, equals(5));
      expect(
        result.rowAt(0),
        equals({
          'region': 'north',
          'rep': 'ann',
          'n': 2,
          'firstUnits': 10,
          'price_last': 1.5,
        }),
      );
    });

    test('sums decimals into doubles', () {
      final total = Agg.sum(price);
      final result = sales.groupBy([region]).agg([total]);
      expect(
          result.column(total.column).toList(), equals([4.0, 5.0, 4.0, 1.0]));
    });

    test('skips deleted rows and works on filtered frames', () {
      sales.deleteRow(0);
      final counts = sales.groupBy([region]).count();
      // first row was north; south is now seen first
      expect(counts.column(region).toList(),
          equals(['south', 'north', 'east', null]));
      expect(
          counts.column(Column.ints('count')).toList(), equals([2, 1, 1, 1]));

      final total = Agg.sum(units);
      final south = sales
          .filter((c) => c(region).eq('south'))
          .groupBy([rep]).agg([total]);
      expect(south.column(total.column).toList(), equals([4, 6]));
    });

    test('rejects bad requests', () {
      expect(() => sales.groupBy([]), throwsArgumentError);
      expect(
          () => sales.groupBy([Column.strings('nope')]), throwsArgumentError);
      expect(
        () => sales.groupBy([region]).agg([Agg.sum(Column.ints('nope'))]),
        throwsArgumentError,
      );
      expect(() => sales.groupBy([region]).agg([]), throwsArgumentError);
      expect(
        () => sales.groupBy([region]).agg([Agg.count(), Agg.count()]),
        throwsArgumentError,
      );
    });
  });
}
