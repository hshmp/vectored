part of 'data_frame.dart';

/// The monoids tracked on one column or expression.
///
/// Tracking is lazy: a tracker starts cold and costs nothing until its
/// result is first read, which counts the live rows once. From then on it
/// is warm, and every edit keeps it current.
final class _ColumnTracking {
  final Map<Monoid<Object?, Object?, Object?>, _Tracker> _byMonoid;

  _ColumnTracking() : _byMonoid = {};

  _ColumnTracking._(this._byMonoid);

  /// Count, sum, min and max: the totals every numeric column keeps.
  static final List<Monoid<Object?, Object?, Object?>> numericDefaults = [
    Monoids.count,
    Monoids.sum,
    Monoids.min<num>(),
    Monoids.max<num>(),
  ];

  /// Whether any monoid is tracked.
  bool get isEmpty => _byMonoid.isEmpty;

  /// Whether every default numeric total is tracked.
  bool get hasDefaults => numericDefaults.every(_byMonoid.containsKey);

  _Tracker? operator [](Monoid<Object?, Object?, Object?> monoid) =>
      _byMonoid[monoid];

  bool contains(Monoid<Object?, Object?, Object?> monoid) =>
      _byMonoid.containsKey(monoid);

  /// Each tracker once; min and max share one.
  Iterable<_Tracker> get _trackers => _byMonoid.values.toSet();

  /// Whether any tracker is warm, so edits have work to do.
  bool get anyWarm => _byMonoid.values.any((tracker) => tracker.warm);

  /// Starts tracking [monoid] on a column of [kind]. Nothing is counted
  /// until the result is first read.
  void add(Monoid<Object?, Object?, Object?> monoid, ColumnKind kind,
      DataFrame frame, Expr<Object?> source) {
    if (_byMonoid.containsKey(monoid)) return;
    _byMonoid[monoid] = _trackerFor(monoid, kind);
  }

  void remove(Monoid<Object?, Object?, Object?> monoid) =>
      _byMonoid.remove(monoid);

  _Tracker _trackerFor(
      Monoid<Object?, Object?, Object?> monoid, ColumnKind kind) {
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

  /// Marks per-chunk partial results as needing a rebuild, after the
  /// frame's chunks were reorganised.
  void chunksChanged() {
    for (final tracker in _trackers) {
      if (tracker is _ChunkTracker) tracker.stale = true;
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

  /// The current answer for [monoid].
  Object? result(Monoid<Object?, Object?, Object?> monoid, DataFrame frame,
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
      case _Kernel.sum
          when series is IntSeries ||
              series is LongSeries ||
              series is FloatSeries ||
              series is DoubleSeries:
        // nulls hold a zero placeholder, so the typed sum is exact
        return DataFrame._typedSum(series);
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
  Object? result(Monoid<Object?, Object?, Object?> monoid, DataFrame frame,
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
/// order, so non-commutative monoids stay correct.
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
    _partials[chunk.id] =
        _foldSeries(monoid, source._series(chunk), frame._deleted[chunk.id]);
    _totalValid = false;
  }

  @override
  Object? result(Monoid<Object?, Object?, Object?> monoid, DataFrame frame,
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

/// Built-in min and max of a numeric column.
///
/// Starts with just the two extremes, so building and appending pay only
/// two comparisons per value. The first delete that removes the current
/// min or max recounts once with value frequencies, after which every
/// delete stays cheap. This is how an idempotent [CommMonoid] like min or
/// max gets cheap deletes: counting copies makes it invertible.
final class _ExtremeTracker extends _Tracker {
  SplayTreeMap<num, int>? _frequencies;
  int _count = 0;
  num? _minimum;
  num? _maximum;

  @override
  void addChunk(_FrameSegment chunk, Expr<Object?> source, Bitset? deleted) {
    if (broken) return;
    final series = source._series(chunk);
    if (_frequencies == null) {
      _addTyped(series, deleted);
      return;
    }
    for (var row = 0; row < series.length; row++) {
      if (deleted != null && deleted[row]) continue;
      final value = series.valueAt(row);
      if (value == null) continue;
      if (value is double && !value.isFinite) {
        broken = true;
        return;
      }
      _add(value as num);
    }
  }

  /// Folds a chunk in with one typed loop, while no frequencies are kept.
  void _addTyped(Series<Object?> series, Bitset? deleted) {
    final nulls = series.nulls;
    final skip =
        nulls == null ? deleted : (deleted == null ? nulls : (nulls | deleted));
    final values = skip == null ? series.length : series.length - skip.count;
    if (values == 0) return;
    if (series is FloatSeries || series is DoubleSeries) {
      // a non-finite decimal can't be undone reliably; scan instead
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
    if (_count == 0 || low! < _minimum!) _minimum = low;
    if (_count == 0 || high! > _maximum!) _maximum = high;
    _count += values;
  }

  void _add(num value) {
    if (_count == 0 || value < _minimum!) _minimum = value;
    if (_count == 0 || value > _maximum!) _maximum = value;
    _count++;
    _frequencies?.update(value, (frequency) => frequency + 1,
        ifAbsent: () => 1);
  }

  // extremes lost so far; past [_rescanLimit], frequencies take over
  int _rescans = 0;
  static const int _rescanLimit = 4;

  @override
  void remove(Object value, _FrameSegment chunk, DataFrame frame,
      Expr<Object?> source) {
    if (broken) return;
    final number = value as num;
    _count--;
    final frequencies = _frequencies;
    if (frequencies == null) {
      if (number != _minimum && number != _maximum) return;
      // an extreme left: a typed rescan is cheap, but if it keeps
      // happening, sorted frequencies make each later delete O(log n)
      if (++_rescans > _rescanLimit) {
        _rebuild(frame, source);
      } else {
        _rescan(frame, source);
      }
      return;
    }
    final frequency = frequencies[number];
    if (frequency == null) {
      _rebuild(frame, source);
    } else if (frequency == 1) {
      frequencies.remove(number);
      if (frequencies.isEmpty) {
        _minimum = null;
        _maximum = null;
      } else {
        if (number == _minimum) _minimum = frequencies.firstKey();
        if (number == _maximum) _maximum = frequencies.lastKey();
      }
    } else {
      frequencies[number] = frequency - 1;
    }
  }

  /// Finds the live min and max again with typed loops, keeping no
  /// frequencies.
  void _rescan(DataFrame frame, Expr<Object?> source) {
    num? low;
    num? high;
    for (final chunk in frame._chunks) {
      final (chunkLow, chunkHigh) =
          _typedExtremes(source._series(chunk), frame._deleted[chunk.id]);
      if (chunkLow == null) continue;
      if (low == null || chunkLow < low) low = chunkLow;
      if (high == null || chunkHigh! > high) high = chunkHigh;
    }
    _minimum = low;
    _maximum = high;
  }

  /// Rebuilds with value frequencies, so later deletes stay cheap.
  void _rebuild(DataFrame frame, Expr<Object?> source) {
    _frequencies = SplayTreeMap<num, int>();
    _count = 0;
    _minimum = null;
    _maximum = null;
    for (final chunk in frame._chunks) {
      addChunk(chunk, source, frame._deleted[chunk.id]);
    }
  }

  @override
  Object? result(Monoid<Object?, Object?, Object?> monoid, DataFrame frame,
          Expr<Object?> source) =>
      _count == 0
          ? null
          : ((monoid as _Builtin).kernel == _Kernel.min ? _minimum : _maximum);

  @override
  _Tracker copy() {
    final frequencies = _frequencies;
    return _ExtremeTracker()
      .._frequencies = frequencies == null ? null : SplayTreeMap.of(frequencies)
      .._count = _count
      .._minimum = _minimum
      .._maximum = _maximum
      ..broken = broken
      ..warm = warm;
  }

  @override
  _Tracker fresh() => _ExtremeTracker();

  @override
  _Tracker merge(_Tracker other) {
    final right = other as _ExtremeTracker;
    final merged = copy() as _ExtremeTracker;
    merged.broken = broken || right.broken;
    final rightFrequencies = right._frequencies;
    if (merged._frequencies != null && rightFrequencies != null) {
      rightFrequencies.forEach((value, frequency) {
        merged._frequencies!.update(value, (current) => current + frequency,
            ifAbsent: () => frequency);
      });
    } else {
      merged._frequencies = null;
    }
    if (right._count > 0) {
      if (merged._count == 0 || right._minimum! < merged._minimum!) {
        merged._minimum = right._minimum;
      }
      if (merged._count == 0 || right._maximum! > merged._maximum!) {
        merged._maximum = right._maximum;
      }
    }
    merged._count += right._count;
    return merged;
  }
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
