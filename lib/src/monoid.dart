// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'accurate_sum.dart';
import 'derived.dart';
import 'expr.dart';

/// Anything that turns a column's values into one result: a [Monoid], or a
/// [Derived] formula over monoids.
///
/// [V] is the column value type and [R] the result type.
abstract interface class Aggregation<V, R> {}

/// An aggregation described by its algebra: a [Monoid].
///
/// A monoid folds a column's values into one result. Each value is [lift]ed
/// into a state, states are joined with [combine], and the final state is
/// turned into an answer with [result]. Two laws must hold for any states
/// `a`, `b` and `c`:
///
/// - **identity:** `combine(identity, a) == a == combine(a, identity)`
/// - **associativity:** `combine(combine(a, b), c) == combine(a, combine(b, c))`
///
/// Those laws let Vectored fold each chunk separately and join the partial
/// results, so a tracked monoid stays current while rows are added and
/// deleted. The more laws an aggregation obeys, the cheaper that is:
///
/// | Type          | Extra law                          | Cost of a delete       |
/// |---------------|------------------------------------|------------------------|
/// | [Monoid]      | none; order matters                | recompute one chunk    |
/// | [CommMonoid]  | `combine(a, b) == combine(b, a)`   | recompute one chunk    |
/// | [CommGroup]   | `combine(a, inverse(a)) == identity` | constant time        |
/// | [Selective]   | `combine(a, b)` is `a` or `b`      | usually nothing        |
///
/// A plain [Monoid] is folded in row order, so order-sensitive results such
/// as "first value" are well defined. A [CommMonoid] gives the same answer
/// in any order. A [CommGroup] can undo a value, so a delete never rescans.
/// A [Selective] monoid picks one of the values, like min, max, first and
/// last: deleting a value it didn't pick changes nothing, so only deletes
/// of the picked value recompute, and then only their own chunk.
///
/// States are treated as immutable values: [combine] and
/// [CommGroup.inverse] must return new states rather than change their
/// arguments.
///
/// Build one from functions, or use a ready-made one from [Monoids]:
///
/// ```dart
/// final sumOfSquares = CommGroup<num, num, num>.of(
///   identity: 0,
///   lift: (x) => x * x,
///   combine: (a, b) => a + b,
///   inverse: (a) => -a,
///   result: (s) => s,
/// );
/// frame.track(sumOfSquares.over(price));
/// frame.compute(sumOfSquares.over(price));
/// ```
///
/// [V] is the column value type, [S] the state type and [R] the result type.
/// Rows without a value are skipped.
abstract class Monoid<V, S, R> implements Aggregation<V, R> {
  const Monoid();

  /// A monoid built from functions.
  const factory Monoid.of({
    required S identity,
    required S Function(V value) lift,
    required S Function(S a, S b) combine,
    required R Function(S state) result,
  }) = _FunctionMonoid<V, S, R>;

  /// A [Selective] monoid built from functions: [combine] must always
  /// return one of its two arguments, and states must compare with `==`.
  const factory Monoid.selective({
    required S identity,
    required S Function(V value) lift,
    required S Function(S a, S b) combine,
    required R Function(S state) result,
  }) = _FunctionSelectiveMonoid<V, S, R>;

  /// The state of no values at all.
  S get identity;

  /// The state of a single [value].
  S lift(V value);

  /// The state of everything in [a] followed by everything in [b].
  S combine(S a, S b);

  /// The answer for [state].
  R result(S state);
}

/// A [Monoid] whose [combine] ignores order: `combine(a, b) == combine(b, a)`.
abstract class CommMonoid<V, S, R> extends Monoid<V, S, R> {
  const CommMonoid();

  /// A commutative monoid built from functions.
  const factory CommMonoid.of({
    required S identity,
    required S Function(V value) lift,
    required S Function(S a, S b) combine,
    required R Function(S state) result,
  }) = _FunctionCommMonoid<V, S, R>;

  /// A [Selective] commutative monoid built from functions, such as
  /// "the longest text": [combine] must always return one of its two
  /// arguments, and states must compare with `==`.
  const factory CommMonoid.selective({
    required S identity,
    required S Function(V value) lift,
    required S Function(S a, S b) combine,
    required R Function(S state) result,
  }) = _FunctionSelectiveCommMonoid<V, S, R>;
}

/// A [Monoid] that picks one of its values: `combine(a, b)` is always `a`
/// or `b`, as with min, max, first and last.
///
/// Picking makes deletes cheap without an inverse. A partial result is one
/// of the values it covers, so deleting any other value leaves it as it is,
/// and Vectored checks that with one `==` comparison. Only deleting the
/// picked value recomputes, and then only the partial for its own chunk.
///
/// States must compare with `==`: two states for the same value must be
/// equal, or a delete could be missed. Values, strings, numbers, dates and
/// records of them all do.
///
/// ```dart
/// // the longest text; ties go to the first alphabetically, so the
/// // answer doesn't depend on row order
/// final longest = CommMonoid<String, String?, String?>.selective(
///   identity: null,
///   lift: (s) => s,
///   combine: (a, b) {
///     if (a == null || b == null) return a ?? b;
///     if (a.length != b.length) return a.length > b.length ? a : b;
///     return a.compareTo(b) <= 0 ? a : b;
///   },
///   result: (s) => s,
/// );
/// ```
mixin Selective<V, S, R> on Monoid<V, S, R> {}

/// A [CommMonoid] where every state can be undone:
/// `combine(a, inverse(a)) == identity`.
///
/// Also known as an abelian group. Deleting a value is a single
/// `combine(state, inverse(lift(value)))`, so it never rescans.
///
/// Whole-number sums are exactly invertible. [Monoids.decimalSum] keeps
/// the rounding error of every addition and removal, so removing a value
/// leaves the total accurate to the last bits; a decimal sum built with
/// plain `+` can drift by its rounding error.
abstract class CommGroup<V, S, R> extends CommMonoid<V, S, R> {
  const CommGroup();

  /// A commutative group built from functions.
  const factory CommGroup.of({
    required S identity,
    required S Function(V value) lift,
    required S Function(S a, S b) combine,
    required S Function(S state) inverse,
    required R Function(S state) result,
  }) = _FunctionCommGroup<V, S, R>;

  /// The state that cancels [state].
  S inverse(S state);
}

/// Ready-made monoids for the common aggregations.
abstract final class Monoids {
  /// How many values there are.
  static const CommGroup<Object, int, int> count = _CountMonoid();

  /// The total of the values.
  ///
  /// Attached to a column, with `over`, an [Agg] or the default totals, it
  /// becomes [wholeSum] for whole numbers or [decimalSum] for decimals,
  /// chosen from the column's type. On its own it adds plainly.
  static const CommGroup<num, num, num> sum = _SumMonoid();

  /// The total of the squared values; a part of [Derived.variance].
  ///
  /// Attached to a column it becomes [wholeSumOfSquares] or
  /// [decimalSumOfSquares], as [sum] does.
  static const CommGroup<num, num, num> sumOfSquares = _SumOfSquaresMonoid();

  /// The total of whole numbers, exact in 64 bits.
  static const CommGroup<int, int, int> wholeSum = _WholeSumMonoid();

  /// The total of decimals, accurate to the last bits.
  ///
  /// Its state keeps the rounding error each addition dropped and adds it
  /// back when read, so the total stays accurate however many values are
  /// added, removed or combined, in whatever order.
  static const CommGroup<double, DecimalTotal, double> decimalSum =
      _DecimalSumMonoid();

  /// The total of squared whole numbers, exact in 64 bits.
  static const CommGroup<int, int, int> wholeSumOfSquares =
      _WholeSumOfSquaresMonoid();

  /// The total of squared decimals, as accurate as [decimalSum].
  static const CommGroup<double, DecimalTotal, double> decimalSumOfSquares =
      _DecimalSumOfSquaresMonoid();

  /// The smallest value, or `null` when there are none.
  static CommMonoid<T, T?, T?> min<T extends Comparable<Object>>() =>
      _ExtremeMonoid<T>(Kernel.min);

  /// The largest value, or `null` when there are none.
  static CommMonoid<T, T?, T?> max<T extends Comparable<Object>>() =>
      _ExtremeMonoid<T>(Kernel.max);

  /// The first value in row order, or `null` when there are none.
  static Monoid<T, T?, T?> first<T extends Object>() => _PickMonoid<T>(true);

  /// The last value in row order, or `null` when there are none.
  static Monoid<T, T?, T?> last<T extends Object>() => _PickMonoid<T>(false);

  /// Checks [monoid]'s laws on every combination of [samples], throwing a
  /// [MonoidLawError] that names the first law broken.
  ///
  /// Checks identity and associativity, plus commutativity for a
  /// [CommMonoid] and inverses for a [CommGroup]. States are compared with
  /// [equals], `==` by default; pass a tolerance for decimal states.
  ///
  /// ```dart
  /// Monoids.verify(sumOfSquares, [1, 2, 3.5, -4]);
  /// ```
  static void verify<V, S, R>(
    Monoid<V, S, R> monoid,
    List<V> samples, {
    bool Function(S a, S b)? equals,
  }) {
    final same = equals ?? (S a, S b) => a == b;
    final states = [monoid.identity, for (final v in samples) monoid.lift(v)];
    void check(bool holds, String law, String detail) {
      if (!holds) throw MonoidLawError(law, detail);
    }

    // simplest laws first, so the reported failure is the most telling
    final e = monoid.identity;
    for (final a in states) {
      check(same(monoid.combine(e, a), a), 'left identity',
          'combine(identity, $a) != $a');
      check(same(monoid.combine(a, e), a), 'right identity',
          'combine($a, identity) != $a');
    }
    if (monoid is CommGroup<V, S, R>) {
      for (final a in states) {
        check(same(monoid.combine(a, monoid.inverse(a)), e), 'inverse',
            'combine($a, inverse($a)) != identity');
      }
    }
    if (monoid is Selective<V, S, R>) {
      for (final a in states) {
        for (final b in states) {
          final picked = monoid.combine(a, b);
          check(same(picked, a) || same(picked, b), 'selectivity',
              'combine($a, $b) is $picked, neither $a nor $b');
        }
      }
    }
    if (monoid is CommMonoid<V, S, R>) {
      for (final a in states) {
        for (final b in states) {
          check(same(monoid.combine(a, b), monoid.combine(b, a)),
              'commutativity', 'combine($a, $b) != combine($b, $a)');
        }
      }
    }
    for (final a in states) {
      for (final b in states) {
        for (final c in states) {
          check(
            same(monoid.combine(monoid.combine(a, b), c),
                monoid.combine(a, monoid.combine(b, c))),
            'associativity',
            'combine(combine($a, $b), $c) != combine($a, combine($b, $c))',
          );
        }
      }
    }
  }
}

/// Thrown by [Monoids.verify] when a monoid breaks one of its laws.
final class MonoidLawError extends Error {
  /// The law that failed, such as `associativity`.
  final String law;

  /// The states that showed the failure.
  final String detail;

  MonoidLawError(this.law, this.detail);

  @override
  String toString() => 'MonoidLawError: $law fails: $detail';
}

// function-built monoids

final class _FunctionMonoid<V, S, R> extends Monoid<V, S, R> {
  @override
  final S identity;
  final S Function(V) _lift;
  final S Function(S, S) _combine;
  final R Function(S) _result;

  const _FunctionMonoid({
    required this.identity,
    required S Function(V value) lift,
    required S Function(S a, S b) combine,
    required R Function(S state) result,
  })  : _lift = lift,
        _combine = combine,
        _result = result;

  @override
  S lift(V value) => _lift(value);

  @override
  S combine(S a, S b) => _combine(a, b);

  @override
  R result(S state) => _result(state);
}

final class _FunctionCommMonoid<V, S, R> extends CommMonoid<V, S, R> {
  @override
  final S identity;
  final S Function(V) _lift;
  final S Function(S, S) _combine;
  final R Function(S) _result;

  const _FunctionCommMonoid({
    required this.identity,
    required S Function(V value) lift,
    required S Function(S a, S b) combine,
    required R Function(S state) result,
  })  : _lift = lift,
        _combine = combine,
        _result = result;

  @override
  S lift(V value) => _lift(value);

  @override
  S combine(S a, S b) => _combine(a, b);

  @override
  R result(S state) => _result(state);
}

final class _FunctionSelectiveMonoid<V, S, R> extends _FunctionMonoid<V, S, R>
    with Selective<V, S, R> {
  const _FunctionSelectiveMonoid({
    required super.identity,
    required super.lift,
    required super.combine,
    required super.result,
  });
}

final class _FunctionSelectiveCommMonoid<V, S, R>
    extends _FunctionCommMonoid<V, S, R> with Selective<V, S, R> {
  const _FunctionSelectiveCommMonoid({
    required super.identity,
    required super.lift,
    required super.combine,
    required super.result,
  });
}

final class _FunctionCommGroup<V, S, R> extends CommGroup<V, S, R> {
  @override
  final S identity;
  final S Function(V) _lift;
  final S Function(S, S) _combine;
  final S Function(S) _inverse;
  final R Function(S) _result;

  const _FunctionCommGroup({
    required this.identity,
    required S Function(V value) lift,
    required S Function(S a, S b) combine,
    required S Function(S state) inverse,
    required R Function(S state) result,
  })  : _lift = lift,
        _combine = combine,
        _inverse = inverse,
        _result = result;

  @override
  S lift(V value) => _lift(value);

  @override
  S combine(S a, S b) => _combine(a, b);

  @override
  S inverse(S state) => _inverse(state);

  @override
  R result(S state) => _result(state);
}

// built-ins; the kernel lets the engine pick a typed fast path

enum Kernel { count, sum, mean, min, max, first, last }

/// Marks a ready-made monoid. Built-ins compare equal by kernel, so
/// `Monoids.min<int>()` and `Monoids.min<num>()` name the same tracker.
mixin Builtin {
  Kernel get kernel;

  @override
  bool operator ==(Object other) => other is Builtin && other.kernel == kernel;

  @override
  int get hashCode => kernel.hashCode;
}

final class _CountMonoid extends CommGroup<Object, int, int> with Builtin {
  const _CountMonoid();

  @override
  Kernel get kernel => Kernel.count;

  @override
  int get identity => 0;

  @override
  int lift(Object value) => 1;

  @override
  int combine(int a, int b) => a + b;

  @override
  int inverse(int state) => -state;

  @override
  int result(int state) => state;
}

final class _SumMonoid extends CommGroup<num, num, num> {
  const _SumMonoid();

  @override
  num get identity => 0;

  @override
  num lift(num value) => value;

  @override
  num combine(num a, num b) => a + b;

  @override
  num inverse(num state) => -state;

  @override
  num result(num state) => state;
}

final class _SumOfSquaresMonoid extends CommGroup<num, num, num> {
  const _SumOfSquaresMonoid();

  @override
  num get identity => 0;

  @override
  num lift(num value) => value * value;

  @override
  num combine(num a, num b) => a + b;

  @override
  num inverse(num state) => -state;

  @override
  num result(num state) => state;
}

base class _WholeTotalMonoid extends CommGroup<int, int, int> {
  const _WholeTotalMonoid();

  @override
  int get identity => 0;

  @override
  int lift(int value) => value;

  @override
  int combine(int a, int b) => a + b;

  @override
  int inverse(int state) => -state;

  @override
  int result(int state) => state;
}

final class _WholeSumMonoid extends _WholeTotalMonoid with Builtin {
  const _WholeSumMonoid();

  @override
  Kernel get kernel => Kernel.sum;
}

final class _WholeSumOfSquaresMonoid extends _WholeTotalMonoid {
  const _WholeSumOfSquaresMonoid();

  @override
  int lift(int value) => value * value;
}

base class _DecimalTotalMonoid extends CommGroup<double, DecimalTotal, double> {
  const _DecimalTotalMonoid();

  @override
  DecimalTotal get identity => (sum: 0.0, error: 0.0);

  @override
  DecimalTotal lift(double value) => (sum: value, error: 0.0);

  @override
  DecimalTotal combine(DecimalTotal a, DecimalTotal b) => addDecimals(a, b);

  @override
  DecimalTotal inverse(DecimalTotal state) =>
      (sum: -state.sum, error: -state.error);

  @override
  double result(DecimalTotal state) => withError(state.sum, state.error);
}

final class _DecimalSumMonoid extends _DecimalTotalMonoid with Builtin {
  const _DecimalSumMonoid();

  @override
  Kernel get kernel => Kernel.sum;
}

final class _DecimalSumOfSquaresMonoid extends _DecimalTotalMonoid {
  const _DecimalSumOfSquaresMonoid();

  @override
  DecimalTotal lift(double value) => (sum: value * value, error: 0.0);
}

final class _ExtremeMonoid<T extends Comparable<Object>>
    extends CommMonoid<T, T?, T?> with Builtin, Selective<T, T?, T?> {
  @override
  final Kernel kernel;

  const _ExtremeMonoid(this.kernel);

  @override
  T? get identity => null;

  @override
  T? lift(T value) => value;

  @override
  T? combine(T? a, T? b) {
    if (a == null) return b;
    if (b == null) return a;
    final order = a.compareTo(b);
    return (kernel == Kernel.min ? order <= 0 : order >= 0) ? a : b;
  }

  @override
  T? result(T? state) => state;
}

final class _PickMonoid<T extends Object> extends Monoid<T, T?, T?>
    with Builtin, Selective<T, T?, T?> {
  final bool _first;

  const _PickMonoid(this._first);

  @override
  Kernel get kernel => _first ? Kernel.first : Kernel.last;

  @override
  T? get identity => null;

  @override
  T? lift(T value) => value;

  @override
  T? combine(T? a, T? b) => _first ? (a ?? b) : (b ?? a);

  @override
  T? result(T? state) => state;
}
