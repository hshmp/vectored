// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'accurate_sum.dart';
import 'data_frame.dart';
import 'expr.dart';
import 'monoid.dart';
import 'series.dart';

/// Answers any range of a frozen table's rows in constant time, for one
/// monoid over one source.
///
/// A frozen table never changes, and its chunks are full but for the last,
/// so a row's chunk is a division away. That allows structures with one
/// entry per row, built once:
///
/// - a [CommGroup], such as a sum or a count: the running total before
///   every row, so a range is one total with an earlier one taken out;
/// - a built-in min or max: a sparse table over blocks of 32 rows, and per
///   row a bitmask of the rows still in the running at that point of its
///   block, so a range is a few comparisons.
///
/// Meant for use inside Vectored; it may change between versions.
abstract base class FrozenRange {
  FrozenRange._();

  /// The state of live rows [first] to [last], both included, with
  /// `first <= last`.
  Object? query(int first, int last);

  /// The structure for [monoid] over [source] in [frame], or null when
  /// [monoid] has none and its range tree answers instead.
  static FrozenRange? of(DataFrame frame, Expr<Object?> source,
      Monoid<Object?, Object?, Object?> monoid) {
    final chunks = frame.chunks;
    final series = [for (final chunk in chunks) source.series(chunk)];
    if (monoid is CommGroup<Object?, Object?, Object?>) {
      return _RunningTotals.of(monoid, series);
    }
    if (monoid is Builtin) {
      final kernel = (monoid as Builtin).kernel;
      if (kernel == Kernel.min || kernel == Kernel.max) {
        return _Extremes(series, frame.chunkSize, kernel == Kernel.min);
      }
    }
    return null;
  }
}

/// The running total before every row, kept in typed lists when the states
/// are whole numbers or decimal totals.
abstract base class _RunningTotals extends FrozenRange {
  final CommGroup<Object?, Object?, Object?> group;

  _RunningTotals(this.group) : super._();

  static _RunningTotals of(CommGroup<Object?, Object?, Object?> group,
      List<Series<Object?>> series) {
    final rows = series.fold(0, (total, s) => total + s.length);
    final _RunningTotals totals = switch (group.identity) {
      int() => _WholeTotals(group, rows),
      (sum: double _, error: double _) => _DecimalTotals(group, rows),
      _ => _StateTotals(group, rows),
    };
    var state = group.identity;
    var at = 0;
    totals.store(0, state);
    for (final values in series) {
      for (var row = 0; row < values.length; row++) {
        final value = values.valueAt(row);
        if (value != null) state = group.combine(state, group.lift(value));
        totals.store(++at, state);
      }
    }
    return totals;
  }

  /// The total of the first [rows] rows.
  Object? before(int rows);

  void store(int rows, Object? state);

  @override
  Object? query(int first, int last) {
    final upTo = before(last + 1);
    if (first == 0) return upTo;
    return group.combine(upTo, group.inverse(before(first)));
  }
}

final class _WholeTotals extends _RunningTotals {
  final Int64List _totals;

  _WholeTotals(super.group, int rows) : _totals = Int64List(rows + 1);

  @override
  Object? before(int rows) => _totals[rows];

  @override
  void store(int rows, Object? state) => _totals[rows] = state as int;
}

final class _DecimalTotals extends _RunningTotals {
  final Float64List _sums;
  final Float64List _errors;

  _DecimalTotals(super.group, int rows)
      : _sums = Float64List(rows + 1),
        _errors = Float64List(rows + 1);

  @override
  Object? before(int rows) => (sum: _sums[rows], error: _errors[rows]);

  @override
  void store(int rows, Object? state) {
    final total = state as DecimalTotal;
    _sums[rows] = total.sum;
    _errors[rows] = total.error;
  }
}

final class _StateTotals extends _RunningTotals {
  final List<Object?> _totals;

  _StateTotals(super.group, int rows)
      : _totals = List<Object?>.filled(rows + 1, null);

  @override
  Object? before(int rows) => _totals[rows];

  @override
  void store(int rows, Object? state) => _totals[rows] = state;
}

/// Range minimum or maximum in constant time.
///
/// Rows fall into blocks of 32. Within a block, row `i` keeps a mask of the
/// rows from the block's start to `i` that beat every row after them up to
/// `i`; the best row of `start..i` is the lowest of those at or after
/// `start`. Across blocks, a sparse table holds the best row of every run
/// of a power of two of blocks, and two overlapping runs cover any span.
/// Missing values never win, so a range of only missing values gives null.
final class _Extremes extends FrozenRange {
  final List<Series<Object?>> _series;
  final int _chunkSize;
  final bool _lowest;
  final Uint32List _masks;
  final List<Int32List> _table = [];

  _Extremes(this._series, this._chunkSize, this._lowest)
      : _masks = Uint32List(_series.fold(0, (total, s) => total + s.length)),
        super._() {
    final rows = _masks.length;
    final values = List<Object?>.filled(32, null);
    for (var start = 0; start < rows; start += 32) {
      final end = start + 32 < rows ? start + 32 : rows;
      for (var row = start; row < end; row++) {
        values[row - start] = _value(row);
      }
      var mask = 0;
      for (var row = start; row < end; row++) {
        final value = values[row - start];
        // rows that don't beat this one are out of the running for good
        while (mask != 0) {
          final top = mask.bitLength - 1;
          if (_beats(values[top], value)) break;
          mask ^= 1 << top;
        }
        mask |= 1 << (row - start);
        _masks[row] = mask;
      }
    }
    final blocks = (rows + 31) >> 5;
    final first = Int32List(blocks);
    for (var block = 0; block < blocks; block++) {
      final start = block << 5;
      first[block] = _inBlock(start, start + 31 < rows ? start + 31 : rows - 1);
    }
    _table.add(first);
    for (var span = 1; span * 2 <= blocks; span *= 2) {
      final below = _table.last;
      final level = Int32List(blocks - span * 2 + 1);
      for (var block = 0; block < level.length; block++) {
        level[block] = _better(below[block], below[block + span]);
      }
      _table.add(level);
    }
  }

  Object? _value(int row) {
    final chunk = row ~/ _chunkSize;
    return _series[chunk].valueAt(row - chunk * _chunkSize);
  }

  bool _beats(Object? a, Object? b) {
    if (a == null) return false;
    if (b == null) return true;
    final order = (a as Comparable<Object>).compareTo(b);
    return _lowest ? order < 0 : order > 0;
  }

  int _better(int a, int b) => _beats(_value(b), _value(a)) ? b : a;

  /// The best row from [first] to [last], within one block.
  int _inBlock(int first, int last) {
    final start = first & ~31;
    final mask = _masks[last] & (-1 << (first - start));
    return start + (mask & -mask).bitLength - 1;
  }

  @override
  Object? query(int first, int last) {
    final firstBlock = first >> 5;
    final lastBlock = last >> 5;
    if (firstBlock == lastBlock) return _value(_inBlock(first, last));
    var best = _better(_inBlock(first, (firstBlock << 5) + 31),
        _inBlock(lastBlock << 5, last));
    if (lastBlock - firstBlock > 1) {
      final from = firstBlock + 1;
      final to = lastBlock - 1;
      final level = (to - from + 1).bitLength - 1;
      final runs = _table[level];
      best = _better(best, _better(runs[from], runs[to - (1 << level) + 1]));
    }
    return _value(best);
  }
}
