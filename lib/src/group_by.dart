part of 'data_frame.dart';

/// Rows of a [DataFrame] grouped by the values of one or more key columns.
///
/// Created by [DataFrame.groupBy]. Groups appear in the order their keys are
/// first seen, and rows whose key is `null` form a group of their own.
final class GroupBy {
  final DataFrame _frame;
  final List<Column<Object?>> _keys;

  GroupBy._(this._frame, this._keys);

  /// Returns one row per group: the key columns, then one column per agg.
  ///
  /// Read the results with the same key handles and each agg's [Agg.column]:
  ///
  /// ```dart
  /// final average = Agg.mean(salary);
  /// final byTeam = staff.groupBy([team]).agg([Agg.count(), average]);
  /// byTeam.get(average.column, 0);
  /// ```
  DataFrame agg(List<Agg<Object?>> aggs) {
    if (aggs.isEmpty) {
      throw ArgumentError.value(aggs, 'aggs', 'Ask for at least one agg');
    }
    for (final agg in aggs) {
      if (agg.source case final source?) _frame._schema._indexOf(source);
    }
    final output = DataFrame(
      [..._keys, for (final agg in aggs) agg.column],
      chunkSize: _frame._chunkSize,
    );

    final frame = _frame.._flushPending();
    final groups = _GroupIndex(_keys.length);
    final accumulators = [for (final agg in aggs) agg._accumulator()];
    final keyNames = [for (final key in _keys) key.name];

    for (final chunk in frame._chunks) {
      final ids = groups.assign(chunk, keyNames, frame._deleted[chunk.id]);
      for (var i = 0; i < aggs.length; i++) {
        final source = aggs[i].source;
        accumulators[i].add(
          source == null ? null : chunk.columns[source.name]!,
          ids,
          groups.length,
        );
      }
    }

    output._load([
      for (var k = 0; k < _keys.length; k++) groups.keyColumn(k),
      for (final accumulator in accumulators) accumulator.finish(groups.length),
    ]);
    return output;
  }

  /// Returns one row per group with the key columns and a `count` column.
  DataFrame count() => agg([Agg.count()]);
}

enum _AggOp { count, sum, mean, min, max, first, last }

/// One aggregation for [GroupBy.agg], with a typed [column] for its result.
///
/// The result column is named `source_op` (for example `age_mean`) unless
/// `as` is given. Null values are skipped.
final class Agg<T> {
  final _AggOp _op;

  /// The column being aggregated, or `null` for [Agg.count].
  final Column<Object?>? source;

  /// The result column; use it to read the grouped frame.
  final Column<T> column;

  Agg._(this._op, this.source, this.column);

  /// The number of rows in each group.
  static Agg<int> count({String as = 'count'}) =>
      Agg._(_AggOp.count, null, Column.ints(as));

  /// The sum of [source] in each group.
  ///
  /// Whole-number columns sum into a long column, decimals into a double.
  static Agg<num> sum(Column<num?> source, {String? as}) {
    final kind =
        source.kind == ColumnKind.ints || source.kind == ColumnKind.longs
            ? ColumnKind.longs
            : ColumnKind.doubles;
    return Agg._(_AggOp.sum, source,
        Column<num>._(as ?? '${source.name}_sum', kind, false));
  }

  /// The mean of [source] in each group, or `null` when it has no values.
  static Agg<double?> mean(Column<num?> source, {String? as}) => Agg._(
      _AggOp.mean,
      source,
      Column.doubles(as ?? '${source.name}_mean').nullable);

  /// The smallest value of [source] in each group.
  static Agg<T> min<T extends Comparable<Object>?>(Column<T> source,
          {String? as}) =>
      Agg._(_AggOp.min, source, _like(source, as ?? '${source.name}_min'));

  /// The largest value of [source] in each group.
  static Agg<T> max<T extends Comparable<Object>?>(Column<T> source,
          {String? as}) =>
      Agg._(_AggOp.max, source, _like(source, as ?? '${source.name}_max'));

  /// The first value of [source] seen in each group.
  static Agg<T> first<T>(Column<T> source, {String? as}) =>
      Agg._(_AggOp.first, source, _like(source, as ?? '${source.name}_first'));

  /// The last value of [source] seen in each group.
  static Agg<T> last<T>(Column<T> source, {String? as}) =>
      Agg._(_AggOp.last, source, _like(source, as ?? '${source.name}_last'));

  /// A result column with [source]'s kind and nullability.
  static Column<T> _like<T>(Column<T> source, String name) =>
      Column<T>._(name, source.kind, source.isNullable);

  _Accumulator _accumulator() => switch (_op) {
        _AggOp.count => _CountAccumulator(),
        _AggOp.sum => _SumAccumulator(source!,
            mean: false, decimals: column.kind == ColumnKind.doubles),
        _AggOp.mean => _SumAccumulator(source!, mean: true, decimals: true),
        _AggOp.min => _ExtremeAccumulator(source!.name, keepSmaller: true),
        _AggOp.max => _ExtremeAccumulator(source!.name, keepSmaller: false),
        _AggOp.first => _PickAccumulator(keepFirst: true),
        _AggOp.last => _PickAccumulator(keepFirst: false),
      };
}

/// Maps key values to dense group ids in first-seen order.
final class _GroupIndex {
  final int keyCount;
  final Map<Object?, int> _ids = {};
  final List<List<Object?>> _keyValues;

  _GroupIndex(this.keyCount)
      : _keyValues = [for (var k = 0; k < keyCount; k++) <Object?>[]];

  int get length => _keyValues.first.length;

  List<Object?> keyColumn(int k) => _keyValues[k];

  /// Returns the group id of each physical row in [chunk]; -1 when deleted.
  Int32List assign(_FrameSegment chunk, List<String> keys, Bitset? deleted) {
    final columns = [for (final key in keys) chunk.columns[key]!];
    final ids = Int32List(chunk.length);
    for (var row = 0; row < chunk.length; row++) {
      if (deleted != null && deleted[row]) {
        ids[row] = -1;
        continue;
      }
      final Object? key = keyCount == 1
          ? columns.first.valueAt(row)
          : _CompositeKey([for (final c in columns) c.valueAt(row)]);
      ids[row] = _ids.putIfAbsent(key, () {
        for (var k = 0; k < keyCount; k++) {
          _keyValues[k].add(columns[k].valueAt(row));
        }
        return _ids.length;
      });
    }
    return ids;
  }
}

/// A multi-column group key with value equality.
final class _CompositeKey {
  final List<Object?> values;
  final int _hash;

  _CompositeKey(this.values) : _hash = Object.hashAll(values);

  @override
  int get hashCode => _hash;

  @override
  bool operator ==(Object other) {
    if (other is! _CompositeKey || other.values.length != values.length) {
      return false;
    }
    for (var i = 0; i < values.length; i++) {
      if (other.values[i] != values[i]) return false;
    }
    return true;
  }
}

sealed class _Accumulator {
  /// Folds the rows of [values] into their groups; [ids] of -1 are skipped.
  void add(Series<dynamic>? values, Int32List ids, int groupCount);

  /// Returns one result per group.
  List<Object?> finish(int groupCount);
}

final class _CountAccumulator extends _Accumulator {
  final List<int> _counts = [];

  @override
  void add(Series<dynamic>? values, Int32List ids, int groupCount) {
    while (_counts.length < groupCount) {
      _counts.add(0);
    }
    for (final id in ids) {
      if (id >= 0) _counts[id]++;
    }
  }

  @override
  List<Object?> finish(int groupCount) => _counts;
}

final class _SumAccumulator extends _Accumulator {
  final Column<Object?> column;
  final bool mean;

  // decimal results start from 0.0 so empty groups stay doubles
  final bool decimals;
  final List<num> _sums = [];
  final List<int> _counts = [];

  _SumAccumulator(this.column, {required this.mean, required this.decimals});

  @override
  void add(Series<dynamic>? values, Int32List ids, int groupCount) {
    while (_sums.length < groupCount) {
      _sums.add(decimals ? 0.0 : 0);
      _counts.add(0);
    }
    final series = values!;
    final nulls = series.nulls;
    switch (series) {
      // typed fast paths read the buffer directly
      case IntSeries(:final tensor):
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var row = 0; row < ids.length; row++) {
          final id = ids[row];
          if (id < 0 || (nulls != null && nulls[row])) continue;
          _sums[id] += data[offset + row];
          _counts[id]++;
        }
      case FloatSeries(:final tensor):
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var row = 0; row < ids.length; row++) {
          final id = ids[row];
          if (id < 0 || (nulls != null && nulls[row])) continue;
          _sums[id] += data[offset + row];
          _counts[id]++;
        }
      case LongSeries(:final tensor):
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var row = 0; row < ids.length; row++) {
          final id = ids[row];
          if (id < 0 || (nulls != null && nulls[row])) continue;
          _sums[id] += data[offset + row];
          _counts[id]++;
        }
      case DoubleSeries(:final tensor):
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var row = 0; row < ids.length; row++) {
          final id = ids[row];
          if (id < 0 || (nulls != null && nulls[row])) continue;
          _sums[id] += data[offset + row];
          _counts[id]++;
        }
      default:
        for (var row = 0; row < ids.length; row++) {
          final id = ids[row];
          final value = series.valueAt(row);
          if (id < 0 || value == null) continue;
          if (value is! num) {
            throw ArgumentError.value(
                column, 'column', 'Column is not numeric');
          }
          _sums[id] += value;
          _counts[id]++;
        }
    }
  }

  @override
  List<Object?> finish(int groupCount) {
    if (!mean) return _sums;
    return [
      for (var id = 0; id < groupCount; id++)
        _counts[id] == 0 ? null : _sums[id] / _counts[id],
    ];
  }
}

final class _ExtremeAccumulator extends _Accumulator {
  final String column;
  final bool keepSmaller;
  final List<Comparable<Object?>?> _best = [];

  _ExtremeAccumulator(this.column, {required this.keepSmaller});

  @override
  void add(Series<dynamic>? values, Int32List ids, int groupCount) {
    while (_best.length < groupCount) {
      _best.add(null);
    }
    final series = values!;
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      final value = series.valueAt(row);
      if (id < 0 || value == null) continue;
      if (value is! Comparable<Object?>) {
        throw ArgumentError.value(
            column, 'column', 'Column values cannot be ordered');
      }
      final best = _best[id];
      if (best == null) {
        _best[id] = value;
        continue;
      }
      final order = value.compareTo(best);
      if (keepSmaller ? order < 0 : order > 0) _best[id] = value;
    }
  }

  @override
  List<Object?> finish(int groupCount) => _best;
}

final class _PickAccumulator extends _Accumulator {
  final bool keepFirst;
  final List<Object?> _picked = [];

  _PickAccumulator({required this.keepFirst});

  @override
  void add(Series<dynamic>? values, Int32List ids, int groupCount) {
    while (_picked.length < groupCount) {
      _picked.add(null);
    }
    final series = values!;
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      final value = series.valueAt(row);
      if (id < 0 || value == null) continue;
      if (!keepFirst || _picked[id] == null) _picked[id] = value;
    }
  }

  @override
  List<Object?> finish(int groupCount) => _picked;
}
