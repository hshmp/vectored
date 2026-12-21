part of 'data_frame.dart';

/// The monoids tracked on one column or expression.
///
/// Tracking is lazy: a tracker starts cold and costs nothing until its
/// result is first read, which counts the live rows once. From then on it
/// is warm, and every edit keeps it current.
final class _ColumnTracking {
  // monoids, and medians, which follow edits in their own way
  final Map<Aggregation<Object?, Object?>, _Tracker> _byMonoid;

  _ColumnTracking() : _byMonoid = {};

  _ColumnTracking._(this._byMonoid);

  /// Count, sum, min and max: the totals every numeric column keeps,
  /// with the sum whole or decimal like the column.
  static List<Monoid<Object?, Object?, Object?>> numericDefaults(
          ColumnKind kind) =>
      _sumsWhole(kind) ? _wholeDefaults : _decimalDefaults;

  static final List<Monoid<Object?, Object?, Object?>> _wholeDefaults = [
    Monoids.count,
    Monoids.wholeSum,
    Monoids.min<num>(),
    Monoids.max<num>(),
  ];

  static final List<Monoid<Object?, Object?, Object?>> _decimalDefaults = [
    Monoids.count,
    Monoids.decimalSum,
    Monoids.min<num>(),
    Monoids.max<num>(),
  ];

  /// Whether any monoid is tracked.
  bool get isEmpty => _byMonoid.isEmpty;

  /// Whether every default total of a column of [kind] is tracked.
  bool hasDefaults(ColumnKind kind) =>
      numericDefaults(kind).every(_byMonoid.containsKey);

  _Tracker? operator [](Aggregation<Object?, Object?> monoid) =>
      _byMonoid[monoid];

  bool contains(Aggregation<Object?, Object?> monoid) =>
      _byMonoid.containsKey(monoid);

  /// Each tracker once; min and max share one.
  Iterable<_Tracker> get _trackers => _byMonoid.values.toSet();

  /// Whether any tracker is warm, so edits have work to do.
  bool get anyWarm => _byMonoid.values.any((tracker) => tracker.warm);

  /// Starts tracking [monoid] on a column of [kind]. Nothing is counted
  /// until the result is first read.
  void add(Aggregation<Object?, Object?> monoid, ColumnKind kind,
      DataFrame frame, Expr<Object?> source) {
    if (_byMonoid.containsKey(monoid)) return;
    _byMonoid[monoid] = _trackerFor(monoid, kind);
  }

  void remove(Aggregation<Object?, Object?> monoid) => _byMonoid.remove(monoid);

  _Tracker _trackerFor(Aggregation<Object?, Object?> monoid, ColumnKind kind) {
    if (monoid is _MedianAggregation) {
      return _MedianTracker(whole: _isWhole(kind));
    }
    monoid as Monoid<Object?, Object?, Object?>;
    if (monoid is _Builtin) {
      final kernel = (monoid as _Builtin).kernel;
      if ((kernel == _Kernel.min || kernel == _Kernel.max) && kind.isNumeric) {
        // min and max share one extreme tracker
        return _sharedExtreme(monoid) ?? _ExtremeTracker();
      }
    }
    if (monoid is CommGroup<Object?, Object?, Object?>) {
      return _GroupTracker(monoid);
    }
    return _ChunkTracker(monoid);
  }

  _Tracker? _sharedExtreme(Monoid<Object?, Object?, Object?> monoid) {
    for (final tracker in _byMonoid.values) {
      if (tracker is _ExtremeTracker) return tracker;
    }
    return null;
  }

  /// Folds a new chunk into every warm tracker.
  void addChunk(_FrameSegment chunk, Expr<Object?> source, Bitset? deleted) {
    for (final tracker in _trackers) {
      if (tracker.warm) tracker.addChunk(chunk, source, deleted);
    }
  }

  /// Removes [value], whose row in [chunk] was just deleted.
  void removeValue(Object value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source) {
    for (final tracker in _trackers) {
      if (tracker.warm) tracker.remove(value, chunk, frame, source);
    }
  }

  /// Swaps [old] for [value] in every warm tracker, after the edit of one
  /// row of [chunk]; either may be `null`.
  void replaceValue(Object? old, Object? value, _FrameSegment chunk,
      DataFrame frame, Expr<Object?> source) {
    if (old == value) return;
    for (final tracker in _trackers) {
      if (tracker.warm) tracker.replace(old, value, chunk, frame, source);
    }
  }

  /// Marks per-chunk partial results as needing a rebuild, after the
  /// frame's chunks were reorganised.
  void chunksChanged() {
    for (final tracker in _trackers) {
      if (tracker is _ChunkTracker) tracker.stale = true;
      if (tracker is _ExtremeTracker) tracker.chunksChanged();
    }
  }

  /// The same monoids, with empty trackers.
  _ColumnTracking fresh() => _remap((tracker) => tracker.fresh());

  /// The same monoids and results, for a frame holding the same rows.
  _ColumnTracking copy() => _remap((tracker) => tracker.copy());

  _ColumnTracking _remap(_Tracker Function(_Tracker) map) {
    final mapped = <_Tracker, _Tracker>{};
    return _ColumnTracking._({
      for (final MapEntry(:key, :value) in _byMonoid.entries)
        key: mapped.putIfAbsent(value, () => map(value)),
    });
  }

  /// The monoids tracked by both, with results joined left then right.
  _ColumnTracking merge(_ColumnTracking right) {
    final merged = <_Tracker, _Tracker>{};
    return _ColumnTracking._({
      for (final MapEntry(:key, :value) in _byMonoid.entries)
        if (right._byMonoid[key] case final other?)
          key: merged.putIfAbsent(
              value,
              () => value.warm && other.warm
                  ? (value.merge(other)..warm = true)
                  : value.fresh()),
    });
  }
}

/// Keeps one monoid's result current for one column.
sealed class _Tracker {
  /// Set when the result can no longer be trusted, such as an infinite
  /// value in a running decimal sum; the frame then scans instead.
  bool broken = false;

  /// Whether this tracker has counted the live rows and follows edits;
  /// cold trackers do no work until [warmUp].
  bool warm = false;

  /// Counts [frame]'s live rows once, so the result can be read.
  void warmUp(DataFrame frame, Expr<Object?> source) {
    warm = true;
    for (final chunk in frame._chunks) {
      addChunk(chunk, source, frame._deleted[chunk.id]);
    }
  }

  /// Folds the live rows of a new [chunk] into the result.
  void addChunk(_FrameSegment chunk, Expr<Object?> source, Bitset? deleted);

  /// Removes [value], whose row in [chunk] is already marked deleted.
  void remove(
      Object value, _FrameSegment chunk, DataFrame frame, Expr<Object?> source);

  /// Swaps [old] for [value] after an edit of one row of [chunk], whose
  /// data already holds [value]; either may be `null`.
  void replace(Object? old, Object? value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source);

  /// The current answer for [monoid].
  Object? result(Aggregation<Object?, Object?> monoid, DataFrame frame,
      Expr<Object?> source);

  /// The same result, for a frame holding the same rows.
  _Tracker copy();

  /// An empty tracker for the same monoid.
  _Tracker fresh();

  /// The result of this frame's rows followed by [other]'s.
  _Tracker merge(_Tracker other);
}

/// Folds the live, non-null values of [series] with [monoid], in row order.
///
/// Built-in count and sum use typed fast paths.
Object? _foldSeries(Monoid<Object?, Object?, Object?> monoid,
    Series<Object?> series, Bitset? deleted) {
  if (monoid is _Builtin && deleted == null) {
    switch ((monoid as _Builtin).kernel) {
      case _Kernel.count:
        return series.length - series.nullCount;
      // nulls hold a zero placeholder, so typed sums skip nothing
      case _Kernel.sum when series is IntSeries || series is LongSeries:
        return DataFrame._typedSum(series);
      case _Kernel.sum:
        switch (series) {
          case FloatSeries(:final tensor):
            final (sum, error) = SimdOps.sumFloatWithError(
                tensor.buffer, tensor.offset, series.length);
            return (sum: sum, error: error);
          case DoubleSeries(:final tensor):
            final (sum, error) = SimdOps.sumDoubleWithError(
                tensor.buffer, tensor.offset, series.length);
            return (sum: sum, error: error);
          default:
        }
      default:
    }
  }
  // chunks with deleted rows: typed loops that skip them
  if (monoid is _Builtin &&
      (monoid as _Builtin).kernel == _Kernel.sum &&
      deleted != null) {
    final last = series.length - 1;
    switch (series) {
      case IntSeries(:final tensor):
        return _sumWhole(tensor.buffer, tensor.offset, deleted, 0, last);
      case LongSeries(:final tensor):
        return _sumWhole(tensor.buffer, tensor.offset, deleted, 0, last);
      case FloatSeries(:final tensor):
        return _sumDecimal(tensor.buffer, tensor.offset, deleted, 0, last);
      case DoubleSeries(:final tensor):
        return _sumDecimal(tensor.buffer, tensor.offset, deleted, 0, last);
      default:
    }
  }
  var state = monoid.identity;
  for (var row = 0; row < series.length; row++) {
    if (deleted != null && deleted[row]) continue;
    final value = series.valueAt(row);
    if (value == null) continue;
    state = monoid.combine(state, monoid.lift(value));
  }
  return state;
}

/// Whether [state] from a built-in monoid on decimals has overflowed into
/// infinity or NaN, where undoing a value no longer works.
bool _unsafeState(Object? state) =>
    state is double && !state.isFinite ||
    state is DecimalTotal && !state.sum.isFinite ||
    state is (num, int) && state.$1 is double && !(state.$1 as double).isFinite;

/// A [CommGroup]: deletes apply the inverse in constant time.
final class _GroupTracker extends _Tracker {
  final CommGroup<Object?, Object?, Object?> monoid;
  Object? state;

  _GroupTracker(this.monoid) : state = monoid.identity;

  @override
  void addChunk(_FrameSegment chunk, Expr<Object?> source, Bitset? deleted) {
    if (broken) return;
    final part = _foldSeries(monoid, source._series(chunk), deleted);
    state = monoid.combine(state, part);
    if (monoid is _Builtin && _unsafeState(state)) broken = true;
  }

  @override
  void remove(Object value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source) {
    if (broken) return;
    state = monoid.combine(state, monoid.inverse(monoid.lift(value)));
  }

  @override
  void replace(Object? old, Object? value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source) {
    if (broken) return;
    if (old != null) {
      state = monoid.combine(state, monoid.inverse(monoid.lift(old)));
    }
    if (value != null) state = monoid.combine(state, monoid.lift(value));
    if (monoid is _Builtin && _unsafeState(state)) broken = true;
  }

  @override
  Object? result(Aggregation<Object?, Object?> monoid, DataFrame frame,
          Expr<Object?> source) =>
      this.monoid.result(state);

  @override
  _Tracker copy() => _GroupTracker(monoid)
    ..state = state
    ..broken = broken
    ..warm = warm;

  @override
  _Tracker fresh() => _GroupTracker(monoid);

  @override
  _Tracker merge(_Tracker other) {
    final right = other as _GroupTracker;
    return _GroupTracker(monoid)
      ..state = monoid.combine(state, right.state)
      ..broken = broken || right.broken;
  }
}

/// Any [Monoid]: keeps one partial result per chunk.
///
/// A delete refolds only its chunk; the answer joins the partials in chunk
/// order, so non-commutative monoids stay correct. For a [Selective]
/// monoid, a delete of a value no partial picked does nothing at all, and
/// one that a chunk picked refolds that chunk without rejoining the total
/// unless the total picked it too.
final class _ChunkTracker extends _Tracker {
  final Monoid<Object?, Object?, Object?> monoid;
  final Map<int, Object?> _partials = {};

  // partials no longer match the frame's chunks; rebuild before reading
  bool stale = false;
  Object? _total;
  bool _totalValid = true;

  _ChunkTracker(this.monoid) : _total = monoid.identity;

  @override
  void addChunk(_FrameSegment chunk, Expr<Object?> source, Bitset? deleted) {
    if (stale) return;
    final part = _foldSeries(monoid, source._series(chunk), deleted);
    _partials[chunk.id] = part;
    // chunks are only ever added at the end
    if (_totalValid) _total = monoid.combine(_total, part);
  }

  @override
  void remove(Object value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source) {
    if (stale) return;
    if (monoid is Selective<Object?, Object?, Object?>) {
      // a picked partial only changes when its picked value goes
      final state = monoid.lift(value);
      if (state != _partials[chunk.id]) return;
      if (_totalValid && state != _total) {
        _partials[chunk.id] = _foldSeries(
            monoid, source._series(chunk), frame._deleted[chunk.id]);
        return;
      }
    }
    _partials[chunk.id] =
        _foldSeries(monoid, source._series(chunk), frame._deleted[chunk.id]);
    _totalValid = false;
  }

  @override
  void replace(Object? old, Object? value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source) {
    if (stale) return;
    final monoid = this.monoid;
    if (monoid is Selective<Object?, Object?, Object?> &&
        monoid is CommMonoid<Object?, Object?, Object?>) {
      // order doesn't matter: unless the old value was picked, the new
      // value just competes with the current picks
      final partial = _partials[chunk.id];
      final removed = old == null ? null : monoid.lift(old);
      if (removed == null || removed != partial) {
        if (value == null) return;
        final added = monoid.lift(value);
        _partials[chunk.id] = monoid.combine(partial, added);
        if (_totalValid) _total = monoid.combine(_total, added);
        return;
      }
      _partials[chunk.id] =
          _foldSeries(monoid, source._series(chunk), frame._deleted[chunk.id]);
      if (_totalValid && removed != _total && value != null) {
        _total = monoid.combine(_total, monoid.lift(value));
      } else {
        _totalValid = false;
      }
      return;
    }
    _partials[chunk.id] =
        _foldSeries(monoid, source._series(chunk), frame._deleted[chunk.id]);
    _totalValid = false;
  }

  @override
  Object? result(Aggregation<Object?, Object?> monoid, DataFrame frame,
      Expr<Object?> source) {
    if (stale || _partials.length != frame._chunks.length) {
      _partials.clear();
      for (final chunk in frame._chunks) {
        _partials[chunk.id] = _foldSeries(
            this.monoid, source._series(chunk), frame._deleted[chunk.id]);
      }
      stale = false;
      _totalValid = false;
    }
    if (!_totalValid) {
      var total = this.monoid.identity;
      for (final chunk in frame._chunks) {
        total = this.monoid.combine(total, _partials[chunk.id]);
      }
      _total = total;
      _totalValid = true;
    }
    return this.monoid.result(_total);
  }

  @override
  _Tracker copy() => _ChunkTracker(monoid)
    ..stale = true
    ..warm = warm;

  @override
  _Tracker fresh() => _ChunkTracker(monoid);

  @override
  _Tracker merge(_Tracker other) => _ChunkTracker(monoid)..stale = true;
}

/// Built-in min and max of a numeric column, from one range per chunk.
///
/// Each chunk keeps the smallest and largest of its live values, found
/// with one typed loop; the answer is the extremes of those ranges. Min
/// and max are [Selective], so a delete only does work when it removes a
/// chunk's own min or max: that chunk alone is rescanned, and the overall
/// answer is rejoined from the chunk ranges, once, on the next read.
final class _ExtremeTracker extends _Tracker {
  // chunk id -> (min, max) of its live values; absent for chunks with none.
  // null until needed, or after chunks were reorganised.
  Map<int, (num, num)>? _ranges = {};

  // the overall answer, while [_valid]
  num? _minimum;
  num? _maximum;
  bool _valid = true;

  @override
  void addChunk(_FrameSegment chunk, Expr<Object?> source, Bitset? deleted) {
    if (broken) return;
    final series = source._series(chunk);
    if (series is FloatSeries || series is DoubleSeries) {
      // NaN orders differently in typed loops and in compareTo; scan instead
      final skip = _rowsLeftOut(series, deleted);
      final data = _decimalValues(series);
      for (var row = 0; row < data.length; row++) {
        if (skip != null && skip[row]) continue;
        if (!data[row].isFinite) {
          broken = true;
          return;
        }
      }
    }
    final (low, high) = _typedExtremes(series, deleted);
    if (low == null) return;
    _ranges?[chunk.id] = (low, high!);
    if (!_valid) return;
    if (_minimum == null || low < _minimum!) _minimum = low;
    if (_maximum == null || high! > _maximum!) _maximum = high;
  }

  @override
  void remove(Object value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source) {
    if (broken) return;
    final number = value as num;
    final ranges = _ranges;
    if (ranges != null) {
      final range = ranges[chunk.id];
      if (range == null) {
        // ranges no longer match the chunks; rebuild them when read
        _ranges = null;
        _valid = false;
        return;
      }
      if (number != range.$1 && number != range.$2) return;
      final (low, high) =
          _typedExtremes(source._series(chunk), frame._deleted[chunk.id]);
      if (low == null) {
        ranges.remove(chunk.id);
      } else {
        ranges[chunk.id] = (low, high!);
      }
    }
    if (number == _minimum || number == _maximum) _valid = false;
  }

  @override
  void replace(Object? old, Object? value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source) {
    if (broken) return;
    final removed = old as num?;
    final added = value as num?;
    if (added is double && !added.isFinite) {
      broken = true;
      return;
    }
    final ranges = _ranges;
    if (ranges != null) {
      final range = ranges[chunk.id];
      if (removed != null && range == null) {
        _ranges = null;
        _valid = false;
        return;
      }
      if (range != null &&
          removed != null &&
          (removed == range.$1 || removed == range.$2)) {
        // the chunk's own min or max went: rescan it, new value included
        final (low, high) =
            _typedExtremes(source._series(chunk), frame._deleted[chunk.id]);
        if (low == null) {
          ranges.remove(chunk.id);
        } else {
          ranges[chunk.id] = (low, high!);
        }
      } else if (added != null) {
        ranges[chunk.id] = range == null
            ? (added, added)
            : (
                added < range.$1 ? added : range.$1,
                added > range.$2 ? added : range.$2
              );
      }
    }
    if (!_valid) return;
    if (removed != null && (removed == _minimum || removed == _maximum)) {
      _valid = false;
      return;
    }
    if (added == null) return;
    if (_minimum == null || added < _minimum!) _minimum = added;
    if (_maximum == null || added > _maximum!) _maximum = added;
  }

  /// Marks the chunk ranges for a rebuild, after the frame's chunks were
  /// reorganised; the overall answer stays known.
  void chunksChanged() => _ranges = null;

  @override
  Object? result(Aggregation<Object?, Object?> monoid, DataFrame frame,
      Expr<Object?> source) {
    if (!_valid) {
      var ranges = _ranges;
      if (ranges == null) {
        ranges = _ranges = {};
        for (final chunk in frame._chunks) {
          final (low, high) =
              _typedExtremes(source._series(chunk), frame._deleted[chunk.id]);
          if (low != null) ranges[chunk.id] = (low, high!);
        }
      }
      num? low;
      num? high;
      for (final (chunkLow, chunkHigh) in ranges.values) {
        if (low == null || chunkLow < low) low = chunkLow;
        if (high == null || chunkHigh > high) high = chunkHigh;
      }
      _minimum = low;
      _maximum = high;
      _valid = true;
    }
    return (monoid as _Builtin).kernel == _Kernel.min ? _minimum : _maximum;
  }

  @override
  _Tracker copy() => _ExtremeTracker()
    // a copy's chunks may differ; its ranges are rebuilt when needed
    .._ranges = null
    .._minimum = _minimum
    .._maximum = _maximum
    .._valid = _valid
    ..broken = broken
    ..warm = warm;

  @override
  _Tracker fresh() => _ExtremeTracker();

  @override
  _Tracker merge(_Tracker other) {
    final right = other as _ExtremeTracker;
    final merged = _ExtremeTracker()
      .._ranges = null
      ..broken = broken || right.broken
      .._valid = _valid && right._valid;
    if (merged._valid) {
      merged._minimum = _pick(_minimum, right._minimum, (a, b) => a < b);
      merged._maximum = _pick(_maximum, right._maximum, (a, b) => a > b);
    }
    return merged;
  }

  static num? _pick(num? a, num? b, bool Function(num, num) better) =>
      a == null ? b : (b == null || !better(b, a) ? a : b);
}

/// The rows of [series] to leave out: missing ones, and [deleted] ones.
Bitset? _rowsLeftOut(Series<Object?> series, Bitset? deleted) {
  final nulls = series.nulls;
  return nulls == null
      ? deleted
      : (deleted == null ? nulls : (nulls | deleted));
}

/// The smallest and largest live, non-null values of a numeric [series],
/// or `(null, null)` when it has none.
(num?, num?) _typedExtremes(Series<Object?> series, Bitset? deleted) {
  final nulls = series.nulls;
  final skip =
      nulls == null ? deleted : (deleted == null ? nulls : (nulls | deleted));
  return switch (series) {
    IntSeries(:final tensor) =>
      _intExtremes(tensor.buffer, tensor.offset, tensor.length, skip),
    LongSeries(:final tensor) =>
      _longExtremes(tensor.buffer, tensor.offset, tensor.length, skip),
    FloatSeries(:final tensor) =>
      _floatExtremes(tensor.buffer, tensor.offset, tensor.length, skip),
    DoubleSeries(:final tensor) =>
      _doubleExtremes(tensor.buffer, tensor.offset, tensor.length, skip),
    _ => throw StateError('Not a numeric series'),
  };
}

// one loop per array type, so reads compile to direct loads

(int?, int?) _intExtremes(
    Int32List data, int offset, int length, Bitset? skip) {
  var found = false;
  var low = 0;
  var high = 0;
  for (var row = 0; row < length; row++) {
    if (skip != null && skip[row]) continue;
    final value = data[offset + row];
    if (!found) {
      low = high = value;
      found = true;
    } else if (value < low) {
      low = value;
    } else if (value > high) {
      high = value;
    }
  }
  return found ? (low, high) : (null, null);
}

(int?, int?) _longExtremes(
    Int64List data, int offset, int length, Bitset? skip) {
  var found = false;
  var low = 0;
  var high = 0;
  for (var row = 0; row < length; row++) {
    if (skip != null && skip[row]) continue;
    final value = data[offset + row];
    if (!found) {
      low = high = value;
      found = true;
    } else if (value < low) {
      low = value;
    } else if (value > high) {
      high = value;
    }
  }
  return found ? (low, high) : (null, null);
}

(double?, double?) _floatExtremes(
    Float32List data, int offset, int length, Bitset? skip) {
  var found = false;
  var low = 0.0;
  var high = 0.0;
  for (var row = 0; row < length; row++) {
    if (skip != null && skip[row]) continue;
    final value = data[offset + row];
    if (!found) {
      low = high = value;
      found = true;
    } else if (value < low) {
      low = value;
    } else if (value > high) {
      high = value;
    }
  }
  return found ? (low, high) : (null, null);
}

(double?, double?) _doubleExtremes(
    Float64List data, int offset, int length, Bitset? skip) {
  var found = false;
  var low = 0.0;
  var high = 0.0;
  for (var row = 0; row < length; row++) {
    if (skip != null && skip[row]) continue;
    final value = data[offset + row];
    if (!found) {
      low = high = value;
      found = true;
    } else if (value < low) {
      low = value;
    } else if (value > high) {
      high = value;
    }
  }
  return found ? (low, high) : (null, null);
}
