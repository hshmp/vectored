import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

/// Slides [monoid] over random values with random adds and removes, and
/// checks every result against refolding the window from scratch.
void checkAgainstRefold<V, S, R>(
    Monoid<V, S, R> monoid, V Function(Random) value, Type expected,
    {bool steady = false, int removeOneIn = 3}) {
  final random = Random(3);
  final window = SlidingWindow(monoid, steady: steady);
  expect(window.runtimeType.toString(), startsWith(expected.toString()));
  final kept = <V>[];
  for (var step = 0; step < 4000; step++) {
    if (kept.isNotEmpty && random.nextInt(removeOneIn) == 0) {
      window.removeOldest();
      kept.removeAt(0);
    } else {
      final v = value(random);
      window.add(v);
      kept.add(v);
    }
    var folded = monoid.identity;
    for (final v in kept) {
      folded = monoid.combine(folded, monoid.lift(v));
    }
    expect(window.length, kept.length);
    expect(window.result, monoid.result(folded), reason: 'step $step');
  }
}

// marker types naming the strategy each monoid should get
class _GroupWindow {}

class _QueueWindow {}

class _StackWindow {}

class _SteadyWindow {}

void main() {
  test('sums run on one state with an inverse', () {
    checkAgainstRefold(
        Monoids.wholeSum, (r) => r.nextInt(100) - 50, _GroupWindow);
    checkAgainstRefold(Monoids.count, (r) => r.nextInt(5), _GroupWindow);
  });

  test('min and max run on a monotonic queue, ties included', () {
    checkAgainstRefold(Monoids.max<num>(), (r) => r.nextInt(20), _QueueWindow);
    checkAgainstRefold(Monoids.min<num>(), (r) => r.nextInt(20), _QueueWindow);
    checkAgainstRefold(
        Monoids.max<String>(), (r) => 'k${r.nextInt(30)}', _QueueWindow);
  });

  test('order-sensitive monoids run on two stacks, oldest first', () {
    final joined = Monoid<String, String, String>.of(
      identity: '',
      lift: (s) => s,
      combine: (a, b) => a + b,
      result: (s) => s,
    );
    checkAgainstRefold(
        joined, (r) => String.fromCharCode(97 + r.nextInt(26)), _StackWindow);
    checkAgainstRefold(Monoids.first<int>(), (r) => r.nextInt(9), _StackWindow);
    checkAgainstRefold(Monoids.last<int>(), (r) => r.nextInt(9), _StackWindow);
  });

  test('steady windows run on DABA Lite, with no step refolding', () {
    final joined = Monoid<String, String, String>.of(
      identity: '',
      lift: (s) => s,
      combine: (a, b) => a + b,
      result: (s) => s,
    );
    // mostly adding, mostly removing, and balanced, so flips start at
    // every proportion of front to back
    for (final removeOneIn in [2, 3, 5]) {
      checkAgainstRefold(
          joined, (r) => String.fromCharCode(97 + r.nextInt(26)), _SteadyWindow,
          steady: true, removeOneIn: removeOneIn);
    }
    checkAgainstRefold(Monoids.max<num>(), (r) => r.nextInt(20), _SteadyWindow,
        steady: true);
    checkAgainstRefold(Monoids.first<int>(), (r) => r.nextInt(9), _SteadyWindow,
        steady: true);
    // a group keeps its inverse: already steady
    checkAgainstRefold(Monoids.wholeSum, (r) => r.nextInt(9), _GroupWindow,
        steady: true);
  });

  test('a steady window never combines more than a few times a step', () {
    var combines = 0;
    final counted = Monoid<int, int, int>.of(
      identity: 0,
      lift: (v) => v,
      combine: (a, b) {
        combines++;
        return a + b;
      },
      result: (s) => s,
    );
    final window = SlidingWindow(counted, steady: true);
    var most = 0;
    for (var i = 0; i < 20000; i++) {
      combines = 0;
      window.add(i);
      if (window.length > 1000) window.removeOldest();
      window.result;
      if (combines > most) most = combines;
    }
    expect(most, lessThanOrEqualTo(8));
    expect(
        window.result,
        SlidingWindow.over(
                Monoids.wholeSum, [for (var i = 19000; i < 20000; i++) i], 1000)
            .single);
  });

  test('over slides a fixed window across a list', () {
    expect(SlidingWindow.over(Monoids.max<num>(), [3, 9, 4, 1, 2, 0], 3),
        [9, 9, 4, 2]);
    expect(SlidingWindow.over(Monoids.wholeSum, [1, 2, 3, 4], 2), [3, 5, 7]);
    expect(SlidingWindow.over(Monoids.wholeSum, [1, 2], 3), isEmpty);
    expect(
        () => SlidingWindow.over(Monoids.wholeSum, [1], 0), throwsRangeError);
  });

  test('an empty window has the identity and refuses a removal', () {
    final window = SlidingWindow(Monoids.max<num>());
    expect(window.isEmpty, isTrue);
    expect(window.result, isNull);
    expect(window.removeOldest, throwsStateError);
    window.add(4);
    window.removeOldest();
    expect(window.result, isNull);
  });
}
