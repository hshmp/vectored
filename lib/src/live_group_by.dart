// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';
import 'bitset.dart';
import 'running_quantile.dart';
import 'series.dart';
import 'accurate_sum.dart';
import 'group_by.dart';
import 'derived.dart';
import 'expr.dart';
import 'quantile.dart';
import 'monoid.dart';
import 'data_frame.dart';

/// A grouped result that keeps itself current as the frame changes.
///
/// Created by [GroupBy.live]. Every [DataFrame.add] and
/// [DataFrame.deleteRow] updates only the groups it touches, so asking for
/// the result never regroups the whole frame.
///
/// ```dart
/// final average = salary.mean();
/// final byTeam = staff.groupBy([team]).live([Agg.count(), average]);
///
/// staff.add((row) => row..set(team, 'web')..set(salary, 100));
/// byTeam.toFrame(); // already includes the new row
/// ```
///
/// How cheaply an edit is absorbed follows the aggregation's algebra:
///
/// - **[CommGroup]** (count, sum, mean, and your own groups): an add or a
///   delete is a constant-time update of one group.
/// - **Any other [Monoid]** (min, max, first, last, and your own): each
///   chunk keeps a partial result per group. A delete refolds that group's
///   rows in one chunk; the group's total is rejoined on the next read.
///
/// Groups appear in the order their keys were first seen, and a group whose
/// rows are all deleted is left out of the result. After [DataFrame.compact]
/// the groups are rebuilt once, on the next read. Call [close] when the
/// result is no longer needed, so the frame stops updating it.
final class LiveGroupBy {
  final DataFrame _frame;
  final List<Expr<Object?>> _keys;
  final List<Agg<Object?>> _aggs;

  // each distinct part of [_aggs], kept once however many aggs share it
  final List<AggPart> _parts;

  late GroupEncoder _encoder;

  // group id of every row, per chunk id; deleted rows hold -1
  final Map<int, Int32List> _ids = {};

  // live rows per group
  Int64List _rows = Int64List(0);
  int _liveGroups = 0;
  late List<LiveAgg> _states;
  int _layout = -1;
  bool _closed = false;

  /// Meant for use inside Vectored; it may change between versions.
  LiveGroupBy.internal(this._frame, this._keys, this._aggs)
      : _parts = AggPart.distinct(_aggs) {
    _rebuild();
  }

  /// The number of groups with at least one live row.
  int get length {
    _sync();
    return _liveGroups;
  }

  /// Returns the current result as a new frame: the key columns, then one
  /// column per agg, one row per group.
  ///
  /// Costs one pass over the groups; the rows themselves are not touched.
  DataFrame toFrame() {
    _sync();
    final groupCount = _encoder.groupCount;
    final live = [
      for (var group = 0; group < groupCount; group++)
        if (_rows[group] > 0) group,
    ];
    final keys = _encoder.keyColumns();
    final output = DataFrame(
      [
        for (final key in _keys) key.column,
        for (final agg in _aggs) agg.column
      ],
      chunkSize: _frame.chunkSize,
      workers: _frame.workers,
    );
    final results = <AggPart, List<Object?>>{
      for (var i = 0; i < _parts.length; i++)
        _parts[i]: _states[i].results(groupCount, this),
    };
    output.load([
      for (final values in keys) [for (final group in live) values[group]],
      for (final agg in _aggs)
        () {
          final values = agg.perGroup(results, groupCount);
          return [for (final group in live) values[group]];
        }(),
    ]);
    return output;
  }

  /// Forgets the group ids of chunks the frame let go of, whose rows had
  /// all been deleted.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onChunksDropped(List<FrameSegment> chunks) {
    for (final chunk in chunks) {
      _ids.remove(chunk.id);
    }
  }

  /// Stops keeping this result current; reading it afterwards throws.
  void close() {
    _closed = true;
    _frame.liveGroups.remove(this);
  }

  /// Brings the result up to date with the frame before a read.
  void _sync() {
    if (_closed) throw StateError('This live group-by was closed');
    _frame.flushPending();
    if (_layout != _frame.layout) _rebuild();
  }

  void _rebuild() {
    _encoder = GroupEncoder(_keys);
    _ids.clear();
    _rows = Int64List(0);
    _liveGroups = 0;
    _states = [for (final part in _parts) LiveAgg.of(part)];
    _layout = _frame.layout;
    for (final chunk in _frame.chunks) {
      _absorb(chunk, _frame.deleted[chunk.id]);
    }
  }

  /// Notes a chunk the frame just added.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onChunkAdded(FrameSegment chunk) {
    // after a compaction the next read rebuilds everything
    if (_layout != _frame.layout) return;
    _absorb(chunk, null);
  }

  void _absorb(FrameSegment chunk, Bitset? deleted) {
    final ids = _encoder.encode(chunk, deleted);
    _ids[chunk.id] = ids;
    final groupCount = _encoder.groupCount;
    final rows = _rows = growInts(_rows, groupCount);
    for (var row = 0; row < ids.length; row++) {
      final group = ids[row];
      if (group < 0) continue;
      if (rows[group]++ == 0) _liveGroups++;
    }
    // an expression is computed once per chunk, however many parts read it
    final values = <Expr<Object?>, Series<Object?>>{};
    for (var i = 0; i < _parts.length; i++) {
      final source = _parts[i].source;
      final series =
          source == null ? null : values[source] ??= source.series(chunk);
      _states[i].addChunk(series, chunk, ids, groupCount);
    }
  }

  /// Notes that [row] of [chunk] was just deleted.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onRowDeleted(FrameSegment chunk, int row) {
    if (_layout != _frame.layout) return;
    final ids = _ids[chunk.id]!;
    final group = ids[row];
    if (group < 0) return;
    // refolds then skip the row without consulting the frame
    ids[row] = -1;
    if (--_rows[group] == 0) _liveGroups--;
    for (final state in _states) {
      state.remove(chunk, row, group, ids);
    }
  }

  /// Notes that [row] of [chunk] is live again after an edit, with values
  /// that may belong to another group; [onRowDeleted] took it out first.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onRowAdded(FrameSegment chunk, int row) {
    if (_layout != _frame.layout) return;
    final ids = _ids[chunk.id]!;
    // look up just this row's keys: every other row counts as skipped
    final others = ~(Bitset(chunk.length)..set(row));
    final group = _encoder.encode(chunk, others)[row];
    if (group < 0) return;
    ids[row] = group;
    final groupCount = _encoder.groupCount;
    final rows = _rows = growInts(_rows, groupCount);
    if (rows[group]++ == 0) _liveGroups++;
    for (var i = 0; i < _parts.length; i++) {
      _states[i].addRow(chunk, row, group, ids, groupCount);
    }
  }

  /// Whether any key or part reads one of [columns].
  ///
  /// Meant for use inside Vectored; it may change between versions.
  bool usesAny(Iterable<String> columns) => columns.any(uses);

  /// Meant for use inside Vectored; it may change between versions.
  bool uses(String column) =>
      _keys.any((key) => key.uses(column)) ||
      _parts.any((part) => part.source?.uses(column) ?? false);
}

/// One aggregation's per-group state inside a [LiveGroupBy].
sealed class LiveAgg {
  factory LiveAgg.of(AggPart part) {
    final kernel = part.kernel;
    final source = part.source;
    if (source == null) return _LiveRowCount();
    if (kernel == Kernel.sum || kernel == Kernel.mean) {
      return _LiveSum(source,
          whole: isWhole(source.resultKind), mean: kernel == Kernel.mean);
    }
    return switch (part.aggregation) {
      final Monoid<Object?, Object?, Object?> monoid =>
        _livePart(monoid, source),
      final Derived<Object?, Object?> derived => _LiveDerived(derived, [
          for (final part in derived.parts) _livePart(part, source),
        ]),
      QuantileAggregation(:final fraction) =>
        LiveQuantile(source, fraction, whole: isWhole(source.resultKind)),
      final other => throw ArgumentError.value(
          other, 'aggregation', 'Build aggregations from Monoid or Derived'),
    };
  }

  /// Folds a new chunk's rows into their groups; ids of -1 are skipped.
  /// [values] holds the source's values for [chunk], or `null` when rows
  /// are counted.
  void addChunk(Series<Object?>? values, FrameSegment chunk, Int32List ids,
      int groupCount);

  /// Takes back [row] of [chunk], which belonged to [group]. Its entry in
  /// [ids] is already -1.
  void remove(FrameSegment chunk, int row, int group, Int32List ids);

  /// Takes [row] of [chunk] into [group], after an edit; its entry in
  /// [ids] is already [group].
  void addRow(
      FrameSegment chunk, int row, int group, Int32List ids, int groupCount);

  /// One result per group id, including groups with no live rows.
  List<Object?> results(int groupCount, LiveGroupBy owner);
}

/// The live state for one monoid over [source], at that monoid's own tier.
LiveAgg _livePart(
    Monoid<Object?, Object?, Object?> monoid, Expr<Object?> source) {
  if (monoid is Builtin && source.resultKind.isNumeric) {
    final kernel = (monoid as Builtin).kernel;
    final whole = isWhole(source.resultKind);
    if (kernel == Kernel.sum) {
      return _LiveSum(source, whole: whole, mean: false);
    }
    if (kernel == Kernel.count) {
      return _LiveSum(source, whole: whole, mean: false, counting: true);
    }
  }
  return monoid is CommGroup<Object?, Object?, Object?>
      ? _LiveGroupMonoid(monoid, source)
      : _LiveChunkMonoid(monoid, source);
}

/// A [Derived] aggregation: each part keeps its own live state at its own
/// tier, and the formula runs per group on read.
final class _LiveDerived implements LiveAgg {
  final Derived<Object?, Object?> derived;
  final List<LiveAgg> parts;

  _LiveDerived(this.derived, this.parts);

  @override
  void addChunk(Series<Object?>? values, FrameSegment chunk, Int32List ids,
      int groupCount) {
    for (final part in parts) {
      part.addChunk(values, chunk, ids, groupCount);
    }
  }

  @override
  void remove(FrameSegment chunk, int row, int group, Int32List ids) {
    for (final part in parts) {
      part.remove(chunk, row, group, ids);
    }
  }

  @override
  void addRow(
      FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
    for (final part in parts) {
      part.addRow(chunk, row, group, ids, groupCount);
    }
  }

  @override
  List<Object?> results(int groupCount, LiveGroupBy owner) {
    final results = [for (final part in parts) part.results(groupCount, owner)];
    return [
      for (var group = 0; group < groupCount; group++)
        derived.compute([for (final result in results) result[group]]),
    ];
  }
}

/// [Agg.count]: read straight from the live row counts.
final class _LiveRowCount implements LiveAgg {
  @override
  void addChunk(Series<Object?>? values, FrameSegment chunk, Int32List ids,
      int groupCount) {}

  @override
  void remove(FrameSegment chunk, int row, int group, Int32List ids) {}

  @override
  void addRow(
      FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {}

  @override
  List<Object?> results(int groupCount, LiveGroupBy owner) =>
      Int64List.sublistView(growInts(owner._rows, groupCount), 0, groupCount);
}

/// Built-in sum and mean: typed arrays, exact for whole numbers.
final class _LiveSum implements LiveAgg {
  final Expr<Object?> source;
  final bool whole;
  final bool mean;

  // answer with the per-group value counts instead of the sums
  final bool counting;
  Int64List _wholeSums = Int64List(0);
  // each group's sum and dropped error, side by side
  Float64List _decimalTotals = Float64List(0);
  Int64List _counts = Int64List(0);

  _LiveSum(this.source,
      {required this.whole, required this.mean, this.counting = false});

  @override
  void addChunk(Series<Object?>? values, FrameSegment chunk, Int32List ids,
      int groupCount) {
    final series = values!;
    final nulls = series.nulls;
    final counts = _counts = growInts(_counts, groupCount);
    if (whole) {
      final sums = _wholeSums = growInts(_wholeSums, groupCount);
      switch (series) {
        case IntSeries(:final tensor):
          sumInts(tensor.buffer, tensor.offset, ids, nulls, sums, counts);
        case LongSeries(:final tensor):
          sumLongs(tensor.buffer, tensor.offset, ids, nulls, sums, counts);
        default:
          throw StateError('Not a whole-number series');
      }
    } else {
      final totals =
          _decimalTotals = growDoubles(_decimalTotals, 2 * groupCount);
      switch (series) {
        case FloatSeries(:final tensor):
          sumFloats(tensor.buffer, tensor.offset, ids, nulls, totals, counts);
        case DoubleSeries(:final tensor):
          sumDoubles(tensor.buffer, tensor.offset, ids, nulls, totals, counts);
        default:
          throw StateError('Not a decimal series');
      }
    }
  }

  @override
  void remove(FrameSegment chunk, int row, int group, Int32List ids) {
    final value = source.valueAt(chunk, row);
    if (value == null) return;
    _counts[group]--;
    if (whole) {
      _wholeSums[group] -= value as int;
    } else {
      _addDecimal(group, -(value as double));
    }
  }

  @override
  void addRow(
      FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
    final counts = _counts = growInts(_counts, groupCount);
    _wholeSums = growInts(_wholeSums, groupCount);
    _decimalTotals = growDoubles(_decimalTotals, 2 * groupCount);
    final value = source.valueAt(chunk, row);
    if (value == null) return;
    counts[group]++;
    if (whole) {
      _wholeSums[group] += value as int;
    } else {
      _addDecimal(group, value as double);
    }
  }

  /// Adds [value] to [group]'s decimal sum, keeping the dropped error.
  void _addDecimal(int group, double value) {
    final at = group << 1;
    final sum = _decimalTotals[at];
    final total = sum + value;
    _decimalTotals[at + 1] += lostAdding(sum, value, total);
    _decimalTotals[at] = total;
  }

  @override
  List<Object?> results(int groupCount, LiveGroupBy owner) {
    final counts = _counts = growInts(_counts, groupCount);
    final wholeSums = _wholeSums = growInts(_wholeSums, groupCount);
    _decimalTotals = growDoubles(_decimalTotals, 2 * groupCount);
    if (counting) return Int64List.sublistView(counts, 0, groupCount);
    final decimalSums = withErrors(_decimalTotals, whole ? 0 : groupCount);
    if (!mean) {
      return whole
          ? Int64List.sublistView(wholeSums, 0, groupCount)
          : decimalSums;
    }
    return [
      for (var group = 0; group < groupCount; group++)
        counts[group] == 0
            ? null
            : (whole ? wholeSums[group] : decimalSums[group]) / counts[group],
    ];
  }
}

/// Any [CommGroup]: one state per group, deletes apply the inverse.
final class _LiveGroupMonoid implements LiveAgg {
  final CommGroup<Object?, Object?, Object?> monoid;
  final Expr<Object?> source;
  final List<Object?> _states = [];

  _LiveGroupMonoid(this.monoid, this.source);

  void _grow(int groupCount) {
    while (_states.length < groupCount) {
      _states.add(monoid.identity);
    }
  }

  @override
  void addChunk(Series<Object?>? values, FrameSegment chunk, Int32List ids,
      int groupCount) {
    _grow(groupCount);
    final series = values!;
    for (var row = 0; row < ids.length; row++) {
      final group = ids[row];
      if (group < 0) continue;
      final value = series.valueAt(row);
      if (value == null) continue;
      _states[group] = monoid.combine(_states[group], monoid.lift(value));
    }
  }

  @override
  void remove(FrameSegment chunk, int row, int group, Int32List ids) {
    final value = source.valueAt(chunk, row);
    if (value == null) return;
    _states[group] =
        monoid.combine(_states[group], monoid.inverse(monoid.lift(value)));
  }

  @override
  void addRow(
      FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
    _grow(groupCount);
    final value = source.valueAt(chunk, row);
    if (value == null) return;
    _states[group] = monoid.combine(_states[group], monoid.lift(value));
  }

  @override
  List<Object?> results(int groupCount, LiveGroupBy owner) {
    _grow(groupCount);
    return [for (final state in _states) monoid.result(state)];
  }
}

/// Any other [Monoid]: per group, a partial state for each chunk it has
/// rows in.
///
/// Appends join new partials onto group totals in order. A delete refolds
/// one group's rows in one chunk and marks the group; a marked group is
/// rejoined from its own partials on the next read, so the cost depends on
/// how many chunks that group spans, not on the size of the frame.
///
/// For a [Selective] monoid, deleting a value no partial picked does
/// nothing, and the group is only rejoined when its total picked it.
///
/// Partials are kept in insertion order, which is chunk order: chunks are
/// absorbed in order, and a partial is only ever updated or dropped, never
/// re-added, since deleting rows can't give a chunk new values.
final class _LiveChunkMonoid implements LiveAgg {
  final Monoid<Object?, Object?, Object?> monoid;
  final Expr<Object?> source;

  // group id -> chunk id -> partial, in chunk order
  final List<Map<int, Object?>> _partials = [];
  final List<Object?> _totals = [];
  final Set<int> _dirty = {};

  // groups given a partial out of chunk order by an edit
  final Set<int> _unordered = {};

  _LiveChunkMonoid(this.monoid, this.source);

  void _grow(int groupCount) {
    while (_totals.length < groupCount) {
      _totals.add(monoid.identity);
      _partials.add(<int, Object?>{});
    }
  }

  @override
  void addChunk(Series<Object?>? values, FrameSegment chunk, Int32List ids,
      int groupCount) {
    _grow(groupCount);
    final series = values!;
    final partial = <int, Object?>{};
    for (var row = 0; row < ids.length; row++) {
      final group = ids[row];
      if (group < 0) continue;
      final value = series.valueAt(row);
      if (value == null) continue;
      partial[group] =
          monoid.combine(partial[group] ?? monoid.identity, monoid.lift(value));
    }
    // a new chunk comes after every existing one, so order is kept
    partial.forEach((group, state) {
      _partials[group][chunk.id] = state;
      if (!_dirty.contains(group)) {
        _totals[group] = monoid.combine(_totals[group], state);
      }
    });
  }

  @override
  void remove(FrameSegment chunk, int row, int group, Int32List ids) {
    final series = source.series(chunk);
    var keepTotal = false;
    if (monoid is Selective<Object?, Object?, Object?>) {
      // a picked partial only changes when its picked value goes
      final value = series.valueAt(row);
      if (value == null) return;
      final removed = monoid.lift(value);
      if (removed != _partials[group][chunk.id]) return;
      keepTotal = !_dirty.contains(group) && removed != _totals[group];
    }
    var state = monoid.identity;
    var any = false;
    for (var at = 0; at < ids.length; at++) {
      if (ids[at] != group) continue;
      final value = series.valueAt(at);
      if (value == null) continue;
      state = monoid.combine(state, monoid.lift(value));
      any = true;
    }
    if (any) {
      _partials[group][chunk.id] = state;
    } else {
      _partials[group].remove(chunk.id);
    }
    if (!keepTotal) _dirty.add(group);
  }

  @override
  void addRow(
      FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
    _grow(groupCount);
    final value = source.valueAt(chunk, row);
    if (value == null) return;
    final partials = _partials[group];
    final monoid = this.monoid;
    if (monoid is CommMonoid<Object?, Object?, Object?>) {
      // order doesn't matter: the value joins its chunk and group directly
      final added = monoid.lift(value);
      partials[chunk.id] =
          monoid.combine(partials[chunk.id] ?? monoid.identity, added);
      if (!_dirty.contains(group)) {
        _totals[group] = monoid.combine(_totals[group], added);
      }
      return;
    }
    // in row order: refold the group's rows in this chunk
    final series = source.series(chunk);
    var state = monoid.identity;
    for (var at = 0; at < ids.length; at++) {
      if (ids[at] != group) continue;
      final value = series.valueAt(at);
      if (value == null) continue;
      state = monoid.combine(state, monoid.lift(value));
    }
    // a partial new to this group may sit out of chunk order
    if (!partials.containsKey(chunk.id)) _unordered.add(group);
    partials[chunk.id] = state;
    _dirty.add(group);
  }

  @override
  List<Object?> results(int groupCount, LiveGroupBy owner) {
    _grow(groupCount);
    if (_unordered.isNotEmpty) {
      final chunks = owner._frame.chunks;
      for (final group in _unordered) {
        final partials = _partials[group];
        _partials[group] = {
          for (final chunk in chunks)
            if (partials.containsKey(chunk.id)) chunk.id: partials[chunk.id],
        };
      }
      _unordered.clear();
    }
    for (final group in _dirty) {
      var total = monoid.identity;
      for (final state in _partials[group].values) {
        total = monoid.combine(total, state);
      }
      _totals[group] = total;
    }
    _dirty.clear();
    return [for (final total in _totals) monoid.result(total)];
  }
}

/// Quantiles per group of a [LiveGroupBy]: two heaps per group.
final class LiveQuantile implements LiveAgg {
  final Expr<Object?> source;
  final bool whole;
  final double fraction;
  final List<QuantileKeys> _groups = [];

  LiveQuantile(this.source, this.fraction, {required this.whole});

  void _grow(int groupCount) {
    while (_groups.length < groupCount) {
      _groups.add(QuantileKeys(fraction));
    }
  }

  @override
  void addChunk(Series<Object?>? values, FrameSegment chunk, Int32List ids,
      int groupCount) {
    _grow(groupCount);
    final series = values!;
    for (var row = 0; row < series.length; row++) {
      final id = ids[row];
      if (id < 0) continue;
      final value = series.valueAt(row);
      if (value != null) _groups[id].add(orderKey(value, whole));
    }
  }

  @override
  void remove(FrameSegment chunk, int row, int group, Int32List ids) {
    final value = source.valueAt(chunk, row);
    if (value != null) _groups[group].remove(orderKey(value, whole));
  }

  @override
  void addRow(
      FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
    _grow(groupCount);
    final value = source.valueAt(chunk, row);
    if (value != null) _groups[group].add(orderKey(value, whole));
  }

  @override
  List<Object?> results(int groupCount, LiveGroupBy owner) {
    _grow(groupCount);
    return [
      for (var g = 0; g < groupCount; g++) _groups[g].value(whole: whole),
    ];
  }
}
