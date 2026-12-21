part of 'data_frame.dart';

// The median: not a monoid, as no partial result of a chunk can be joined
// with another's. A one-off median collects the values and selects the
// middle; a tracked one keeps them in two heaps that follow every edit.

/// The middle value of numbers, the mean of the two middle ones when their
/// count is even; see [NumberAggregations.median].
final class _MedianAggregation implements Aggregation<num, double?> {
  const _MedianAggregation();

  @override
  String toString() => 'median';
}

const _median = _MedianAggregation();

/// The order key of every live, present value of [series] in rows
/// `[0, series.length)`, appended to [into] from [at]; returns the new
/// end, growing [into] through [grow] as needed. Whole numbers are their
/// own keys; decimals use [keyOfDouble].
(Int64List, int) _medianKeys(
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
int _medianKey(Object value, bool whole) =>
    whole ? value as int : keyOfDouble((value as num).toDouble());

/// The median of [source] over [frame]'s live rows, by selection.
double? _scanMedian(DataFrame frame, Expr<Object?> source) {
  var keys = Int64List(0);
  var count = 0;
  for (final chunk in frame._chunks) {
    (keys, count) = _medianKeys(
        source._series(chunk), frame._deleted[chunk.id], keys, count);
  }
  return medianOfKeys(keys, 0, count, whole: _isWhole(source._kind));
}

/// A tracked median: every live value in two heaps, so adding, deleting
/// and editing a row cost about `log n`, and reading costs nothing.
final class _MedianTracker extends _Tracker {
  final bool whole;
  MedianKeys _keys = MedianKeys();

  _MedianTracker({required this.whole});

  @override
  void warmUp(DataFrame frame, Expr<Object?> source) {
    warm = true;
    var keys = Int64List(0);
    var count = 0;
    for (final chunk in frame._chunks) {
      (keys, count) = _medianKeys(
          source._series(chunk), frame._deleted[chunk.id], keys, count);
    }
    // built from sorted keys at once, not one push at a time
    _keys = MedianKeys.of(keys, count);
  }

  @override
  void addChunk(_FrameSegment chunk, Expr<Object?> source, Bitset? deleted) {
    final (keys, count) =
        _medianKeys(source._series(chunk), deleted, Int64List(0), 0);
    for (var i = 0; i < count; i++) {
      _keys.add(keys[i]);
    }
  }

  @override
  void remove(Object value, _FrameSegment chunk, DataFrame frame,
          Expr<Object?> source) =>
      _keys.remove(_medianKey(value, whole));

  @override
  void replace(Object? old, Object? value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source) {
    if (old != null) _keys.remove(_medianKey(old, whole));
    if (value != null) _keys.add(_medianKey(value, whole));
  }

  @override
  Object? result(Aggregation<Object?, Object?> aggregation, DataFrame frame,
          Expr<Object?> source) =>
      _keys.median(whole: whole);

  @override
  _Tracker copy() => _MedianTracker(whole: whole)
    .._keys = _keys.copy()
    ..warm = warm;

  @override
  _Tracker fresh() => _MedianTracker(whole: whole);

  @override
  _Tracker merge(_Tracker other) {
    final left = _keys.liveKeys();
    final right = (other as _MedianTracker)._keys.liveKeys();
    final both = Int64List(left.length + right.length)
      ..setRange(0, left.length, left)
      ..setRange(left.length, left.length + right.length, right);
    return _MedianTracker(whole: whole)
      .._keys = MedianKeys.of(both, both.length);
  }
}

/// Medians per group: each row's key is kept with its group, and at the
/// end the keys are put in group order and each group's middle selected.
final class _MedianAccumulator extends _Accumulator {
  final bool whole;
  Int64List _keys = Int64List(0);
  Int32List _groups = Int32List(0);
  int _count = 0;

  _MedianAccumulator({required this.whole});

  @override
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk) {
    final series = values!;
    final start = _count;
    // keys of every row, then those of rows outside any group dropped
    final (keys, end) = _medianKeys(series, null, _keys, start);
    _keys = keys;
    if (_groups.length < _keys.length) {
      _groups = Int32List(_keys.length)..setRange(0, _count, _groups);
    }
    final nulls = series.nulls;
    var at = start;
    var read = start;
    for (var row = 0; row < series.length; row++) {
      if (nulls != null && nulls[row]) continue;
      final key = _keys[read++];
      final id = ids[row];
      if (id < 0) continue;
      _keys[at] = key;
      _groups[at++] = id;
    }
    assert(read == end);
    _count = at;
  }

  @override
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks) {
    // a counting sort by group, then one selection per group's stretch
    final starts = Int32List(groupCount + 1);
    for (var i = 0; i < _count; i++) {
      starts[_groups[i] + 1]++;
    }
    for (var g = 0; g < groupCount; g++) {
      starts[g + 1] += starts[g];
    }
    final sorted = Int64List(_count);
    final fill = Int32List.fromList(starts);
    for (var i = 0; i < _count; i++) {
      sorted[fill[_groups[i]]++] = _keys[i];
    }
    return [
      for (var g = 0; g < groupCount; g++)
        medianOfKeys(sorted, starts[g], starts[g + 1], whole: whole),
    ];
  }
}

/// Medians per group of a [LiveGroupBy]: two heaps per group.
final class _LiveMedian implements _LiveAgg {
  final Expr<Object?> source;
  final bool whole;
  final List<MedianKeys> _groups = [];

  _LiveMedian(this.source, {required this.whole});

  void _grow(int groupCount) {
    while (_groups.length < groupCount) {
      _groups.add(MedianKeys());
    }
  }

  @override
  void addChunk(Series<Object?>? values, _FrameSegment chunk, Int32List ids,
      int groupCount) {
    _grow(groupCount);
    final series = values!;
    for (var row = 0; row < series.length; row++) {
      final id = ids[row];
      if (id < 0) continue;
      final value = series.valueAt(row);
      if (value != null) _groups[id].add(_medianKey(value, whole));
    }
  }

  @override
  void remove(_FrameSegment chunk, int row, int group, Int32List ids) {
    final value = source._valueAt(chunk, row);
    if (value != null) _groups[group].remove(_medianKey(value, whole));
  }

  @override
  void addRow(
      _FrameSegment chunk, int row, int group, Int32List ids, int groupCount) {
    _grow(groupCount);
    final value = source._valueAt(chunk, row);
    if (value != null) _groups[group].add(_medianKey(value, whole));
  }

  @override
  List<Object?> results(int groupCount, LiveGroupBy owner) {
    _grow(groupCount);
    return [
      for (var g = 0; g < groupCount; g++) _groups[g].median(whole: whole),
    ];
  }
}
