// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';
import 'bitset.dart';
import 'running_quantile.dart';
import 'series.dart';
import 'group_by.dart';
import 'expr.dart';
import 'monoid.dart';
import 'data_frame.dart';

// Quantiles: not monoids, as no partial result of a chunk can be joined
// with another's. A one-off quantile collects the values and selects the
// one it needs; a tracked one keeps them in two heaps that follow every
// edit.

/// The value [fraction] of the way up the sorted numbers, interpolated
/// between the two it lies between; see [NumberAggregations.quantile].
/// Equal when their fractions are, so a median and a quantile at 0.5
/// share one tracker.
final class QuantileAggregation implements Aggregation<num, double?> {
  final double fraction;

  const QuantileAggregation(this.fraction);

  @override
  bool operator ==(Object other) =>
      other is QuantileAggregation && other.fraction == fraction;

  @override
  int get hashCode => Object.hash(QuantileAggregation, fraction);

  @override
  String toString() => fraction == 0.5 ? 'median' : 'quantile($fraction)';
}

const medianAggregation = QuantileAggregation(0.5);

/// The order key of every live, present value of [series] in rows
/// `[0, series.length)`, appended to [into] from [at]; returns the new
/// end, growing [into] through [grow] as needed. Whole numbers are their
/// own keys; decimals use [keyOfDouble].
(Int64List, int) orderKeys(
    Series<Object?> series, Bitset? deleted, Int64List into, int at) {
  if (into.length < at + series.length) {
    var size = into.isEmpty ? 64 : into.length;
    while (size < at + series.length) {
      size *= 2;
    }
    into = Int64List(size)..setRange(0, at, into);
  }
  final nulls = series.nulls;
  bool skip(int row) =>
      (deleted != null && deleted[row]) || (nulls != null && nulls[row]);
  switch (series) {
    case IntSeries(:final tensor):
      final data = tensor.buffer;
      final offset = tensor.offset;
      for (var row = 0; row < series.length; row++) {
        if (!skip(row)) into[at++] = data[offset + row];
      }
    case LongSeries(:final tensor):
      final data = tensor.buffer;
      final offset = tensor.offset;
      for (var row = 0; row < series.length; row++) {
        if (!skip(row)) into[at++] = data[offset + row];
      }
    case FloatSeries(:final tensor):
      final data = tensor.buffer;
      final offset = tensor.offset;
      for (var row = 0; row < series.length; row++) {
        if (!skip(row)) into[at++] = keyOfDouble(data[offset + row]);
      }
    case DoubleSeries(:final tensor):
      final data = tensor.buffer;
      final offset = tensor.offset;
      for (var row = 0; row < series.length; row++) {
        if (!skip(row)) into[at++] = keyOfDouble(data[offset + row]);
      }
    default:
      throw ArgumentError.value(
          series.name, 'source', 'A quantile needs numbers');
  }
  return (into, at);
}

/// The key of one present value, whole or decimal.
int orderKey(Object value, bool whole) =>
    whole ? value as int : keyOfDouble((value as num).toDouble());

/// The quantile at [fraction] of [source] over [frame]'s live rows, by
/// selection.
double? scanQuantile(DataFrame frame, Expr<Object?> source, double fraction) {
  var keys = Int64List(0);
  var count = 0;
  for (final chunk in frame.chunks) {
    (keys, count) =
        orderKeys(source.series(chunk), frame.deleted[chunk.id], keys, count);
  }
  return quantileOfKeys(keys, 0, count, fraction,
      whole: isWhole(source.resultKind));
}
