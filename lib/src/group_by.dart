part of 'data_frame.dart';

/// Rows of a [DataFrame] grouped by the values of one or more key columns.
///
/// Created by [DataFrame.groupBy]. Groups appear in the order their keys are
/// first seen, and rows whose key is `null` form a group of their own.
///
/// Grouping is hash aggregation: each key column turns its values into dense
/// group ids through a typed hash table (text is hashed from its raw UTF-8
/// bytes, never decoded), several keys fold into one id, and every
/// aggregation is a tight loop over typed arrays indexed by group id.
final class GroupBy {
  final DataFrame _frame;
  final List<Expr<Object?>> _keys;

  GroupBy._(this._frame, this._keys);

  /// Returns one row per group: the key columns, then one column per agg.
  ///
  /// Read the results with the same key handles and each agg's [Agg.column]:
  ///
  /// ```dart
  /// final average = salary.mean();
  /// final byTeam = staff.groupBy([team]).agg([Agg.count(), average]);
  /// byTeam.get(average.column, 0);
  /// ```
  DataFrame agg(List<Agg<Object?>> aggs) {
    _checkAggs(aggs);
    final output = DataFrame(
      [for (final key in _keys) key.column, for (final agg in aggs) agg.column],
      chunkSize: _frame._chunkSize,
      workers: _frame._workers,
    );

    final frame = _frame.._flushPending();
    if (frame._parallelGroups(_keys, aggs) case final columns?) {
      output._load(columns);
      return output;
    }
    final encoder = _GroupEncoder(_keys);
    // each distinct part is accumulated once, however many aggs share it
    final parts = _AggPart._distinct(aggs);
    final accumulators = [for (final part in parts) part._accumulator()];
    final sources = <Expr<Object?>>{
      for (final part in parts)
        if (part.source case final source?) source,
    };

    for (var c = 0; c < frame._chunks.length; c++) {
      final chunk = frame._chunks[c];
      final ids = encoder.encode(chunk, frame._deleted[chunk.id]);
      // an expression is computed once per chunk, however many parts read it
      final values = {
        for (final source in sources) source: source._series(chunk)
      };
      for (var i = 0; i < parts.length; i++) {
        final source = parts[i].source;
        accumulators[i].add(
          source == null ? null : values[source],
          ids,
          encoder.groupCount,
          c,
        );
      }
    }

    final groups = encoder.groupCount;
    final results = <_AggPart, List<Object?>>{
      for (var i = 0; i < parts.length; i++)
        parts[i]: accumulators[i].finish(groups, frame._chunks),
    };
    output._load([
      ...encoder.keyColumns(),
      for (final agg in aggs) agg._perGroup(results, groups),
    ]);
    return output;
  }

  /// Returns one row per group with the key columns and a `count` column.
  DataFrame count() => agg([Agg.count()]);

  /// Returns a [LiveGroupBy] that keeps [aggs] per group current as rows
  /// are added and deleted, instead of computing them once.
  ///
  /// ```dart
  /// final byTeam = staff.groupBy([team]).live([Agg.count()]);
  /// byTeam.toFrame(); // always up to date
  /// ```
  LiveGroupBy live(List<Agg<Object?>> aggs) {
    _checkAggs(aggs);
    if (!_frame._aggregateCaching) {
      throw StateError('Frames over shared series cannot keep live groups');
    }
    final names = <String>{for (final key in _keys) key.column.name};
    for (final agg in aggs) {
      if (!names.add(agg.column.name)) {
        throw ArgumentError.value(
            agg.column.name, 'aggs', 'Two result columns share a name');
      }
    }
    _frame._flushPending();
    final live = LiveGroupBy._(_frame, _keys, List.unmodifiable(aggs));
    _frame._liveGroups.add(live);
    return live;
  }

  void _checkAggs(List<Agg<Object?>> aggs) {
    if (aggs.isEmpty) {
      throw ArgumentError.value(aggs, 'aggs', 'Ask for at least one agg');
    }
    for (final agg in aggs) {
      if (agg._column == null) {
        throw ArgumentError.value(agg, 'aggs',
            'Give $agg a result column with into: to use it in a group');
      }
      for (final part in agg._parts) {
        part.source?._validate(_frame._schema);
      }
    }
  }
}

/// An aggregation over a column or expression, such as `salary.sum()`,
/// with a typed [column] for reading its result from a grouped frame.
///
/// Build one from an expression's methods (`count`, `sum`, `mean`, `min`,
/// `max`, `first`, `last`, `variance`, `standardDeviation`), from your own
/// [Monoid] or [Derived] aggregation with [AggregationOver.over], or count
/// rows with [Agg.count]. Use it with [DataFrame.compute],
/// [DataFrame.track], [GroupBy.agg] and [GroupBy.live].
///
/// Aggs combine into typed formulas with arithmetic, [map] and [zip]. A
/// formula keeps no state of its own: each agg inside it is computed, or
/// tracked, once and shared, and the formula runs when the result is read.
///
/// ```dart
/// final margin = (revenue.sum() - cost.sum()) / revenue.sum();
/// frame.compute(margin);
/// frame.groupBy([region]).live([margin.named('margin')]);
/// ```
///
/// Built-in results are named `source_op` (for example `age_mean`) unless
/// `as` is given. Missing values are skipped, and every group is folded in
/// row order, so monoids that care about order are well defined.
final class Agg<T> implements Trackable {
  // the aggregations this result is computed from
  final List<_AggPart> _parts;

  // turns the parts' results into this result; null for a single part
  final T Function(List<Object?> results)? _formula;

  final Column<T>? _column;

  Agg._(this._parts, this._formula, this._column);

  Agg._single(_AggPart part, Column<T> column) : this._([part], null, column);

  /// The number of rows; in a group, the rows in each group.
  static Agg<int> count({String as = 'count'}) => Agg._single(
      const _AggPart(null, Monoids.count, _Kernel.count), Column.ints(as));

  /// The result column; use it to read a grouped frame.
  ///
  /// Throws for an agg made by [AggregationOver.over], [map] or [zip]
  /// without an `into` column.
  Column<T> get column =>
      _column ??
      (throw StateError('This agg has no result column; give one with into:'));

  /// The same agg with its result column called [name].
  Agg<T> named(String name) {
    final column = this.column;
    return Agg._(
        _parts, _formula, Column<T>._(name, column.kind, column.isNullable));
  }

  /// A formula turning this result into another, kept as current as this
  /// one.
  ///
  /// ```dart
  /// final spread = price.variance().map((v) => v == null ? null : sqrt(v));
  /// ```
  Agg<R> map<R>(R Function(T value) formula, {Column<R>? into}) =>
      Agg._(_parts, (results) => formula(_finish(results)), into);

  /// A formula over this result and [other]'s.
  ///
  /// ```dart
  /// final share = sales.sum().zip(Agg.count(), (total, rows) => total / rows);
  /// ```
  Agg<R> zip<U, R>(Agg<U> other, R Function(T a, U b) formula,
      {Column<R>? into}) {
    final split = _parts.length;
    return Agg._(
      [..._parts, ...other._parts],
      (results) => formula(_finish(results.sublist(0, split)),
          other._finish(results.sublist(split))),
      into,
    );
  }

  /// This result from its parts' [results], in the order of [_parts].
  T _finish(List<Object?> results) {
    final formula = _formula;
    return formula == null ? results[0] as T : formula(results);
  }

  /// One result per group, given each part's per-group [results].
  List<Object?> _perGroup(Map<_AggPart, List<Object?>> results, int groups) {
    if (_formula == null) return results[_parts.single]!;
    final columns = [for (final part in _parts) results[part]!];
    return [
      for (var group = 0; group < groups; group++)
        _finish([for (final column in columns) column[group]]),
    ];
  }

  String get _label => _column?.name ?? 'agg';

  @override
  String toString() => 'Agg($_label)';
}

/// One aggregation over one source: the unit that is accumulated, tracked
/// and shared between [Agg]s.
final class _AggPart {
  /// What is aggregated, or `null` to count rows.
  final Expr<Object?>? source;

  final Aggregation<Object?, Object?> aggregation;

  // built-ins only; picks a typed kernel instead of calling the monoid
  final _Kernel? kernel;

  const _AggPart(this.source, this.aggregation, this.kernel);

  /// [aggregation] over [source], with plain sums made whole or decimal
  /// from [source]'s type.
  factory _AggPart.over(Expr<Object?> source,
          Aggregation<Object?, Object?> aggregation, _Kernel? kernel) =>
      _AggPart(source, _typedFor(aggregation, source._kind), kernel);

  /// The distinct parts of [aggs], in first-seen order.
  static List<_AggPart> _distinct(List<Agg<Object?>> aggs) =>
      {for (final agg in aggs) ...agg._parts}.toList();

  _Accumulator _accumulator() {
    final source = this.source;
    if (source == null) return _CountAccumulator();
    final kind = source._kind;
    return switch (kernel) {
      null || _Kernel.count => switch (aggregation) {
          final Monoid<Object?, Object?, Object?> monoid =>
            _partAccumulator(monoid, source),
          final Derived<Object?, Object?> derived => _DerivedAccumulator(
              derived,
              [
                for (final part in derived.parts) _partAccumulator(part, source)
              ],
            ),
          _MedianAggregation() => _MedianAccumulator(whole: _isWhole(kind)),
          final other => throw ArgumentError.value(other, 'aggregation',
              'Build aggregations from Monoid or Derived'),
        },
      _Kernel.sum => _SumAccumulator(whole: _isWhole(kind), mean: false),
      _Kernel.mean => _SumAccumulator(whole: _isWhole(kind), mean: true),
      _Kernel.min || _Kernel.max => kind.isNumeric
          ? _NumericExtremeAccumulator(
              whole: _isWhole(kind), keepSmaller: kernel == _Kernel.min)
          : _ExtremeAccumulator(keepSmaller: kernel == _Kernel.min),
      _Kernel.first => _PickAccumulator(source, keepFirst: true),
      _Kernel.last => _PickAccumulator(source, keepFirst: false),
    };
  }

  @override
  bool operator ==(Object other) =>
      other is _AggPart &&
      other.source == source &&
      other.aggregation == aggregation &&
      other.kernel == kernel;

  @override
  int get hashCode => Object.hash(source, aggregation, kernel);
}

bool _isWhole(ColumnKind kind) =>
    kind == ColumnKind.ints || kind == ColumnKind.longs;

/// The accumulator for one monoid over [source]: a typed kernel for the
/// built-ins, the general path otherwise.
_Accumulator _partAccumulator(
    Monoid<Object?, Object?, Object?> monoid, Expr<Object?> source) {
  final kind = source._kind;
  if (monoid is _Builtin && kind.isNumeric) {
    final whole = _isWhole(kind);
    switch ((monoid as _Builtin).kernel) {
      case _Kernel.sum:
        return _SumAccumulator(whole: whole, mean: false);
      case _Kernel.count:
        return _ValueCountAccumulator();
      case _Kernel.min || _Kernel.max:
        return _NumericExtremeAccumulator(
            whole: whole,
            keepSmaller: (monoid as _Builtin).kernel == _Kernel.min);
      default:
    }
  }
  return _MonoidAccumulator(monoid);
}

/// A [Derived] aggregation: one accumulator per part, combined by the
/// formula once per group at the end.
final class _DerivedAccumulator extends _Accumulator {
  final Derived<Object?, Object?> derived;
  final List<_Accumulator> parts;

  _DerivedAccumulator(this.derived, this.parts);

  @override
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk) {
    for (final part in parts) {
      part.add(values, ids, groupCount, chunk);
    }
  }

  @override
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks) {
    final results = [for (final part in parts) part.finish(groupCount, chunks)];
    return [
      for (var group = 0; group < groupCount; group++)
        derived.compute([for (final result in results) result[group]]),
    ];
  }
}

/// How many non-null values each group has.
final class _ValueCountAccumulator extends _Accumulator {
  Int64List _counts = Int64List(0);

  @override
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk) {
    final counts = _counts = _growInts(_counts, groupCount);
    final nulls = values!.nulls;
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id < 0 || (nulls != null && nulls[row])) continue;
      counts[id]++;
    }
  }

  @override
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks) =>
      Int64List.sublistView(_growInts(_counts, groupCount), 0, groupCount);
}

/// Any monoid, one state per group, folded in row order.
final class _MonoidAccumulator extends _Accumulator {
  final Monoid<Object?, Object?, Object?> monoid;
  final List<Object?> _states = [];

  _MonoidAccumulator(this.monoid);

  @override
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk) {
    while (_states.length < groupCount) {
      _states.add(monoid.identity);
    }
    final series = values!;
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id < 0) continue;
      final value = series.valueAt(row);
      if (value == null) continue;
      _states[id] = monoid.combine(_states[id], monoid.lift(value));
    }
  }

  @override
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks) => [
        for (var id = 0; id < groupCount; id++)
          monoid.result(id < _states.length ? _states[id] : monoid.identity),
      ];
}

// group ids

/// Turns the key columns of each chunk into dense group ids.
///
/// One key: its dense value ids are the group ids. Several keys: ids fold
/// left to right, `(id0, id1)` packed into one int and looked up in a pair
/// table, so no per-row key object is ever allocated.
final class _GroupEncoder implements _RowEncoder {
  final List<Expr<Object?>> _keys;
  final List<_KeyEncoder> _encoders;
  final List<_IntIdTable> _pairs;

  // per key column: component id of each final group, multi-key only
  final List<List<int>> _groupParts;

  _GroupEncoder(this._keys)
      : _encoders = [for (final key in _keys) _KeyEncoder.of(key._kind)],
        _pairs = [for (var k = 1; k < _keys.length; k++) _IntIdTable()],
        _groupParts = [for (final _ in _keys) <int>[]];

  @override
  int get groupCount =>
      _pairs.isEmpty ? _encoders.first.count : _pairs.last.count;

  /// Looks keys up from now on without adding new ones, which then get
  /// [_KeyEncoder.absent]. Only one key can be frozen: several keys
  /// combine their ids, which needs every key to have one.
  void freeze() {
    if (_encoders.length == 1) _encoders.single.frozen = true;
  }

  /// Returns the group id of every row of [chunk]; -1 for deleted rows.
  Int32List encode(_FrameSegment chunk, Bitset? deleted) =>
      encodeWith(_keys, chunk, deleted);

  @override

  /// Like [encode], reading the key values through [keys] instead, so a
  /// second frame shares these ids: equal keys get equal ids.
  Int32List encodeWith(
          List<Expr<Object?>> keys, _FrameSegment chunk, Bitset? deleted) =>
      encodeSeries([for (final key in keys) key._series(chunk)], deleted);

  /// Like [encode], for key values already read as [series].
  Int32List encodeSeries(List<Series<Object?>> series, Bitset? deleted) {
    final parts = [
      for (var k = 0; k < series.length; k++)
        _encoders[k].encode(series[k], deleted),
    ];
    if (_pairs.isEmpty) return parts.first;

    final ids = Int32List(series.first.length);
    for (var row = 0; row < ids.length; row++) {
      var id = parts[0][row];
      if (id < 0) {
        ids[row] = -1;
        continue;
      }
      final before = _pairs.last.count;
      for (var k = 1; k < parts.length; k++) {
        id = _pairs[k - 1].idOf((id << 32) | parts[k][row]);
      }
      if (_pairs.last.count != before) {
        for (var k = 0; k < parts.length; k++) {
          _groupParts[k].add(parts[k][row]);
        }
      }
      ids[row] = id;
    }
    return ids;
  }

  /// Returns each key column's value for every group, in group order.
  List<List<Object?>> keyColumns() {
    if (_pairs.isEmpty) return [_encoders.first.values()];
    return [
      for (var k = 0; k < _keys.length; k++)
        () {
          final values = _encoders[k].values();
          return [for (final part in _groupParts[k]) values[part]];
        }(),
    ];
  }
}

/// Maps one key column's values to dense ids in first-seen order.
///
/// Null rows share one id of their own; deleted rows get -1 and never
/// create a group.
sealed class _KeyEncoder {
  int _nullId = -1;
  int count = 0;

  /// The id of a key not seen before, once [frozen].
  static const int absent = -3;

  /// Whether new keys are only looked up, not added: a join that has
  /// read the other table's keys needs no ids for keys that can't match,
  /// and leaving them out keeps the table small.
  bool frozen = false;

  _KeyEncoder();

  factory _KeyEncoder.of(ColumnKind kind) => switch (kind) {
        ColumnKind.ints ||
        ColumnKind.longs ||
        ColumnKind.dateTimes ||
        ColumnKind.dates ||
        ColumnKind.durations =>
          _WholeKeyEncoder(),
        ColumnKind.floats || ColumnKind.doubles => _DecimalKeyEncoder(),
        ColumnKind.strings => _TextKeyEncoder(),
        ColumnKind.bytes => _TextKeyEncoder(binary: true),
        ColumnKind.bools => _FlagKeyEncoder(),
      };

  /// Returns the id of every row; -1 for [deleted] rows.
  ///
  /// Ids are handed out in row order, nulls included, so groups keep the
  /// order their keys first appear in.
  Int32List encode(Series<Object?> series, Bitset? deleted) {
    final ids = Int32List(series.length);
    final nulls = series.nulls;
    final skip =
        nulls == null ? deleted : (deleted == null ? nulls : (nulls | deleted));
    _encodeValues(series, ids, skip, deleted);
    return ids;
  }

  /// Returns the id for a row in the skip mask: -1 when [deleted], else the
  /// shared null id.
  int _skipped(Bitset? deleted, int row) {
    if (deleted != null && deleted[row]) return -1;
    if (_nullId < 0) {
      _nullId = count++;
      _addNull();
    }
    return _nullId;
  }

  /// Fills [ids] for every row; rows in [skip] go through [_skipped].
  void _encodeValues(
      Series<Object?> series, Int32List ids, Bitset? skip, Bitset? deleted);

  /// Records `null` as the key value of the newest id.
  void _addNull();

  /// Returns the key value of every id, in id order.
  List<Object?> values();
}

/// Whole-number keys: a direct lookup array when the values span a small
/// range (the common case for codes and ids), a hash table otherwise.
final class _WholeKeyEncoder extends _KeyEncoder {
  static const int _directLimit = 1 << 16;

  final _IntIdTable _table = _IntIdTable();
  final List<int> _tableIds = [];
  final List<int?> _values = [];
  Int32List? _direct;
  int _base = 0;
  bool _sized = false;

  @override
  void _encodeValues(
      Series<Object?> series, Int32List ids, Bitset? skip, Bitset? deleted) {
    switch (series) {
      case IntSeries(:final tensor):
        _encodeInts(tensor.buffer, tensor.offset, ids, skip, deleted);
      case LongSeries(:final tensor):
        _encodeLongs(tensor.buffer, tensor.offset, ids, skip, deleted);
      default:
        throw StateError('Not a whole-number series');
    }
  }

  // one loop per concrete array type, so reads compile to direct loads
  @pragma('vm:unsafe:no-bounds-checks')
  void _encodeInts(Int32List data, int offset, Int32List ids, Bitset? skip,
      Bitset? deleted) {
    if (!_sized && ids.isNotEmpty) _chooseDirect(data, offset, ids.length);
    for (var row = 0; row < ids.length; row++) {
      ids[row] = skip != null && skip[row]
          ? _skipped(deleted, row)
          : _idFor(data[offset + row]);
    }
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void _encodeLongs(Int64List data, int offset, Int32List ids, Bitset? skip,
      Bitset? deleted) {
    if (!_sized && ids.isNotEmpty) _chooseDirect(data, offset, ids.length);
    for (var row = 0; row < ids.length; row++) {
      ids[row] = skip != null && skip[row]
          ? _skipped(deleted, row)
          : _idFor(data[offset + row]);
    }
  }

  @pragma('vm:prefer-inline')
  int _idFor(int value) {
    final direct = _direct;
    if (direct != null) {
      final slot = value - _base;
      if (slot >= 0 && slot < direct.length) {
        final id = direct[slot];
        return id >= 0 ? id : (direct[slot] = _assign(value));
      }
    }
    return _idOutside(value);
  }

  /// A value outside the direct array: widen the array when keys stay
  /// dense, otherwise use the hash table. Kept out of line so [_idFor]
  /// stays small enough to inline.
  @pragma('vm:never-inline')
  int _idOutside(int value) {
    if (_direct != null && _widen(value)) {
      final direct = _direct!;
      final slot = value - _base;
      final id = direct[slot];
      return id >= 0 ? id : (direct[slot] = _assign(value));
    }
    final before = _table.count;
    final tableId = _table.idOf(value);
    if (_table.count == before) return _tableIds[tableId];
    final id = _assign(value);
    _tableIds.add(id);
    if (_direct == null) _considerDirect(value);
    return id;
  }

  int _tableLow = 0;
  int _tableHigh = 0;

  /// Switches a hash-table encoder to a direct array once the keys seen
  /// turn out to be dense: spanning at most four slots per key.
  void _considerDirect(int value) {
    if (_table.count == 1) {
      _tableLow = _tableHigh = value;
    } else if (value < _tableLow) {
      _tableLow = value;
    } else if (value > _tableHigh) {
      _tableHigh = value;
    }
    // check now and then, as keys accumulate
    if (_table.count & 1023 != 0) return;
    final span = _tableHigh - _tableLow + 1;
    if (span > _directLimit && span > 4 * count) return;
    final direct = Int32List(span)..fillRange(0, span, -1);
    for (var id = 0; id < _values.length; id++) {
      final known = _values[id];
      if (known != null) direct[known - _tableLow] = id;
    }
    _direct = direct;
    _base = _tableLow;
  }

  int _assign(int value) {
    _values.add(value);
    return count++;
  }

  /// Grows the direct array to cover [value] while keys stay dense: the
  /// span may reach the direct limit, or four slots per key seen. Keys
  /// already given ids through the hash table move into the array, so
  /// each value keeps exactly one id.
  bool _widen(int value) {
    final direct = _direct!;
    var low = _base;
    var high = _base + direct.length - 1;
    // grow geometrically, so widening costs amortized constant time
    if (value < low) {
      low = value < low - direct.length ? value : low - direct.length;
    }
    if (value > high) {
      high = value > high + direct.length ? value : high + direct.length;
    }
    final span = high - low + 1;
    if (span > _directLimit && span > 4 * (count + 1024)) return false;
    final grown = Int32List(span)..fillRange(0, span, -1);
    for (var id = 0; id < _values.length; id++) {
      final known = _values[id];
      if (known != null && known >= low && known <= high) {
        grown[known - low] = id;
      }
    }
    _direct = grown;
    _base = low;
    return true;
  }

  /// Uses a direct array when the first chunk's values span a small range.
  void _chooseDirect(List<int> data, int offset, int length) {
    _sized = true;
    var low = data[offset];
    var high = low;
    for (var row = 1; row < length; row++) {
      final value = data[offset + row];
      if (value < low) low = value;
      if (value > high) high = value;
    }
    if (high - low < _directLimit) {
      _base = low;
      _direct = Int32List(high - low + 1)..fillRange(0, high - low + 1, -1);
    }
  }

  @override
  void _addNull() => _values.add(null);

  @override
  List<Object?> values() => _values;
}

/// Decimal keys, hashed by their bit pattern.
///
/// `-0.0` groups with `0.0`, and every NaN groups together.
final class _DecimalKeyEncoder extends _KeyEncoder {
  final _IntIdTable _table = _IntIdTable();
  final List<int> _tableIds = [];
  final List<double?> _values = [];
  final ByteData _bits = ByteData(8);

  @override
  void _encodeValues(
      Series<Object?> series, Int32List ids, Bitset? skip, Bitset? deleted) {
    switch (series) {
      case FloatSeries(:final tensor):
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var row = 0; row < ids.length; row++) {
          ids[row] = skip != null && skip[row]
              ? _skipped(deleted, row)
              : _idFor(data[offset + row]);
        }
      case DoubleSeries(:final tensor):
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var row = 0; row < ids.length; row++) {
          ids[row] = skip != null && skip[row]
              ? _skipped(deleted, row)
              : _idFor(data[offset + row]);
        }
      default:
        throw StateError('Not a decimal series');
    }
  }

  @pragma('vm:prefer-inline')
  int _idFor(double value) {
    if (value == 0) value = 0.0;
    if (value.isNaN) value = double.nan;
    _bits.setFloat64(0, value);
    final before = _table.count;
    final tableId = _table.idOf(_bits.getInt64(0));
    if (_table.count != before) {
      _values.add(value);
      _tableIds.add(count++);
    }
    return _tableIds[tableId];
  }

  @override
  void _addNull() => _values.add(null);

  @override
  List<Object?> values() => _values;
}

/// Text keys, matched by tiered equality on their raw UTF-8 bytes; text
/// is never decoded.
///
/// A 64-bit hash read four bytes at a time picks a slot. Each slot keeps
/// the key's 32-bit hash beside its key number, so other keys are ruled
/// out without touching them; then the length, and only then the bytes,
/// compared four at a time. Every array is a compact typed list, so a
/// table of many keys stays small enough for the CPU's caches.
final class _TextKeyEncoder extends _KeyEncoder {
  // binary keys give back their bytes, not text
  final bool binary;

  _TextKeyEncoder({this.binary = false});

  // every distinct key's bytes, back to back
  Uint8List _arena = Uint8List(1 << 12);
  late ByteData _arenaData = _arena.buffer.asByteData();
  int _arenaLength = 0;

  // per key: where its bytes start, how long they are, and its id
  Int32List _keyStart = Int32List(1 << 10);
  Int32List _keyLength = Int32List(1 << 10);
  Int32List _keyId = Int32List(1 << 10);
  int _keys = 0;

  // open addressing: key number per slot, and that key's hash
  Int32List _slots = Int32List(1 << 10)..fillRange(0, 1 << 10, -1);
  Int32List _slotHashes = Int32List(1 << 10);

  @override
  void _encodeValues(
      Series<Object?> series, Int32List ids, Bitset? skip, Bitset? deleted) {
    final text = _packedOf(series);
    final bytes = text.bytes;
    final data =
        bytes.buffer.asByteData(bytes.offsetInBytes, bytes.lengthInBytes);
    final offsets = text.offsets;
    for (var row = 0; row < ids.length; row++) {
      if (skip != null && skip[row]) {
        ids[row] = _skipped(deleted, row);
        continue;
      }
      ids[row] = _idOf(bytes, data, offsets[row], offsets[row + 1]);
    }
  }

  @pragma('vm:unsafe:no-bounds-checks')
  int _idOf(Uint8List bytes, ByteData data, int start, int end) {
    final hash = _hashText(bytes, data, start, end) & 0x7fffffff;
    final length = end - start;
    final mask = _slots.length - 1;
    var slot = hash & mask;
    while (true) {
      final key = _slots[slot];
      if (key < 0) {
        return frozen
            ? _KeyEncoder.absent
            : _insert(slot, hash, bytes, start, end);
      }
      // tier two: the hash; tier three: the length, then the bytes
      if (_slotHashes[slot] == hash &&
          _keyLength[key] == length &&
          _sameBytes(_keyStart[key], bytes, data, start, end)) {
        return _keyId[key];
      }
      slot = (slot + 1) & mask;
    }
  }

  /// Whether the arena bytes at [keyStart] equal [start] to [end] of
  /// [bytes], whose lengths are already known to match.
  @pragma('vm:unsafe:no-bounds-checks')
  bool _sameBytes(
      int keyStart, Uint8List bytes, ByteData data, int start, int end) {
    var at = start;
    var key = keyStart;
    while (at + 4 <= end) {
      if (data.getUint32(at, Endian.little) !=
          _arenaData.getUint32(key, Endian.little)) {
        return false;
      }
      at += 4;
      key += 4;
    }
    while (at < end) {
      if (bytes[at++] != _arena[key++]) return false;
    }
    return true;
  }

  int _insert(int slot, int hash, Uint8List bytes, int start, int end) {
    final length = end - start;
    if (_arenaLength + length > _arena.length) {
      var size = _arena.length * 2;
      while (size < _arenaLength + length) {
        size *= 2;
      }
      _arena = Uint8List(size)..setRange(0, _arenaLength, _arena);
      _arenaData = _arena.buffer.asByteData();
    }
    _arena.setRange(_arenaLength, _arenaLength + length, bytes, start);
    if (_keys == _keyStart.length) {
      final size = _keys * 2;
      _keyStart = Int32List(size)..setRange(0, _keys, _keyStart);
      _keyLength = Int32List(size)..setRange(0, _keys, _keyLength);
      _keyId = Int32List(size)..setRange(0, _keys, _keyId);
    }
    final key = _keys++;
    _keyStart[key] = _arenaLength;
    _keyLength[key] = length;
    _arenaLength += length;
    final id = _keyId[key] = count++;
    _slots[slot] = key;
    _slotHashes[slot] = hash;
    if (_keys * 2 > _slots.length) _grow();
    return id;
  }

  /// How many slots the hash table has, a power of two.
  int get slotCount => _slots.length;

  /// The key bytes, the first [arenaLength] of them in use.
  Uint8List get arena => _arena;
  int get arenaLength => _arenaLength;

  /// Writes the hash table into [into], [slotCount] slots of four numbers
  /// as `native.lookupText` reads them: a key's hash, where its bytes
  /// start in [arena], their length, and its id, or -1 for an empty slot.
  void writeTable(Int32List into) {
    for (var slot = 0; slot < _slots.length; slot++) {
      final key = _slots[slot];
      final at = slot * 4;
      if (key < 0) {
        into[at + 3] = -1;
        continue;
      }
      into[at] = _slotHashes[slot];
      into[at + 1] = _keyStart[key];
      into[at + 2] = _keyLength[key];
      into[at + 3] = _keyId[key];
    }
  }

  void _grow() {
    final oldSlots = _slots;
    final oldHashes = _slotHashes;
    final size = oldSlots.length * 2;
    _slots = Int32List(size)..fillRange(0, size, -1);
    _slotHashes = Int32List(size);
    final mask = size - 1;
    for (var i = 0; i < oldSlots.length; i++) {
      final key = oldSlots[i];
      if (key < 0) continue;
      var slot = oldHashes[i] & mask;
      while (_slots[slot] >= 0) {
        slot = (slot + 1) & mask;
      }
      _slots[slot] = key;
      _slotHashes[slot] = oldHashes[i];
    }
  }

  @override
  void _addNull() {}

  @override
  List<Object?> values() {
    final values = List<Object?>.filled(count, null);
    for (var key = 0; key < _keys; key++) {
      final start = _keyStart[key];
      final end = start + _keyLength[key];
      values[_keyId[key]] = binary
          ? _arena.sublist(start, end)
          : utf8.decode(Uint8List.sublistView(_arena, start, end));
    }
    return values;
  }
}

/// A 64-bit hash of the UTF-8 bytes from [start] to [end], read four bytes
/// at a time through [data], a view of [bytes].
///
/// Equal text always hashes equal; the mixing spreads every input bit, so
/// keys that differ by one character land in unrelated slots.
@pragma('vm:unsafe:no-bounds-checks')
int _hashText(Uint8List bytes, ByteData data, int start, int end) {
  var h = (end - start) * 0x9e3779b97f4a7c15;
  var at = start;
  while (at + 4 <= end) {
    h = (h ^ data.getUint32(at, Endian.little)) * 0xff51afd7ed558ccd;
    h ^= h >>> 29;
    at += 4;
  }
  var tail = 0;
  var shift = 0;
  while (at < end) {
    tail |= bytes[at++] << shift;
    shift += 8;
  }
  h = (h ^ tail) * 0xc4ceb9fe1a85ec53;
  h ^= h >>> 32;
  return h;
}

/// Boolean keys: at most three groups, false, true and null.
final class _FlagKeyEncoder extends _KeyEncoder {
  int _falseId = -1;
  int _trueId = -1;

  @override
  void _encodeValues(
      Series<Object?> series, Int32List ids, Bitset? skip, Bitset? deleted) {
    final flags = (series as BoolSeries).values;
    for (var row = 0; row < ids.length; row++) {
      if (skip != null && skip[row]) {
        ids[row] = _skipped(deleted, row);
        continue;
      }
      if (flags[row]) {
        ids[row] = _trueId < 0 ? (_trueId = count++) : _trueId;
      } else {
        ids[row] = _falseId < 0 ? (_falseId = count++) : _falseId;
      }
    }
  }

  @override
  void _addNull() {}

  @override
  List<Object?> values() => [
        for (var id = 0; id < count; id++)
          id == _trueId ? true : (id == _falseId ? false : null),
      ];
}

/// An open-addressing hash table from 64-bit ints to dense ids.
final class _IntIdTable {
  Int64List _keys = Int64List(1 << 10);
  Int32List _ids = Int32List(1 << 10)..fillRange(0, 1 << 10, -1);
  int count = 0;

  /// Returns the id of [key], assigning the next id when it is new.
  @pragma('vm:prefer-inline')
  int idOf(int key) {
    final mask = _ids.length - 1;
    var slot = _hash(key) & mask;
    while (true) {
      final id = _ids[slot];
      if (id < 0) {
        _keys[slot] = key;
        final assigned = _ids[slot] = count++;
        if (count * 2 > _ids.length) _grow();
        return assigned;
      }
      if (_keys[slot] == key) return id;
      slot = (slot + 1) & mask;
    }
  }

  static int _hash(int key) {
    // fibonacci hashing; fold the high bits down
    final mixed = key * 0x9E3779B97F4A7C15;
    return mixed ^ (mixed >>> 29);
  }

  void _grow() {
    final oldKeys = _keys;
    final oldIds = _ids;
    final size = oldIds.length * 2;
    _keys = Int64List(size);
    _ids = Int32List(size)..fillRange(0, size, -1);
    final mask = size - 1;
    for (var i = 0; i < oldIds.length; i++) {
      final id = oldIds[i];
      if (id < 0) continue;
      var slot = _hash(oldKeys[i]) & mask;
      while (_ids[slot] >= 0) {
        slot = (slot + 1) & mask;
      }
      _keys[slot] = oldKeys[i];
      _ids[slot] = id;
    }
  }
}

// accumulators

// typed kernels, one per concrete array type so each loop compiles to
// direct loads instead of generic list calls

void _sumInts(Int32List data, int offset, Int32List ids, Bitset? nulls,
    Int64List sums, Int64List counts) {
  for (var row = 0; row < ids.length; row++) {
    final id = ids[row];
    if (id < 0 || (nulls != null && nulls[row])) continue;
    sums[id] += data[offset + row];
    counts[id]++;
  }
}

void _extremeInts(Int32List data, int offset, Int32List ids, Bitset? nulls,
    Int64List best, Bitset seen, bool keepSmaller) {
  for (var row = 0; row < ids.length; row++) {
    final id = ids[row];
    if (id < 0 || (nulls != null && nulls[row])) continue;
    final value = data[offset + row];
    if (!seen[id]) {
      seen.set(id);
      best[id] = value;
    } else if (keepSmaller ? value < best[id] : value > best[id]) {
      best[id] = value;
    }
  }
}

void _sumLongs(Int64List data, int offset, Int32List ids, Bitset? nulls,
    Int64List sums, Int64List counts) {
  for (var row = 0; row < ids.length; row++) {
    final id = ids[row];
    if (id < 0 || (nulls != null && nulls[row])) continue;
    sums[id] += data[offset + row];
    counts[id]++;
  }
}

void _extremeLongs(Int64List data, int offset, Int32List ids, Bitset? nulls,
    Int64List best, Bitset seen, bool keepSmaller) {
  for (var row = 0; row < ids.length; row++) {
    final id = ids[row];
    if (id < 0 || (nulls != null && nulls[row])) continue;
    final value = data[offset + row];
    if (!seen[id]) {
      seen.set(id);
      best[id] = value;
    } else if (keepSmaller ? value < best[id] : value > best[id]) {
      best[id] = value;
    }
  }
}

/// Adds each row's value to its group in [totals], which holds each
/// group's sum and dropped error side by side; see [DecimalTotal].
void _sumFloats(Float32List data, int offset, Int32List ids, Bitset? nulls,
    Float64List totals, Int64List counts) {
  for (var row = 0; row < ids.length; row++) {
    final id = ids[row];
    if (id < 0 || (nulls != null && nulls[row])) continue;
    final at = id << 1;
    final sum = totals[at];
    final value = data[offset + row].toDouble();
    final total = sum + value;
    totals[at + 1] += _lostAdding(sum, value, total);
    totals[at] = total;
    counts[id]++;
  }
}

void _extremeFloats(Float32List data, int offset, Int32List ids, Bitset? nulls,
    Float64List best, Bitset seen, bool keepSmaller) {
  for (var row = 0; row < ids.length; row++) {
    final id = ids[row];
    if (id < 0 || (nulls != null && nulls[row])) continue;
    final value = data[offset + row];
    if (!seen[id]) {
      seen.set(id);
      best[id] = value;
    } else if (keepSmaller ? value < best[id] : value > best[id]) {
      best[id] = value;
    }
  }
}

/// Adds each row's value to its group in [totals], which holds each
/// group's sum and dropped error side by side; see [DecimalTotal].
void _sumDoubles(Float64List data, int offset, Int32List ids, Bitset? nulls,
    Float64List totals, Int64List counts) {
  for (var row = 0; row < ids.length; row++) {
    final id = ids[row];
    if (id < 0 || (nulls != null && nulls[row])) continue;
    final at = id << 1;
    final sum = totals[at];
    final value = data[offset + row].toDouble();
    final total = sum + value;
    totals[at + 1] += _lostAdding(sum, value, total);
    totals[at] = total;
    counts[id]++;
  }
}

void _extremeDoubles(Float64List data, int offset, Int32List ids, Bitset? nulls,
    Float64List best, Bitset seen, bool keepSmaller) {
  for (var row = 0; row < ids.length; row++) {
    final id = ids[row];
    if (id < 0 || (nulls != null && nulls[row])) continue;
    final value = data[offset + row];
    if (!seen[id]) {
      seen.set(id);
      best[id] = value;
    } else if (keepSmaller ? value < best[id] : value > best[id]) {
      best[id] = value;
    }
  }
}

sealed class _Accumulator {
  /// Folds the rows of [values] into their groups; [ids] of -1 are skipped.
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk);

  /// Returns one result per group.
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks);
}

/// Grows [list] to at least [length] slots, doubling to keep appends cheap.
Int64List _growInts(Int64List list, int length) {
  if (list.length >= length) return list;
  var size = list.isEmpty ? 64 : list.length;
  while (size < length) {
    size *= 2;
  }
  return Int64List(size)..setRange(0, list.length, list);
}

Float64List _growDoubles(Float64List list, int length) {
  if (list.length >= length) return list;
  var size = list.isEmpty ? 64 : list.length;
  while (size < length) {
    size *= 2;
  }
  return Float64List(size)..setRange(0, list.length, list);
}

/// The first [length] sums in [totals], each with its dropped error, the
/// next value, added back.
Float64List _withErrors(Float64List totals, int length) {
  final out = Float64List(length);
  for (var i = 0; i < length && 2 * i < totals.length; i++) {
    out[i] = _withError(totals[2 * i], totals[2 * i + 1]);
  }
  return out;
}

Bitset _growBits(Bitset bits, int length) {
  if (bits.length >= length) return bits;
  var size = bits.length == 0 ? 64 : bits.length;
  while (size < length) {
    size *= 2;
  }
  return Bitset(size)..orAt(0, bits);
}

final class _CountAccumulator extends _Accumulator {
  Int64List _counts = Int64List(0);

  @override
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk) {
    final counts = _counts = _growInts(_counts, groupCount);
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id >= 0) counts[id]++;
    }
  }

  @override
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks) =>
      Int64List.sublistView(_growInts(_counts, groupCount), 0, groupCount);
}

/// Sums whole numbers exactly in 64-bit ints and decimals in doubles.
final class _SumAccumulator extends _Accumulator {
  final bool whole;
  final bool mean;
  Int64List _wholeSums = Int64List(0);
  // each group's sum and dropped error, side by side
  Float64List _decimalTotals = Float64List(0);
  Int64List _counts = Int64List(0);

  _SumAccumulator({required this.whole, required this.mean});

  @override
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk) {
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
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks) {
    final counts = _growInts(_counts, groupCount);
    final wholeSums = _growInts(_wholeSums, groupCount);
    final decimalSums = _withErrors(_decimalTotals, whole ? 0 : groupCount);
    if (!mean) {
      return whole
          ? Int64List.sublistView(wholeSums, 0, groupCount)
          : decimalSums;
    }
    return [
      for (var id = 0; id < groupCount; id++)
        counts[id] == 0
            ? null
            : (whole ? wholeSums[id] : decimalSums[id]) / counts[id],
    ];
  }
}

/// Min or max of a numeric column in typed arrays.
final class _NumericExtremeAccumulator extends _Accumulator {
  final bool whole;
  final bool keepSmaller;
  Int64List _wholeBest = Int64List(0);
  Float64List _decimalBest = Float64List(0);
  Bitset _seen = Bitset(0);

  _NumericExtremeAccumulator({required this.whole, required this.keepSmaller});

  @override
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk) {
    final series = values!;
    final nulls = series.nulls;
    final seen = _seen = _growBits(_seen, groupCount);
    final small = keepSmaller;
    if (whole) {
      final best = _wholeBest = _growInts(_wholeBest, groupCount);
      switch (series) {
        case IntSeries(:final tensor):
          _extremeInts(
              tensor.buffer, tensor.offset, ids, nulls, best, seen, small);
        case LongSeries(:final tensor):
          _extremeLongs(
              tensor.buffer, tensor.offset, ids, nulls, best, seen, small);
        default:
          throw StateError('Not a whole-number series');
      }
    } else {
      final best = _decimalBest = _growDoubles(_decimalBest, groupCount);
      switch (series) {
        case FloatSeries(:final tensor):
          _extremeFloats(
              tensor.buffer, tensor.offset, ids, nulls, best, seen, small);
        case DoubleSeries(:final tensor):
          _extremeDoubles(
              tensor.buffer, tensor.offset, ids, nulls, best, seen, small);
        default:
          throw StateError('Not a decimal series');
      }
    }
  }

  @override
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks) {
    final seen = _growBits(_seen, groupCount);
    final wholeBest = _growInts(_wholeBest, groupCount);
    final decimalBest = _growDoubles(_decimalBest, groupCount);
    return [
      for (var id = 0; id < groupCount; id++)
        !seen[id] ? null : (whole ? wholeBest[id] : decimalBest[id]),
    ];
  }
}

/// Min or max of a text column, compared as strings.
final class _ExtremeAccumulator extends _Accumulator {
  final bool keepSmaller;
  final List<Comparable<Object?>?> _best = [];

  _ExtremeAccumulator({required this.keepSmaller});

  @override
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk) {
    while (_best.length < groupCount) {
      _best.add(null);
    }
    final series = values!;
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id < 0) continue;
      final value = series.valueAt(row);
      if (value == null) continue;
      final best = _best[id];
      final candidate = value as Comparable<Object?>;
      if (best == null) {
        _best[id] = candidate;
        continue;
      }
      final order = candidate.compareTo(best);
      if (keepSmaller ? order < 0 : order > 0) _best[id] = candidate;
    }
  }

  @override
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks) => [
        for (var id = 0; id < groupCount; id++)
          id < _best.length ? _best[id] : null,
      ];
}

/// First or last non-null value per group.
///
/// Remembers only where the value lives (chunk and row) and reads each
/// group's value once, when the result is built.
final class _PickAccumulator extends _Accumulator {
  final Expr<Object?> source;
  final bool keepFirst;
  Int64List _chunks = Int64List(0);
  Int64List _rows = Int64List(0);
  Bitset _seen = Bitset(0);

  _PickAccumulator(this.source, {required this.keepFirst});

  @override
  void add(Series<Object?>? values, Int32List ids, int groupCount, int chunk) {
    final nulls = values!.nulls;
    final chunks = _chunks = _growInts(_chunks, groupCount);
    final rows = _rows = _growInts(_rows, groupCount);
    final seen = _seen = _growBits(_seen, groupCount);
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id < 0 || (nulls != null && nulls[row])) continue;
      if (keepFirst && seen[id]) continue;
      seen.set(id);
      chunks[id] = chunk;
      rows[id] = row;
    }
  }

  @override
  List<Object?> finish(int groupCount, List<_FrameSegment> chunks) {
    final seen = _growBits(_seen, groupCount);
    return [
      for (var id = 0; id < groupCount; id++)
        !seen[id] ? null : source._valueAt(chunks[_chunks[id]], _rows[id]),
    ];
  }
}
