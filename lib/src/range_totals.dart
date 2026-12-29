// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'bitset.dart';
import 'fenwick_tree.dart';
import 'frozen_ranges.dart';
import 'mirror_segment_tree.dart';
import 'series.dart';
import 'accurate_sum.dart';
import 'derived.dart';
import 'expr.dart';
import 'quantile.dart';
import 'monoid.dart';
import 'tracker.dart';
import 'data_frame.dart';

/// An aggregation over any range of rows, kept current as the table
/// changes; made by [DataFrame.ranges].
///
/// Each part of the aggregation keeps a tree whose leaves are the table's
/// chunks, each holding its chunk's partial result: a [FenwickTree] for a
/// [CommGroup] such as a sum or a count, which keeps one state per chunk,
/// and a [MirrorSegmentTree] for anything else, such as a min or a max. A range
/// of rows is answered from the tree for the whole chunks inside it, plus
/// typed scans of the two part-chunks at its ends, so the cost is about
/// `log(chunks)` plus two chunks, however long the range.
///
/// Nothing is built until the first read. After that, an append adds a
/// leaf, and a delete or an edit refolds its one chunk and updates that
/// leaf's path to the root.
///
/// Over a table that [DataFrame.freeze] made read-only, sums, counts, any
/// [CommGroup], and built-in mins and maxes take constant time for any
/// range instead, at one entry per row (see [DataFrame.freeze]).
///
/// Rows are numbered as live rows, like [DataFrame.get], and ranges include
/// both ends.
///
/// ```dart
/// final revenue = sales.ranges(amount.sum());
/// revenue.over(0, 99);    // the first hundred sales
/// revenue.buckets(4);     // four equal stretches of rows, in order
/// ```
final class RangeTotals<T> {
  final DataFrame _frame;
  final Agg<T> _agg;

  // each distinct monoid the aggregation needs, with what it reads
  final List<(Expr<Object?>, Monoid<Object?, Object?, Object?>)> _monoids;

  // one tree per monoid; null until the first read, or after a compaction
  List<RangeTree<Object?>>? _trees;
  int _layout = -1;

  // over a frozen table, a constant-time structure per monoid that has one
  List<FrozenRange?>? _frozen;
  int _frozenLayout = -1;
  bool _closed = false;

  /// Meant for use inside Vectored; it may change between versions.
  RangeTotals.internal(this._frame, this._agg) : _monoids = _monoidsIn(_agg);

  static List<(Expr<Object?>, Monoid<Object?, Object?, Object?>)> _monoidsIn(
      Agg<Object?> agg) {
    final monoids = <(Expr<Object?>, Monoid<Object?, Object?, Object?>)>{};
    for (final part in agg.parts) {
      final source = part.source;
      if (source == null) continue;
      switch (part.aggregation) {
        case final Monoid<Object?, Object?, Object?> monoid:
          monoids.add((source, monoid));
        case final Derived<Object?, Object?> derived:
          for (final monoid in derived.parts) {
            monoids.add((source, monoid));
          }
        case QuantileAggregation():
          // halves of a range share no partial result a quantile could use
          throw ArgumentError.value(
              agg,
              'agg',
              'Quantiles cannot be kept over ranges; use DataFrame.quantile '
                  'on a filter');
        case final other:
          throw ArgumentError.value(other, 'aggregation',
              'Build aggregations from Monoid or Derived');
      }
    }
    return monoids.toList();
  }

  /// The aggregation over live rows [first] to [last], both included.
  T over(int first, int last) {
    final trees = _sync();
    final length = _frame.length;
    RangeError.checkValidRange(first, last + 1, length, 'first', 'last');
    if (first > last) {
      return _finish(0, [for (final (_, m) in _monoids) m.identity]);
    }
    final frozen = _frozenRanges();
    ({int chunk, int row})? start;
    ({int chunk, int row})? end;
    final states = <Object?>[];
    for (var m = 0; m < _monoids.length; m++) {
      final fast = frozen?[m];
      if (fast != null) {
        states.add(fast.query(first, last));
        continue;
      }
      final (source, monoid) = _monoids[m];
      start ??= _frame.locationAt(first);
      end ??= _frame.locationAt(last);
      states.add(_rangeState(trees[m], source, monoid, start, end));
    }
    return _finish(last - first + 1, states);
  }

  /// The aggregation over every live row.
  T get all {
    final trees = _sync();
    return _finish(_frame.length, [for (final tree in trees) tree.total]);
  }

  /// The aggregation over [count] stretches of rows of nearly equal size,
  /// in order: one value per bar of a chart, say, however many rows there
  /// are. Fewer come back when there are fewer rows than [count].
  List<T> buckets(int count) {
    RangeError.checkNotNegative(count, 'count');
    _frame.flushPending();
    final rows = _frame.length;
    final parts = count < rows ? count : rows;
    return [
      for (var b = 0; b < parts; b++)
        over(b * rows ~/ parts, (b + 1) * rows ~/ parts - 1),
    ];
  }

  /// Stops keeping these ranges current; reading them afterwards throws.
  void close() {
    _closed = true;
    _frame.rangeTotals.remove(this);
  }

  T _finish(int rows, List<Object?> states) {
    final results = <Object?>[];
    for (final part in _agg.parts) {
      final source = part.source;
      if (source == null) {
        results.add(rows);
        continue;
      }
      Object? resultOf(Monoid<Object?, Object?, Object?> monoid) {
        final at = _monoids.indexWhere((e) => e.$1 == source && e.$2 == monoid);
        return monoid.result(states[at]);
      }

      results.add(switch (part.aggregation) {
        final Monoid<Object?, Object?, Object?> monoid => resultOf(monoid),
        final Derived<Object?, Object?> derived =>
          derived.compute([for (final m in derived.parts) resultOf(m)]),
        _ => throw StateError('unreachable'),
      });
    }
    return _agg.finish(results);
  }

  Object? _rangeState(
      RangeTree<Object?> tree,
      Expr<Object?> source,
      Monoid<Object?, Object?, Object?> monoid,
      ({int chunk, int row}) start,
      ({int chunk, int row}) end) {
    final chunks = _frame.chunks;
    Object? rows(int chunk, int from, int to) {
      final segment = chunks[chunk];
      return _foldRows(
          monoid, source.series(segment), _frame.deleted[segment.id], from, to);
    }

    if (start.chunk == end.chunk) return rows(start.chunk, start.row, end.row);
    final head = rows(start.chunk, start.row, chunks[start.chunk].length - 1);
    final middle = tree.query(start.chunk + 1, end.chunk - 1);
    final tail = rows(end.chunk, 0, end.row);
    return monoid.combine(monoid.combine(head, middle), tail);
  }

  /// The trees, built on the first read or after a compaction.
  List<RangeTree<Object?>> _sync() {
    if (_closed) throw StateError('These range totals were closed');
    _frame.flushPending();
    final trees = _trees;
    if (trees != null && _layout == _frame.layout) return trees;
    _layout = _frame.layout;
    return _trees = [
      for (final (source, monoid) in _monoids)
        _tree(monoid,
            [for (final chunk in _frame.chunks) _leaf(chunk, source, monoid)]),
    ];
  }

  static RangeTree<Object?> _tree(
      Monoid<Object?, Object?, Object?> monoid, List<Object?> leaves) {
    if (monoid is CommGroup<Object?, Object?, Object?>) {
      return FenwickTree<Object?>(
          identity: monoid.identity,
          combine: monoid.combine,
          inverse: monoid.inverse,
          leaves: leaves);
    }
    return MirrorSegmentTree<Object?>(
        identity: monoid.identity,
        combine: monoid.combine,
        commutative: monoid is CommMonoid<Object?, Object?, Object?>,
        leaves: leaves);
  }

  /// The constant-time structures, when the table is frozen.
  List<FrozenRange?>? _frozenRanges() {
    if (!_frame.isFrozen) return null;
    final frozen = _frozen;
    if (frozen != null && _frozenLayout == _frame.layout) return frozen;
    _frozenLayout = _frame.layout;
    return _frozen = [
      for (final (source, monoid) in _monoids)
        FrozenRange.of(_frame, source, monoid),
    ];
  }

  Object? _leaf(FrameSegment chunk, Expr<Object?> source,
          Monoid<Object?, Object?, Object?> monoid) =>
      _foldRows(monoid, source.series(chunk), _frame.deleted[chunk.id], 0,
          chunk.length - 1);

  bool get _warm => _trees != null && _layout == _frame.layout;

  /// Notes that the frame let go of leading chunks: positions shift, so
  /// the trees are rebuilt on the next read.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onChunksDropped() => _trees = null;

  /// Notes a chunk the frame just added at the end.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onChunkAdded(FrameSegment chunk) {
    if (!_warm) return;
    for (var m = 0; m < _monoids.length; m++) {
      final (source, monoid) = _monoids[m];
      _trees![m].add(_leaf(chunk, source, monoid));
    }
  }

  /// Notes that a row of [chunk] was deleted or edited.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onChunkChanged(FrameSegment chunk) {
    if (!_warm) return;
    final position = _frame.chunkPosition(chunk.id);
    for (var m = 0; m < _monoids.length; m++) {
      final (source, monoid) = _monoids[m];
      _trees![m][position] = _leaf(chunk, source, monoid);
    }
  }

  /// Meant for use inside Vectored; it may change between versions.
  bool uses(String column) =>
      _agg.parts.any((part) => part.source?.uses(column) ?? false);
}

/// Folds rows [from] to [to] of [series], both included, skipping missing
/// and [deleted] rows, in row order.
///
/// Built-in count, sum, min and max read the typed arrays directly; min and
/// max compare with `compareTo`, as the monoids do.
Object? _foldRows(Monoid<Object?, Object?, Object?> monoid,
    Series<Object?> series, Bitset? deleted, int from, int to) {
  if (monoid is Builtin &&
      (series is IntSeries ||
          series is LongSeries ||
          series is FloatSeries ||
          series is DoubleSeries)) {
    final skip = rowsLeftOut(series, deleted);
    switch ((monoid as Builtin).kernel) {
      case Kernel.count:
        var count = 0;
        for (var row = from; row <= to; row++) {
          if (skip == null || !skip[row]) count++;
        }
        return count;
      case Kernel.sum:
        return switch (series) {
          IntSeries(:final tensor) =>
            sumWhole(tensor.buffer, tensor.offset, deleted, from, to),
          LongSeries(:final tensor) =>
            sumWhole(tensor.buffer, tensor.offset, deleted, from, to),
          FloatSeries(:final tensor) =>
            sumDecimal(tensor.buffer, tensor.offset, deleted, from, to),
          DoubleSeries(:final tensor) =>
            sumDecimal(tensor.buffer, tensor.offset, deleted, from, to),
          _ => throw StateError('Not a numeric series'),
        };
      case Kernel.min || Kernel.max:
        final lowest = (monoid as Builtin).kernel == Kernel.min;
        return switch (series) {
          IntSeries(:final tensor) =>
            _pickWhole(tensor.buffer, tensor.offset, skip, from, to, lowest),
          LongSeries(:final tensor) =>
            _pickWhole(tensor.buffer, tensor.offset, skip, from, to, lowest),
          FloatSeries(:final tensor) =>
            _pickDecimal(tensor.buffer, tensor.offset, skip, from, to, lowest),
          DoubleSeries(:final tensor) =>
            _pickDecimal(tensor.buffer, tensor.offset, skip, from, to, lowest),
          _ => throw StateError('Not a numeric series'),
        };
      default:
    }
  }
  var state = monoid.identity;
  for (var row = from; row <= to; row++) {
    if (deleted != null && deleted[row]) continue;
    final value = series.valueAt(row);
    if (value == null) continue;
    state = monoid.combine(state, monoid.lift(value));
  }
  return state;
}

// missing rows hold a zero placeholder, so sums skip only deleted rows

int sumWhole(List<int> data, int offset, Bitset? deleted, int from, int to) {
  var sum = 0;
  for (var row = from; row <= to; row++) {
    if (deleted == null || !deleted[row]) sum += data[offset + row];
  }
  return sum;
}

/// A decimal sum's state: the total and the rounding error it dropped.
DecimalTotal sumDecimal(
    List<double> data, int offset, Bitset? deleted, int from, int to) {
  var sum = 0.0;
  var error = 0.0;
  for (var row = from; row <= to; row++) {
    if (deleted != null && deleted[row]) continue;
    final value = data[offset + row];
    final total = sum + value;
    error += lostAdding(sum, value, total);
    sum = total;
  }
  return (sum: sum, error: error);
}

int? _pickWhole(
    List<int> data, int offset, Bitset? skip, int from, int to, bool lowest) {
  int? best;
  for (var row = from; row <= to; row++) {
    if (skip != null && skip[row]) continue;
    final value = data[offset + row];
    if (best == null || (lowest ? value < best : value > best)) best = value;
  }
  return best;
}

double? _pickDecimal(List<double> data, int offset, Bitset? skip, int from,
    int to, bool lowest) {
  double? best;
  for (var row = from; row <= to; row++) {
    if (skip != null && skip[row]) continue;
    final value = data[offset + row];
    if (best == null) {
      best = value;
      continue;
    }
    final order = value.compareTo(best);
    if (lowest ? order < 0 : order > 0) best = value;
  }
  return best;
}
