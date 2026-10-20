import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final x = Column.doubles('x').nullable;
  final n = Column.ints('n');
  final word = Column.strings('word');

  // counts every lift, so tests can see how much work a delete did
  var lifts = 0;
  final longest = CommMonoid<String, String?, String?>.selective(
    identity: null,
    lift: (s) {
      lifts++;
      return s;
    },
    combine: (a, b) {
      if (a == null || b == null) return a ?? b;
      if (a.length != b.length) return a.length > b.length ? a : b;
      return a.compareTo(b) <= 0 ? a : b;
    },
    result: (s) => s,
  );

  String? longestOf(Iterable<String> words) {
    String? best;
    for (final w in words) {
      if (best == null ||
          w.length > best.length ||
          (w.length == best.length && w.compareTo(best) < 0)) {
        best = w;
      }
    }
    return best;
  }

  test('tracked picks match a reference through every kind of edit', () {
    final random = Random(5);
    for (var trial = 0; trial < 15; trial++) {
      final frame = DataFrame([x, n, word], chunkSize: 8);
      frame.track(word.min());
      frame.track(word.max());
      frame.track(word.first());
      frame.track(word.last());
      frame.track(longest.over(word));
      final rows = <(double?, int, String)>[];
      void check() {
        final xs = [for (final r in rows) r.$1].whereType<double>();
        final ns = [for (final r in rows) r.$2];
        final ws = [for (final r in rows) r.$3];
        final sorted = [...ws]..sort();
        expect(
            frame.compute(x.min()), equals(xs.isEmpty ? null : xs.reduce(min)));
        expect(
            frame.compute(x.max()), equals(xs.isEmpty ? null : xs.reduce(max)));
        expect(frame.min(n), equals(ns.isEmpty ? null : ns.reduce(min)));
        expect(frame.max(n), equals(ns.isEmpty ? null : ns.reduce(max)));
        expect(frame.compute(word.min()),
            equals(sorted.isEmpty ? null : sorted.first));
        expect(frame.compute(word.max()),
            equals(sorted.isEmpty ? null : sorted.last));
        expect(
            frame.compute(word.first()), equals(ws.isEmpty ? null : ws.first));
        expect(frame.compute(word.last()), equals(ws.isEmpty ? null : ws.last));
        expect(frame.compute(longest.over(word)), equals(longestOf(ws)));
      }

      for (var step = 0; step < 300; step++) {
        final roll = random.nextInt(10);
        if (rows.isEmpty || roll < 5) {
          final row = (
            random.nextInt(5) == 0 ? null : random.nextInt(40) / 4,
            random.nextInt(60) - 30,
            'w' * random.nextInt(6) + '${random.nextInt(9)}',
          );
          frame.add((r) => r
            ..set(x, row.$1)
            ..set(n, row.$2)
            ..set(word, row.$3));
          rows.add(row);
        } else if (roll < 8) {
          // often take away the current extreme, the costly case
          var at = random.nextInt(rows.length);
          if (random.nextBool()) {
            final ns = [for (final r in rows) r.$2];
            at =
                ns.indexOf(random.nextBool() ? ns.reduce(min) : ns.reduce(max));
          }
          frame.deleteRow(at);
          rows.removeAt(at);
        } else if (roll == 8) {
          frame.compact();
        }
        if (step % 7 == 0) check();
      }
      check();
      // copies, stacks and filters read the same answers
      final copy = frame.filter(n.gte(-1000));
      expect(copy.max(n), equals(frame.max(n)));
      final stacked = frame.concat(frame);
      expect(stacked.compute(x.min()), equals(frame.compute(x.min())));
      expect(stacked.compute(word.max()), equals(frame.compute(word.max())));
    }
  });

  test('deleting a value nothing picked does no refolding', () {
    final frame = DataFrame.of([
      word.of([for (var i = 0; i < 400; i++) 'a' * (i % 5 + 1)]),
    ], chunkSize: 100);
    frame.track(longest.over(word));
    expect(frame.compute(longest.over(word)), equals('aaaaa'));
    lifts = 0;
    // row 0 holds 'a', never the longest anywhere
    frame.deleteRow(0);
    expect(lifts, equals(1), reason: 'one lift to compare, no refold');
    expect(frame.compute(longest.over(word)), equals('aaaaa'));
    lifts = 0;
    // row 3 holds chunk zero's first 'aaaaa': that chunk alone refolds
    frame.deleteRow(3);
    expect(lifts, lessThanOrEqualTo(101));
    expect(frame.compute(longest.over(word)), equals('aaaaa'));
  });

  test('live groups skip deletes their picks do not depend on', () {
    final key = Column.ints('key');
    final frame = DataFrame.of([
      key.of([for (var i = 0; i < 300; i++) i % 3]),
      word.of([for (var i = 0; i < 300; i++) 'b' * (i % 7 + 1)]),
    ], chunkSize: 50);
    final pick = longest.over(word, into: Column.strings('longest').nullable);
    final live = frame.groupBy([key]).live([pick]);
    final random = Random(8);
    final rows = [for (var i = 0; i < 300; i++) (i % 3, 'b' * (i % 7 + 1))];
    for (var step = 0; step < 120; step++) {
      final at = random.nextInt(rows.length);
      frame.deleteRow(at);
      rows.removeAt(at);
      final result = live.toFrame();
      for (var g = 0; g < result.length; g++) {
        final group = result.get(key, g);
        expect(
            result.get(pick.column, g),
            equals(longestOf([
              for (final r in rows)
                if (r.$1 == group) r.$2
            ])));
      }
    }
  });

  test('verify catches a combine that picks neither value', () {
    final notPicking = CommMonoid<int, int, int>.selective(
      identity: 0,
      lift: (v) => v,
      combine: (a, b) => a | b,
      result: (s) => s,
    );
    expect(
        () => Monoids.verify(notPicking, [1, 2]),
        throwsA(
            isA<MonoidLawError>().having((e) => e.law, 'law', 'selectivity')));
    Monoids.verify(longest, ['a', 'bb', 'cc', '']);
    Monoids.verify(Monoids.min<num>(), [3, 1, 2]);
    Monoids.verify(Monoids.first<int>(), [3, 1, 2]);
  });
}
