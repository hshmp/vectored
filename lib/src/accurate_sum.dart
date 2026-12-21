// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'derived.dart';
import 'monoid.dart';
import 'schema.dart';

// Accurate decimal sums.
//
// Adding decimals rounds at every step, and plain adding lets those
// rounding errors pile up. Every decimal sum in Vectored instead keeps the
// error each addition dropped, and adds it back when the total is read
// (compensated summation). The result is as accurate as adding
// in twice the precision, and it barely depends on the order values were
// added in, so a total built in pieces, on several cores or from per-chunk
// partial sums, matches one built in a single pass.

/// The rounding error dropped when `sum + value` rounded to [total],
/// exactly: Knuth's TwoSum, which needs no branch, so loops stay fast.
@pragma('vm:prefer-inline')
double lostAdding(double sum, double value, double total) {
  final virtual = total - sum;
  return (sum - (total - virtual)) + (value - virtual);
}

/// A total with its dropped [error] added back; an overflowed total, whose
/// error is no longer a number, stays as it is.
@pragma('vm:prefer-inline')
double withError(double sum, double error) =>
    error.isFinite ? sum + error : sum;

/// A decimal total and the rounding error its additions dropped, added
/// back when the total is read: the state of [Monoids.decimalSum].
typedef DecimalTotal = ({double sum, double error});

/// [a] and [b] added, keeping both errors and the one their addition drops.
DecimalTotal addDecimals(DecimalTotal a, DecimalTotal b) {
  final total = a.sum + b.sum;
  return (
    sum: total,
    error: a.error + b.error + lostAdding(a.sum, b.sum, total),
  );
}

/// Whether values of [kind] are summed as whole numbers.
bool sumsWhole(ColumnKind kind) =>
    kind != ColumnKind.floats && kind != ColumnKind.doubles;

// typed versions of formulas built from the plain sums, one per type, so
// each is the same object every time it is asked for
final Expando<Derived<Object?, Object?>> _wholeDerived = Expando();
final Expando<Derived<Object?, Object?>> _decimalDerived = Expando();

/// [aggregation] as it applies to values of [kind]: [Monoids.sum] and
/// [Monoids.sumOfSquares] become their whole or decimal versions, also
/// inside a [Derived] formula; anything else stays as it is.
Aggregation<Object?, Object?> typedFor(
    Aggregation<Object?, Object?> aggregation, ColumnKind kind) {
  final whole = sumsWhole(kind);
  if (identical(aggregation, Monoids.sum)) {
    return whole ? Monoids.wholeSum : Monoids.decimalSum;
  }
  if (identical(aggregation, Monoids.sumOfSquares)) {
    return whole ? Monoids.wholeSumOfSquares : Monoids.decimalSumOfSquares;
  }
  if (aggregation is! Derived<Object?, Object?>) return aggregation;
  final parts = [
    for (final part in aggregation.parts)
      typedFor(part, kind) as Monoid<Object?, Object?, Object?>,
  ];
  var changed = false;
  for (var i = 0; i < parts.length; i++) {
    changed |= !identical(parts[i], aggregation.parts[i]);
  }
  if (!changed) return aggregation;
  final cache = whole ? _wholeDerived : _decimalDerived;
  return cache[aggregation] ??= Derived(parts, aggregation.compute);
}
