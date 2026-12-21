import 'dart:typed_data';
import 'bitset.dart';
import 'running_median.dart';
import 'series.dart';
import 'group_by.dart';
import 'expr.dart';
import 'monoid.dart';
import 'data_frame.dart';

// The median: not a monoid, as no partial result of a chunk can be joined
// with another's. A one-off median collects the values and selects the
// middle; a tracked one keeps them in two heaps that follow every edit.

/// The middle value of numbers, the mean of the two middle ones when their
/// count is even; see [NumberAggregations.median].
final class MedianAggregation implements Aggregation<num, double?> {
  const MedianAggregation();

  @override
  String toString() => 'median';
}

const medianAggregation = MedianAggregation();

/// The order key of every live, present value of [series] in rows
/// `[0, series.length)`, appended to [into] from [at]; returns the new
/// end, growing [into] through [grow] as needed. Whole numbers are their
/// own keys; decimals use [keyOfDouble].
(Int64List, int) medianKeys(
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
          series.name, 'source', 'A median needs numbers');
  }
  return (into, at);
}

/// The key of one present value, whole or decimal.
int medianKey(Object value, bool whole) =>
    whole ? value as int : keyOfDouble((value as num).toDouble());

/// The median of [source] over [frame]'s live rows, by selection.
double? scanMedian(DataFrame frame, Expr<Object?> source) {
  var keys = Int64List(0);
  var count = 0;
  for (final chunk in frame.chunks) {
    (keys, count) =
        medianKeys(source.series(chunk), frame.deleted[chunk.id], keys, count);
  }
  return medianOfKeys(keys, 0, count, whole: isWhole(source.resultKind));
}
