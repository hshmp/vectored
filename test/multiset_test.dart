import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  test('counts copies, and takes away no more than it holds', () {
    final bag = Multiset<String>();
    expect(bag.isEmpty, isTrue);
    expect(bag.add('a'), 1);
    expect(bag.add('a', 3), 4);
    expect(bag.add('b'), 1);
    expect(bag.add('c', 0), 0);
    expect(bag['a'], 4);
    expect(bag['z'], 0);
    expect(bag.contains('c'), isFalse);
    expect(bag.length, 5);
    expect(bag.distinctLength, 2);
    expect(bag.remove('a', 3), 3);
    expect(bag.remove('b', 9), 1, reason: 'only one was held');
    expect(bag.remove('z'), 0);
    expect(bag.contains('b'), isFalse);
    expect(bag.toMap(), {'a': 1});
    expect(bag.add('d', 2), 2);
    expect(bag.removeAll('d'), 2);
    expect(bag.elements.toList(), ['a']);
    expect(() => bag.add('a', -1), throwsRangeError);
    expect(() => bag.remove('a', -1), throwsRangeError);
    expect(() => bag.mostCommon(-1), throwsRangeError);
    bag.clear();
    expect(bag.length, 0);
    expect(bag.mostCommon(3), isEmpty);
  });

  test('combines exactly as tables do', () {
    final random = Random(4);
    final word = Column.strings('word');
    for (var round = 0; round < 50; round++) {
      final a = [
        for (var i = random.nextInt(30); i > 0; i--) 'w${random.nextInt(6)}'
      ];
      final b = [
        for (var i = random.nextInt(30); i > 0; i--) 'w${random.nextInt(6)}'
      ];
      final left = Multiset.of(a);
      final right = Multiset.of(b);
      final tableA = DataFrame.of([word.of(a)]);
      final tableB = DataFrame.of([word.of(b)]);
      Map<String, int> counted(DataFrame table) =>
          Multiset.of(table.values(word)).toMap();
      expect(left.union(right).toMap(), counted(tableA.union(tableB)));
      expect(left.intersection(right).toMap(),
          counted(tableA.intersection(tableB)));
      expect(
          left.difference(right).toMap(), counted(tableA.difference(tableB)));
      expect(left.symmetricDifference(right).toMap(),
          counted(tableA.symmetricDifference(tableB)));
      expect((left + right).toMap(), counted(tableA.concat(tableB)));
      expect(left.intersection(right).isSubsetOf(left), isTrue);
      expect(left.isSubsetOf(left.union(right)), isTrue);
      expect((left + right).length, a.length + b.length);
    }
  });

  test('ranked or not, the most common agree with counting by hand', () {
    final random = Random(9);
    final ranked = Multiset<int>.ranked();
    final plain = Multiset<int>();
    // by hand: each value's count and when it last changed
    final counts = <int, int>{};
    final changed = <int, int>{};
    for (var step = 0; step < 4000; step++) {
      final value = random.nextInt(25);
      final count = random.nextInt(3);
      if (random.nextInt(5) < 3) {
        ranked.add(value, count);
        plain.add(value, count);
        if (count > 0) {
          counts[value] = (counts[value] ?? 0) + count;
          changed[value] = step;
        }
      } else {
        final taken = ranked.remove(value, count);
        expect(plain.remove(value, count), taken);
        final held = counts[value] ?? 0;
        expect(taken, min(held, count));
        if (taken > 0) {
          changed[value] = step;
          if (held == taken) {
            counts.remove(value);
          } else {
            counts[value] = held - taken;
          }
        }
      }
      if (step % 37 == 0) {
        final order = counts.keys.toList()
          ..sort((a, b) => counts[a] != counts[b]
              ? counts[b]!.compareTo(counts[a]!)
              : changed[a]!.compareTo(changed[b]!));
        for (final k in [0, 1, 3, 10, 30]) {
          final expected = [
            for (final value in order.take(k)) (value, counts[value]!)
          ];
          expect(ranked.mostCommon(k), expected, reason: 'ranked, step $step');
          expect(plain.mostCommon(k), expected, reason: 'plain, step $step');
        }
        expect(ranked.length, counts.values.fold(0, (a, b) => a + b));
      }
    }
  });

  test('the most frequent values of a sliding window', () {
    // the last 100 events of a stream, their most frequent kinds instant
    final random = Random(2);
    final window = <String>[];
    final kinds = Multiset<String>.ranked();
    for (var i = 0; i < 2000; i++) {
      final kind = 'k${random.nextInt(8) * random.nextInt(3)}';
      window.add(kind);
      kinds.add(kind);
      if (window.length > 100) kinds.remove(window.removeAt(0));
    }
    expect(kinds.length, 100);
    final top = kinds.mostCommon(1).single;
    expect(top, ('k0', Multiset.of(window)['k0']));
  });

  test('results keep their kind, and tables count into multisets', () {
    final a = Multiset.of([1, 1, 2], ranked: true);
    expect(a.isRanked, isTrue);
    expect(a.union(Multiset.of([3])).isRanked, isTrue);
    expect(Multiset.of([3]).union(a).isRanked, isFalse);
    expect(a.toString(), 'Multiset({1: 2, 2: 1})');

    final country = Column.strings('country').nullable;
    final orders = DataFrame.of([
      country.of(['fr', 'jp', 'fr', null, 'jp', 'fr']),
    ]);
    orders.deleteRow(0);
    final counted = orders.multiset(country, ranked: true);
    expect(counted.mostCommon(2), [('jp', 2), ('fr', 2)]);
    expect(counted[null], 1);
  });

  test('subsets and supersets compare by counts', () {
    final random = Random(6);
    for (var round = 0; round < 300; round++) {
      final a = Multiset<int>();
      final b = Multiset<int>.ranked();
      for (var i = random.nextInt(6); i > 0; i--) {
        a.add(random.nextInt(3), random.nextInt(3));
      }
      for (var i = random.nextInt(6); i > 0; i--) {
        b.add(random.nextInt(3), random.nextInt(3));
      }
      final within = [0, 1, 2].every((v) => a[v] <= b[v]);
      final covers = [0, 1, 2].every((v) => a[v] >= b[v]);
      final same = within && covers;
      expect(a <= b, within);
      expect(a >= b, covers);
      expect(a < b, within && !same);
      expect(a > b, covers && !same);
      expect(a == b, same, reason: 'ranked or not makes no difference');
      if (same) expect(a.hashCode, b.hashCode);
    }
    // a partial order: neither holds the other
    final x = Multiset.of(['a', 'a']);
    final y = Multiset.of(['a', 'b']);
    expect([x <= y, x >= y, x < y, x > y, x == y], everyElement(isFalse));
  });

  test('equal multisets are interchangeable as keys', () {
    final a = Multiset.of(['x', 'y', 'x']);
    final b = Multiset<String>.ranked()
      ..add('y')
      ..add('x', 2);
    expect(a, b);
    expect({a: 'found'}[b], 'found');
    expect({a, b}, hasLength(1));
    expect(a == Multiset.of(['x', 'y']), isFalse);
    expect(Multiset<String>() == Multiset<String>(), isTrue);
    expect(a == Object(), isFalse);
  });
}
