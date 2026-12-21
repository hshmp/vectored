part of 'data_frame.dart';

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
  final List<_AggPart> _parts;

  late _GroupEncoder _encoder;

  // group id of every row, per chunk id; deleted rows hold -1
  final Map<int, Int32List> _ids = {};

  // live rows per group
  Int64List _rows = Int64List(0);
  int _liveGroups = 0;
  late List<_LiveAgg> _states;
  int _layout = -1;
  bool _closed = false;

  LiveGroupBy._(this._frame, this._keys, this._aggs)
      : _parts = _AggPart._distinct(_aggs) {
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
      chunkSize: _frame._chunkSize,
      workers: _frame._workers,
    );
    final results = <_AggPart, List<Object?>>{
      for (var i = 0; i < _parts.length; i++)
        _parts[i]: _states[i].results(groupCount, this),
    };
    output._load([
      for (final values in keys) [for (final group in live) values[group]],
      for (final agg in _aggs)
        () {
          final values = agg._perGroup(results, groupCount);
          return [for (final group in live) values[group]];
        }(),
    ]);
    return output;
  }

  /// Stops keeping this result current; reading it afterwards throws.
  void close() {
    _closed = true;
    _frame._liveGroups.remove(this);
  }

  /// Brings the result up to date with the frame before a read.
  void _sync() {
    if (_closed) throw StateError('This live group-by was closed');
    _frame._flushPending();
    if (_layout != _frame._layout) _rebuild();
  }

  void _rebuild() {
    _encoder = _GroupEncoder(_keys);
    _ids.clear();
    _rows = Int64List(0);
    _liveGroups = 0;
    _states = [for (final part in _parts) _LiveAgg.of(part)];
    _layout = _frame._layout;
    for (final chunk in _frame._chunks) {
      _absorb(chunk, _frame._deleted[chunk.id]);
    }
  }

  /// Notes a chunk the frame just added.
  void _onChunkAdded(_FrameSegment chunk) {
    // after a compaction the next read rebuilds everything
    if (_layout != _frame._layout) return;
    _absorb(chunk, null);
  }

  void _absorb(_FrameSegment chunk, Bitset? deleted) {
    final ids = _encoder.encode(chunk, deleted);
    _ids[chunk.id] = ids;
    final groupCount = _encoder.groupCount;
    final rows = _rows = _growInts(_rows, groupCount);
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
          source == null ? null : values[source] ??= source._series(chunk);
      _states[i].addChunk(series, chunk, ids, groupCount);
    }
  }

  /// Notes that [row] of [chunk] was just deleted.
  void _onRowDeleted(_FrameSegment chunk, int row) {
    if (_layout != _frame._layout) return;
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
  /// that may belong to another group; [_onRowDeleted] took it out first.
  void _onRowAdded(_FrameSegment chunk, int row) {
    if (_layout != _frame._layout) return;
    final ids = _ids[chunk.id]!;
    // look up just this row's keys: every other row counts as skipped
    final others = ~(Bitset(chunk.length)..set(row));
    final group = _encoder.encode(chunk, others)[row];
    if (group < 0) return;
    ids[row] = group;
    final groupCount = _encoder.groupCount;
    final rows = _rows = _growInts(_rows, groupCount);
    if (rows[group]++ == 0) _liveGroups++;
    for (var i = 0; i < _parts.length; i++) {
      _states[i].addRow(chunk, row, group, ids, groupCount);
    }
  }

  /// Whether any key or part reads one of [columns].
  bool _usesAny(Iterable<String> columns) => columns.any(_uses);

  bool _uses(String column) =>
      _keys.any((key) => key._uses(column)) ||
      _parts.any((part) => part.source?._uses(column) ?? false);
}

/// One aggregation's per-group state inside a [LiveGroupBy].
sealed class _LiveAgg {
  factory _LiveAgg.of(_AggPart part) {
    final kernel = part.kernel;
    final source = part.source;
    if (source == null) return _LiveRowCount();
    if (kernel == _Kernel.sum || kernel == _Kernel.mean) {
      return _LiveSum(source,
          whole: _isWhole(source._kind), mean: kernel == _Kernel.mean);
    }
    return switch (part.aggregation) {
      final Monoid<Object?, Object?, Object?> monoid =>
        _livePart(monoid, source),
      final Derived<Object?, Object?> derived => _LiveDerived(derived, [
          for (final part in derived.parts) _livePart(part, source),
        ]),
      _MedianAggregation() =>
        _LiveMedian(source, whole: _isWhole(source._kind)),
      final other => throw ArgumentError.value(
          other, 'aggregation', 'Build aggregations from Monoid or Derived'),
    };
  }

  /// Folds a new chunk's rows into their groups; ids of -1 are skipped.
  /// [values] holds the source's values for [chunk], or `null` when rows
  /// are counted.
  void addChunk(Series<Object?>? values, _FrameSegment chunk, Int32List ids,
      int groupCount);

  /// Takes back [row] of [chunk], which belonged to [group]. Its entry in
  /// [ids] is already -1.
  void remove(_FrameSegment chunk, int row, int group, Int32List ids);

  /// Takes [row] of [chunk] into [group], after an edit; its entry in
  /// [ids] is already [group].
  void addRow(
      _FrameSegment chunk, int row, int group, Int32List ids, int groupCount);

  /// One result per group id, including groups with no live rows.
  List<Object?> results(int groupCount, LiveGroupBy owner);
}

/// The live state for one monoid over [source], at that monoid's own tier.
_LiveAgg _livePart(
    Monoid<Object?, Object?, Object?> monoid, Expr<Object?> source) {
  if (monoid is _Builtin && source._kind.isNumeric) {
    final kernel = (monoid as _Builtin).kernel;
    final whole = _isWhole(source._kind);
    if (kernel == _Kernel.sum) {
      return _LiveSum(source, whole: whole, mean: false);
    }
    if (kernel == _Kernel.count) {
      return _LiveSum(source, whole: whole, mean: false, counting: true);
    }
  }
  return monoid is CommGroup<Object?, Object?, Object?>
      ? _LiveGroupMonoid(monoid, source)
      : _LiveChunkMonoid(monoid, source);
}

/// A [Derived] aggregation: each part keeps its own live state at its own
/// tier, and the formula runs per group on read.
final class _LiveDerived implements _LiveAgg {
  final Derived<Object?, Object?> derived;
  final List<_LiveAgg> parts;

  _LiveDerived(this.derived, this.parts);

  @override
  void addChunk(Series<Object?>? values, _FrameSegment chunk, Int32List ids,
      int groupCount) {
    for (final part in parts) {
      part.addChunk(values, chunk, ids, groupCount);
    }
  }

  @override
  void remove(_FrameSegment chunk, int row, int group, Int32List ids) {
    for (final part in parts) {
      part.remove(chunk, row, group, ids);
    }
  }

  @override
  void addRow(
      _FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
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
final class _LiveRowCount implements _LiveAgg {
  @override
  void addChunk(Series<Object?>? values, _FrameSegment chunk, Int32List ids,
      int groupCount) {}

  @override
  void remove(_FrameSegment chunk, int row, int group, Int32List ids) {}

  @override
  void addRow(
      _FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {}

  @override
  List<Object?> results(int groupCount, LiveGroupBy owner) =>
      Int64List.sublistView(_growInts(owner._rows, groupCount), 0, groupCount);
}

/// Built-in sum and mean: typed arrays, exact for whole numbers.
final class _LiveSum implements _LiveAgg {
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
  void addChunk(Series<Object?>? values, _FrameSegment chunk, Int32List ids,
      int groupCount) {
    final series = values!;
    final nulls = series.nulls;
    final counts = _counts = _growInts(_counts, groupCount);
    if (whole) {
      final sums = _wholeSums = _growInts(_wholeSums, groupCount);
      switch (series) {
        case IntSeries(:final tensor):
          _sumInts(tensor.buffer, tensor.offset, ids, nulls, sums, counts);
        case LongSeries(:final tensor):
          _sumLongs(tensor.buffer, tensor.offset, ids, nulls, sums, counts);
        default:
          throw StateError('Not a whole-number series');
      }
    } else {
      final totals =
          _decimalTotals = _growDoubles(_decimalTotals, 2 * groupCount);
      switch (series) {
        case FloatSeries(:final tensor):
          _sumFloats(tensor.buffer, tensor.offset, ids, nulls, totals, counts);
        case DoubleSeries(:final tensor):
          _sumDoubles(tensor.buffer, tensor.offset, ids, nulls, totals, counts);
        default:
          throw StateError('Not a decimal series');
      }
    }
  }

  @override
  void remove(_FrameSegment chunk, int row, int group, Int32List ids) {
    final value = source._valueAt(chunk, row);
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
      _FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
    final counts = _counts = _growInts(_counts, groupCount);
    _wholeSums = _growInts(_wholeSums, groupCount);
    _decimalTotals = _growDoubles(_decimalTotals, 2 * groupCount);
    final value = source._valueAt(chunk, row);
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
    _decimalTotals[at + 1] += _lostAdding(sum, value, total);
    _decimalTotals[at] = total;
  }

  @override
  List<Object?> results(int groupCount, LiveGroupBy owner) {
    final counts = _counts = _growInts(_counts, groupCount);
    final wholeSums = _wholeSums = _growInts(_wholeSums, groupCount);
    _decimalTotals = _growDoubles(_decimalTotals, 2 * groupCount);
    if (counting) return Int64List.sublistView(counts, 0, groupCount);
    final decimalSums = _withErrors(_decimalTotals, whole ? 0 : groupCount);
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
final class _LiveGroupMonoid implements _LiveAgg {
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
  void addChunk(Series<Object?>? values, _FrameSegment chunk, Int32List ids,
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
  void remove(_FrameSegment chunk, int row, int group, Int32List ids) {
    final value = source._valueAt(chunk, row);
    if (value == null) return;
    _states[group] =
        monoid.combine(_states[group], monoid.inverse(monoid.lift(value)));
  }

  @override
  void addRow(
      _FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
    _grow(groupCount);
    final value = source._valueAt(chunk, row);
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
final class _LiveChunkMonoid implements _LiveAgg {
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
  void addChunk(Series<Object?>? values, _FrameSegment chunk, Int32List ids,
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
  void remove(_FrameSegment chunk, int row, int group, Int32List ids) {
    final series = source._series(chunk);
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
      _FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
    _grow(groupCount);
    final value = source._valueAt(chunk, row);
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
    final series = source._series(chunk);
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
      final chunks = owner._frame._chunks;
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
