// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;
import 'expr.dart';
import 'monoid.dart';

/// An aggregation computed from other aggregations' results, such as a mean
/// from a sum and a count.
///
/// A [Derived] aggregation keeps no state of its own. Its [parts] are
/// monoids, each tracked and maintained exactly as if you had tracked it
/// alone, and [compute] turns their current results into the answer when
/// it is read:
///
/// - **Edits** cost what the parts cost, each at its own tier: a delete is
///   constant time for a [CommGroup] part and refolds one chunk for any
///   other part. Mixing tiers never forces a rescan.
/// - **Reads** are one instant lookup per part plus [compute]. Only a part
///   that isn't tracked is scanned, and only that part.
/// - **Parts are shared.** Tracking two derived aggregations that both need
///   [Monoids.sum] keeps one sum, and the default totals of a numeric
///   column already cover [mean], [variance] and [standardDeviation].
///
/// [compute] receives the parts' results in the order of [parts]. For a
/// formula over particular columns, arithmetic on [Agg]s is typed and
/// shorter, such as `price.max() - price.min()`; a [Derived] aggregation
/// is a reusable formula you can apply to any column with
/// [AggregationOver.over].
///
/// ```dart
/// final range = Derived<num, num?>(
///   [Monoids.min<num>(), Monoids.max<num>()],
///   (results) => results[0] == null
///       ? null
///       : (results[1] as num) - (results[0] as num),
/// );
/// frame.compute(range.over(price));
/// ```
final class Derived<V, R> implements Aggregation<V, R> {
  /// The monoids whose results [compute] combines, in order.
  final List<Monoid<Object?, Object?, Object?>> parts;

  final R Function(List<Object?> results) _compute;

  /// A formula [compute] over the results of [parts].
  Derived(List<Monoid<Object?, Object?, Object?>> parts,
      R Function(List<Object?> results) compute)
      : parts = List.unmodifiable(parts),
        _compute = compute {
    if (parts.isEmpty) {
      throw ArgumentError.value(parts, 'parts', 'Need at least one part');
    }
  }

  /// The answer for the parts' current [results], in the order of [parts].
  R compute(List<Object?> results) => _compute(results);

  /// The average of the values, or `null` when there are none.
  ///
  /// Built from [Monoids.count] and [Monoids.sum], so it is free on any
  /// column that keeps the default totals.
  static final Derived<num, double?> mean = Derived(
    [Monoids.count, Monoids.sum],
    (results) {
      final count = results[0] as int;
      return count == 0 ? null : (results[1] as num) / count;
    },
  );

  /// The sample variance, or `null` with fewer than two values.
  ///
  /// Built from [Monoids.count], [Monoids.sum] and [Monoids.sumOfSquares],
  /// so every part is a [CommGroup] and deletes stay constant time. The
  /// sum-of-squares formula can lose precision when values sit far from
  /// zero relative to their spread.
  static final Derived<num, double?> variance = Derived(
    [Monoids.count, Monoids.sum, Monoids.sumOfSquares],
    (results) =>
        _variance(results[0] as int, results[1] as num, results[2] as num),
  );

  /// The sample standard deviation, or `null` with fewer than two values.
  ///
  /// Shares its parts with [variance].
  static final Derived<num, double?> standardDeviation = Derived(
    [Monoids.count, Monoids.sum, Monoids.sumOfSquares],
    (results) {
      final value =
          _variance(results[0] as int, results[1] as num, results[2] as num);
      return value == null ? null : math.sqrt(value);
    },
  );

  static double? _variance(int count, num sum, num squares) {
    if (count < 2) return null;
    final spread = (squares - sum * sum / count) / (count - 1);
    // rounding can push a zero spread just below zero
    return spread < 0 ? 0.0 : spread;
  }
}
