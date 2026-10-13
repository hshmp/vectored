import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'bitset.dart';
import 'double_tensor.dart';
import 'float_tensor.dart';
import 'int_tensor.dart';
import 'long_tensor.dart';
import 'series.dart';
import 'text_series.dart';

part 'condition.dart';
part 'group_by.dart';
part 'index.dart';
part 'schema.dart';
part 'sort.dart';

/// A mutable, strongly typed table of [Column]s stored in chunks.
///
/// Every column has one fixed type, declared up front. Rows are appended
/// through [add], checked against the schema, and written straight into
/// typed buffers. Deletes are logical until [compact], and [concat] links
/// chunks without copying values.
class DataFrame {
  Schema _schema;
  final int _chunkSize;
  final List<_FrameSegment> _chunks;
  List<_ColumnBuilder> _builders;
  int _pendingLength = 0;

  // deleted rows per segment id; absent when a segment has none
  final Map<int, Bitset> _deleted;
  int _deletedCount;

  final Map<String, _NumericStats> _numericStats;
  final Set<String> _uncacheableColumns;

  // numeric columns whose running totals are kept current
  final Set<String> _tracked;
  final bool _aggregateCaching;

  final List<SortedIndex<Object?>> _indexes = [];

  // bumped when chunks are rebuilt, so indexes know to start over
  int _layout = 0;
  Map<int, _FrameSegment>? _segmentsById;

  // rows stored in chunks, excluding the pending buffer
  int _storedRows;

  // live rows before each chunk; rebuilt lazily after edits
  Int32List? _livePrefix;

  RowBuilder? _rowBuilder;

  static int _nextSegmentId = 0;

  DataFrame._(
    this._schema,
    this._chunkSize,
    this._chunks,
    this._deleted,
    this._numericStats,
    this._uncacheableColumns,
    this._tracked,
    this._aggregateCaching,
  )   : _builders = [
          for (final column in _schema) _ColumnBuilder.of(column, _chunkSize),
        ],
        _deletedCount =
            _deleted.values.fold(0, (total, rows) => total + rows.count),
        _storedRows = _chunks.fold(0, (total, chunk) => total + chunk.length);

  /// Creates an empty frame with the given typed [columns].
  ///
  /// Every numeric column keeps running totals for instant [sum], [mean],
  /// [min], [max] and [count], unless you list only some of them in
  /// [tracked]. Untracked columns are summed by scanning when asked, and
  /// skip the small bookkeeping cost on every edit.
  ///
  /// ```dart
  /// final people = DataFrame([Column.ints('age'), Column.strings('name')]);
  /// ```
  factory DataFrame(
    List<Column<Object?>> columns, {
    int chunkSize = 1024,
    Iterable<Column<num?>>? tracked,
  }) {
    _validateChunkSize(chunkSize);
    final schema = Schema._(columns);
    final names = <String>{};
    if (tracked == null) {
      names.addAll([
        for (final column in schema)
          if (column.kind.isNumeric) column.name,
      ]);
    } else {
      for (final column in tracked) {
        schema._indexOf(column);
        names.add(column.name);
      }
    }
    return DataFrame._(
      schema,
      chunkSize,
      [],
      {},
      {
        for (final name in names) name: _NumericStats(trackFrequencies: false),
      },
      {},
      names,
      true,
    );
  }

  /// Creates a frame from typed column [data] of equal length.
  ///
  /// ```dart
  /// final people = DataFrame.of([
  ///   age.of([36, 45]),
  ///   name.of(['ada', 'grace']),
  /// ]);
  /// ```
  factory DataFrame.of(
    List<ColumnData<Object?>> data, {
    int chunkSize = 1024,
    Iterable<Column<num?>>? tracked,
  }) {
    final frame = DataFrame(
      [for (final entry in data) entry.column],
      chunkSize: chunkSize,
      tracked: tracked,
    );
    final lengths = {for (final entry in data) entry.values.length};
    if (lengths.length > 1) {
      throw ArgumentError('All columns must have the same length');
    }
    frame._load([for (final entry in data) entry.values]);
    return frame;
  }

  /// Creates a frame over existing [series] without copying them.
  ///
  /// Each series must match its column's kind, such as an [IntSeries] for a
  /// [Column.ints] column. Changes to the series stay visible through the
  /// frame, so its aggregates are computed on demand instead of cached.
  factory DataFrame.fromSeries(
    Map<Column<Object?>, Series<Object?>> series, {
    int chunkSize = 1024,
  }) {
    _validateChunkSize(chunkSize);
    final schema = Schema._(series.keys.toList());
    final lengths = {for (final values in series.values) values.length};
    if (lengths.length > 1) {
      throw ArgumentError('All series must have the same length');
    }
    for (final MapEntry(key: column, value: values) in series.entries) {
      if (!_storesKind(values, column.kind)) {
        throw ArgumentError.value(values.runtimeType, column.name,
            'Series does not match column $column');
      }
      if (!column.isNullable && values.nullCount > 0) {
        throw ArgumentError.value(
            column.name, 'series', 'Column $column does not allow null');
      }
    }
    final frame = DataFrame._(schema, chunkSize, [], {}, {}, {}, {}, false);
    frame._addChunk({
      for (final MapEntry(key: column, value: values) in series.entries)
        column.name: values,
    });
    return frame;
  }

  /// The typed columns of this frame.
  Schema get schema => _schema;

  /// The number of rows that have not been deleted.
  int get length => physicalLength - _deletedCount;

  /// The number of stored rows, including rows marked for deletion.
  int get physicalLength => _storedRows + _pendingLength;

  /// The number of stored chunks, including a pending append buffer.
  int get physicalChunkCount => _chunks.length + (_pendingLength == 0 ? 0 : 1);

  // reading

  /// Returns the values of [column] over the live rows.
  DataFrameColumn<T> column<T>(Column<T> column) {
    _schema._indexOf(column);
    return DataFrameColumn._(this, column);
  }

  /// Returns the value of [column] in live row [row].
  T get<T>(Column<T> column, int row) {
    _schema._indexOf(column);
    _flushPending();
    final location = _locationAt(row);
    return _chunks[location.chunk].columns[column.name]!.valueAt(location.row)
        as T;
  }

  /// Returns live row [index] as a map from column name to value.
  Map<String, Object?> rowAt(int index) {
    _flushPending();
    final location = _locationAt(index);
    final chunk = _chunks[location.chunk];
    return Map.unmodifiable({
      for (final column in _schema)
        column.name: chunk.columns[column.name]!.valueAt(location.row),
    });
  }

  /// Returns [column]'s live values as one contiguous typed series.
  Series<Object?> toSeries(Column<Object?> column) {
    _schema._indexOf(column);
    _flushPending();
    final pieces = <_Piece>[];
    for (final chunk in _chunks) {
      final deleted = _deleted[chunk.id];
      pieces.add(_Piece(chunk,
          deleted == null ? _allRows(chunk.length) : (~deleted).toIndices()));
    }
    return _gather(column, pieces);
  }

  // editing

  /// Appends one row built by [fill].
  ///
  /// Every non-nullable column must be set; nullable columns left unset are
  /// stored as `null`. A row that fails validation is not added.
  ///
  /// ```dart
  /// people.add((row) => row
  ///   ..set(age, 36)
  ///   ..set(name, 'ada'));
  /// ```
  void add(void Function(RowBuilder row) fill) {
    final row = _rowBuilder ??= RowBuilder._(this);
    final generation = ++row._generation;
    fill(row);
    for (var i = 0; i < _builders.length; i++) {
      if (row._stamps[i] == generation) continue;
      final column = _builders[i].column;
      if (!column.isNullable) {
        throw ArgumentError('Missing value for column $column');
      }
      _builders[i].stageNull();
    }
    for (final builder in _builders) {
      builder.commit();
    }
    _pendingLength++;
    if (_pendingLength >= _chunkSize) _flushPending();
  }

  /// Marks live row [index] as deleted.
  ///
  /// Row data stays in its chunk until [compact] is called.
  void deleteRow(int index) {
    _flushPending();
    final location = _locationAt(index);
    final chunk = _chunks[location.chunk];
    (_deleted[chunk.id] ??= Bitset(chunk.length)).set(location.row);
    _deletedCount++;
    for (final column in _schema) {
      final stats = _numericStats[column.name];
      if (stats == null) continue;
      final value = chunk.columns[column.name]!.valueAt(location.row);
      if (value == null) continue;

      // extrema lost; rebuild once with frequencies so later deletes stay
      // cheap. the row is already marked deleted
      if (!stats.remove(value as num)) {
        _numericStats[column.name] = _rebuildNumericStats(column.name);
      }
    }
    _livePrefix = null;
  }

  /// Adds [column] to every row, filled with [fill].
  ///
  /// A numeric column keeps running totals unless [track] is false.
  /// Returns the handle so it can be used straight away.
  Column<T> addColumn<T>(Column<T> column, T fill, {bool track = true}) {
    _flushPending();
    final schema = Schema._([..._schema, column]);
    for (var i = 0; i < _chunks.length; i++) {
      final segment = _chunks[i];
      final builder = _ColumnBuilder.of(column, segment.length);
      builder.load(
          List<Object?>.filled(segment.length, fill), 0, segment.length);
      final series = builder.build();
      // new chunk map; other frames may share the old one
      _chunks[i] = _FrameSegment(
        _SeriesChunk({...segment.columns, column.name: series}),
        segment.id,
      );
    }
    _schema = schema;
    _builders = [..._builders, _ColumnBuilder.of(column, _chunkSize)];
    _rowBuilder = null;
    _segmentsById = null;
    if (column.kind.isNumeric && _aggregateCaching && track) {
      _startTracking(column.name);
    }
    return column;
  }

  /// Removes [column] from every row.
  void removeColumn(Column<Object?> column) {
    final index = _schema._indexOf(column);
    _flushPending();
    _schema = Schema._([..._schema]..removeAt(index));
    for (var i = 0; i < _chunks.length; i++) {
      final segment = _chunks[i];
      _chunks[i] = _FrameSegment(
        _SeriesChunk({...segment.columns}..remove(column.name)),
        segment.id,
      );
    }
    _builders = [..._builders]..removeAt(index);
    _rowBuilder = null;
    _segmentsById = null;
    _numericStats.remove(column.name);
    _uncacheableColumns.remove(column.name);
    _tracked.remove(column.name);
    _indexes.removeWhere((index) => index.column.name == column.name);
  }

  // tracking

  /// Starts keeping [column]'s running totals current on every edit.
  ///
  /// Counts the live rows once now; afterwards [sum], [mean], [min], [max]
  /// and [count] answer instantly.
  void track(Column<num?> column) {
    _schema._indexOf(column);
    if (!_aggregateCaching) {
      throw StateError('Frames over shared series cannot track totals');
    }
    _flushPending();
    if (_tracked.contains(column.name)) return;
    _startTracking(column.name);
  }

  /// Stops keeping [column]'s running totals; they are computed on demand.
  void untrack(Column<num?> column) {
    _schema._indexOf(column);
    _tracked.remove(column.name);
    _numericStats.remove(column.name);
    _uncacheableColumns.remove(column.name);
  }

  /// Whether [column]'s running totals are kept current.
  bool isTracked(Column<num?> column) {
    _schema._indexOf(column);
    return _tracked.contains(column.name);
  }

  void _startTracking(String name) {
    _tracked.add(name);
    _uncacheableColumns.remove(name);
    _numericStats[name] = _NumericStats(trackFrequencies: false);
    for (final segment in _chunks) {
      _recordColumnStats(name, segment.columns[name]!, _deleted[segment.id]);
    }
  }

  // sorting and indexing

  /// Returns a new frame with the rows ordered by [keys].
  ///
  /// The first key decides, later keys break ties, and rows that tie on
  /// every key keep their original order.
  ///
  /// ```dart
  /// frame.sort([price.desc, name.asc]);
  /// ```
  DataFrame sort(List<SortKey> keys) {
    final rows = _sortRows(keys);
    final columns = [for (final key in keys) _SortColumn.of(key, rows)];
    return _gatherFrame(rows, _sortedOrder(columns, rows.length),
        sameRows: true);
  }

  /// Returns the first [count] rows in the order of [keys].
  ///
  /// Much cheaper than sorting everything: a bounded heap keeps only the
  /// best rows seen so far.
  ///
  /// ```dart
  /// frame.top(10, [price.desc]); // the 10 most expensive rows
  /// ```
  DataFrame top(int count, List<SortKey> keys) {
    RangeError.checkNotNegative(count, 'count');
    final rows = _sortRows(keys);
    final columns = [for (final key in keys) _SortColumn.of(key, rows)];
    // one number key without nulls: heap straight on the raw keys
    if (columns case [final only] when !only.isText && only.nulls == null) {
      return _gatherFrame(rows, _topByKeys(only.keys, count), sameRows: false);
    }
    final order = _topRows(rows.length, count, (a, b) {
      for (final column in columns) {
        final result = column.compare(a, b);
        if (result != 0) return result;
      }
      return 0;
    });
    return _gatherFrame(rows, order, sameRows: false);
  }

  /// Returns a sorted index over [column], kept current as rows are added
  /// and deleted. Asking again for the same column returns the same index.
  SortedIndex<T> index<T>(Column<T> column) {
    _schema._indexOf(column);
    if (!_aggregateCaching) {
      throw StateError('Frames over shared series cannot keep indexes');
    }
    for (final index in _indexes) {
      if (index.column == column) return index as SortedIndex<T>;
    }
    final index = SortedIndex<T>._(this, column);
    _indexes.add(index);
    return index;
  }

  /// Stops maintaining the index over [column].
  void dropIndex(Column<Object?> column) {
    _schema._indexOf(column);
    _indexes.removeWhere((index) => index.column == column);
  }

  _RowSet _sortRows(List<SortKey> keys) {
    if (keys.isEmpty) throw ArgumentError('Sort by at least one column');
    for (final key in keys) {
      _schema._indexOf(key.column);
    }
    return _RowSet.live(this);
  }

  /// Copies [rows] into a new frame in [order].
  ///
  /// When [sameRows], the result holds exactly this frame's live rows, so
  /// running totals are copied rather than recounted.
  DataFrame _gatherFrame(_RowSet rows, Int32List order,
      {required bool sameRows}) {
    final chunks = <_FrameSegment>[];
    // source arrays are looked up once per column, not once per chunk
    final gatherers = {
      for (final column in _schema)
        column.name: _Gatherer.of(column, [
          for (final chunk in rows.chunks) chunk.columns[column.name]!,
        ]),
    };
    for (var start = 0; start < order.length; start += _chunkSize) {
      final end =
          start + _chunkSize < order.length ? start + _chunkSize : order.length;
      final sourceOf = Int32List(end - start);
      final rowOf = Int32List(end - start);
      for (var i = start; i < end; i++) {
        sourceOf[i - start] = rows.chunkOf[order[i]];
        rowOf[i - start] = rows.rowOf[order[i]];
      }
      chunks.add(_FrameSegment(
        _SeriesChunk({
          for (final column in _schema)
            column.name: gatherers[column.name]!.build(sourceOf, rowOf),
        }),
        _newSegmentId(),
      ));
    }
    if (!sameRows) return _fromSelectedChunks(chunks);
    return DataFrame._(
      _schema,
      _chunkSize,
      chunks,
      {},
      {
        for (final MapEntry(:key, :value) in _numericStats.entries)
          key: value.copy(),
      },
      {..._uncacheableColumns},
      {..._tracked},
      _aggregateCaching,
    );
  }

  /// Returns the chunk with segment [id].
  _FrameSegment _segment(int id) =>
      (_segmentsById ??= {for (final chunk in _chunks) chunk.id: chunk})[id]!;

  // querying

  /// Returns one flag per live row: set where [where] selects the row.
  ///
  /// ```dart
  /// final adults = frame.mask((c) => c(age).gte(18));
  /// adults.count; // how many rows matched
  /// ```
  Bitset mask(Where where) {
    final condition = _prepare(where);
    final output = Bitset(length);
    var logicalRow = 0;
    for (final chunk in _chunks) {
      final selected = condition._evaluate(chunk);
      final deleted = _deleted[chunk.id];
      if (deleted == null) {
        output.orAt(logicalRow, selected);
        logicalRow += chunk.length;
        continue;
      }
      for (var row = 0; row < chunk.length; row++) {
        if (deleted[row]) continue;
        if (selected[row]) output.set(logicalRow);
        logicalRow++;
      }
    }
    return output;
  }

  /// Returns a new frame with only the rows selected by [where].
  ///
  /// ```dart
  /// frame.filter((c) => c(name).contains('lin'));
  /// frame.filter((c) => c(name).contains(RegExp(r'^a')) | c(age).gt(60));
  /// ```
  DataFrame filter(Where where) {
    final condition = _prepare(where);
    final selectedChunks = <_FrameSegment>[];
    for (final chunk in _chunks) {
      _appendSelectedChunk(
        chunk,
        _liveRows(condition, chunk).toIndices(),
        selectedChunks,
      );
    }
    return _fromSelectedChunks(selectedChunks);
  }

  /// Returns a lightweight view of the rows selected by [where].
  ///
  /// Nothing is copied: the view points at this frame's rows, which makes it
  /// faster than [filter] when you only need to read or total the results.
  DataFrameView view(Where where) {
    final condition = _prepare(where);
    final rows = <_RowPointer>[];
    for (final chunk in _chunks) {
      for (final row in _liveRows(condition, chunk).toIndices()) {
        rows.add(_RowPointer(chunk, row));
      }
    }
    return DataFrameView._(this, _schema, rows);
  }

  /// Groups rows by the values of the [keys] columns.
  ///
  /// ```dart
  /// frame.groupBy([city]).agg([Agg.count(), Agg.mean(age)]);
  /// ```
  GroupBy groupBy(List<Column<Object?>> keys) {
    if (keys.isEmpty) {
      throw ArgumentError.value(keys, 'keys', 'Group by at least one column');
    }
    keys.forEach(_schema._indexOf);
    return GroupBy._(this, List.unmodifiable(keys));
  }

  Condition _prepare(Where where) {
    _flushPending();
    final condition = where(const Columns._());
    condition._validate(this);
    return condition;
  }

  /// Returns the live rows of [chunk] selected by [condition].
  Bitset _liveRows(Condition condition, _FrameSegment chunk) {
    final selected = condition._evaluate(chunk);
    final deleted = _deleted[chunk.id];
    return deleted == null ? selected : selected.andNot(deleted);
  }

  void _appendSelectedChunk(
    _FrameSegment source,
    List<int> selectedRows,
    List<_FrameSegment> output,
  ) {
    if (selectedRows.isEmpty) return;
    for (var start = 0; start < selectedRows.length; start += _chunkSize) {
      final end = (start + _chunkSize).clamp(0, selectedRows.length).toInt();
      final indices = selectedRows.sublist(start, end);
      output.add(_FrameSegment(
        _SeriesChunk({
          for (final column in _schema)
            column.name: _takeSeries(source.columns[column.name]!, indices),
        }),
        _newSegmentId(),
      ));
    }
  }

  /// Wraps already-typed [chunks] in a new frame with this frame's schema.
  DataFrame _fromSelectedChunks(List<_FrameSegment> chunks) {
    final stats = <String, _NumericStats>{};
    final uncacheable = <String>{};
    for (final column in _schema) {
      if (!_tracked.contains(column.name)) continue;
      final columnStats = _NumericStats(trackFrequencies: false);
      final cacheable = chunks.every(
        (chunk) => _addSeriesToStats(columnStats, chunk.columns[column.name]!),
      );
      if (cacheable) {
        stats[column.name] = columnStats;
      } else {
        uncacheable.add(column.name);
      }
    }
    return DataFrame._(_schema, _chunkSize, chunks, {}, stats, uncacheable,
        {..._tracked}, true);
  }

  static Series<Object?> _takeSeries(
          Series<Object?> series, List<int> indices) =>
      switch (series) {
        IntSeries() => series.take(indices),
        FloatSeries() => series.take(indices),
        LongSeries() => series.take(indices),
        DoubleSeries() => series.take(indices),
        StringSeries() => series.take(indices),
        BoolSeries() => series.take(indices),
        ObjectSeries() => series.take(indices),
      };

  // aggregates

  /// Returns the sum of numeric [column] over live rows.
  ///
  /// Owned frames return the running total instantly; frames over shared
  /// series are scanned so outside changes stay visible.
  num sum(Column<num?> column) {
    _schema._indexOf(column);
    _flushPending();
    final cached = _aggregateCaching ? _numericStats[column.name] : null;
    if (cached != null) return cached.sum;

    num total = 0;
    for (final chunk in _chunks) {
      final values = chunk.columns[column.name]!;
      final deleted = _deleted[chunk.id];
      if (deleted == null) {
        total += _typedSum(values);
        continue;
      }
      for (var row = 0; row < chunk.length; row++) {
        if (deleted[row]) continue;
        final value = values.valueAt(row);
        if (value != null) total += value as num;
      }
    }
    return total;
  }

  /// Returns the number of live non-null values in numeric [column].
  int count(Column<num?> column) => _numericStatsFor(column).count;

  /// Returns the mean of numeric [column], or `null` when it has no values.
  double? mean(Column<num?> column) {
    final stats = _numericStatsFor(column);
    if (stats.count == 0) return null;
    return stats.sum / stats.count;
  }

  /// Returns the smallest live value of [column], or `null` when empty.
  T? min<T extends num?>(Column<T> column) =>
      _numericStatsFor(column).minimum as T?;

  /// Returns the largest live value of [column], or `null` when empty.
  T? max<T extends num?>(Column<T> column) =>
      _numericStatsFor(column).maximum as T?;

  // combining and compacting

  /// Combines this frame and [other] by linking their chunks.
  ///
  /// Both frames must declare the same columns. Nothing is copied, and later
  /// edits to either frame stay local to it.
  DataFrame concat(DataFrame other) {
    _flushPending();
    other._flushPending();
    if (!_schema._sameColumns(other._schema)) {
      throw ArgumentError(
          'Frames must have the same columns: $_schema vs ${other._schema}');
    }
    final (leftChunks, leftDeletes) = _copySegmentsForConcat(this);
    final (rightChunks, rightDeletes) = _copySegmentsForConcat(other);
    final aggregateCaching = _aggregateCaching && other._aggregateCaching;
    final tracked =
        aggregateCaching ? _tracked.intersection(other._tracked) : <String>{};
    final numericStats = <String, _NumericStats>{};
    if (aggregateCaching) {
      for (final column in _schema) {
        if (!tracked.contains(column.name)) continue;
        final left = _numericStats[column.name];
        final right = other._numericStats[column.name];
        if (left != null && right != null) {
          numericStats[column.name] = left.copy()..merge(right);
        }
      }
    }
    return DataFrame._(
      _schema,
      _chunkSize,
      [...leftChunks, ...rightChunks],
      {...leftDeletes, ...rightDeletes},
      numericStats,
      {
        ..._uncacheableColumns,
        ...other._uncacheableColumns,
        for (final name in tracked)
          if (!numericStats.containsKey(name)) name,
      },
      tracked,
      aggregateCaching,
    );
  }

  /// Drops deleted rows and merges small chunks to free memory.
  ///
  /// Chunks without deletes that are at least half full are kept as they
  /// are. Only changed or small chunks are rebuilt, copying their live rows
  /// straight between typed arrays. Values never change, so running totals
  /// carry over untouched.
  void compact() {
    _flushPending();
    final output = <_FrameSegment>[];
    final pieces = <_Piece>[];
    var pendingRows = 0;

    void emit() {
      if (pieces.isEmpty) return;
      output.add(_FrameSegment(
        _SeriesChunk({
          for (final column in _schema) column.name: _gather(column, pieces),
        }),
        _newSegmentId(),
      ));
      pieces.clear();
      pendingRows = 0;
    }

    for (final chunk in _chunks) {
      final deleted = _deleted[chunk.id];
      if (deleted == null && chunk.length * 2 >= _chunkSize) {
        emit();
        output.add(chunk);
        continue;
      }
      var rows =
          deleted == null ? _allRows(chunk.length) : (~deleted).toIndices();
      while (rows.isNotEmpty) {
        final room = _chunkSize - pendingRows;
        final taken = rows.length <= room ? rows : rows.sublist(0, room);
        pieces.add(_Piece(chunk, taken));
        pendingRows += taken.length;
        rows = rows.length <= room ? const [] : rows.sublist(room);
        if (pendingRows == _chunkSize) emit();
      }
    }
    emit();

    _chunks
      ..clear()
      ..addAll(output);
    _storedRows = output.fold(0, (total, chunk) => total + chunk.length);
    _deleted.clear();
    _deletedCount = 0;
    _livePrefix = null;
    _segmentsById = null;
    _layout++;
  }

  /// Copies the [pieces] rows of [column] into one typed series.
  static Series<Object?> _gather(Column<Object?> column, List<_Piece> pieces) {
    final name = column.name;
    final total = pieces.fold(0, (count, piece) => count + piece.rows.length);
    final nulls = _gatherNulls(name, pieces, total);
    var at = 0;
    switch (column.kind) {
      case ColumnKind.ints:
        final out = Int32List(total);
        for (final piece in pieces) {
          final tensor = (piece.series(name) as IntSeries).tensor;
          final data = tensor.buffer;
          final offset = tensor.offset;
          for (final row in piece.rows) {
            out[at++] = data[offset + row];
          }
        }
        return IntSeries(name, IntTensor.wrap(out), nulls: nulls);
      case ColumnKind.longs:
        final out = Int64List(total);
        for (final piece in pieces) {
          final tensor = (piece.series(name) as LongSeries).tensor;
          final data = tensor.buffer;
          final offset = tensor.offset;
          for (final row in piece.rows) {
            out[at++] = data[offset + row];
          }
        }
        return LongSeries(name, LongTensor.wrap(out), nulls: nulls);
      case ColumnKind.floats:
        final out = Float32List(total);
        for (final piece in pieces) {
          final tensor = (piece.series(name) as FloatSeries).tensor;
          final data = tensor.buffer;
          final offset = tensor.offset;
          for (final row in piece.rows) {
            out[at++] = data[offset + row];
          }
        }
        return FloatSeries(name, FloatTensor.wrap(out), nulls: nulls);
      case ColumnKind.doubles:
        final out = Float64List(total);
        for (final piece in pieces) {
          final tensor = (piece.series(name) as DoubleSeries).tensor;
          final data = tensor.buffer;
          final offset = tensor.offset;
          for (final row in piece.rows) {
            out[at++] = data[offset + row];
          }
        }
        return DoubleSeries(name, DoubleTensor.wrap(out), nulls: nulls);
      case ColumnKind.strings:
        final text = TextSeries.gather(name, [
          for (final piece in pieces)
            ((piece.series(name) as StringSeries).text, piece.rows),
        ]);
        return StringSeries.fromText(name, text, nulls: nulls);
      case ColumnKind.bools:
        final out = Bitset(total);
        for (final piece in pieces) {
          final values = (piece.series(name) as BoolSeries).values;
          for (final row in piece.rows) {
            if (values[row]) out.set(at);
            at++;
          }
        }
        return BoolSeries(name, out, nulls: nulls);
    }
  }

  static Bitset? _gatherNulls(String name, List<_Piece> pieces, int total) {
    if (pieces.every((piece) => piece.series(name).nulls == null)) return null;
    final out = Bitset(total);
    var at = 0;
    for (final piece in pieces) {
      final nulls = piece.series(name).nulls;
      if (nulls == null) {
        at += piece.rows.length;
        continue;
      }
      for (final row in piece.rows) {
        if (nulls[row]) out.set(at);
        at++;
      }
    }
    return out;
  }

  static List<int> _allRows(int length) =>
      List<int>.generate(length, (row) => row, growable: false);

  // internals

  /// Writes column-ordered [values] through the typed builders, chunk by
  /// chunk.
  void _load(List<List<Object?>> values) {
    final rowCount = values.isEmpty ? 0 : values.first.length;
    for (var start = 0; start < rowCount; start += _chunkSize) {
      final end = (start + _chunkSize).clamp(0, rowCount).toInt();
      for (var i = 0; i < _builders.length; i++) {
        _builders[i].load(values[i], start, end);
      }
      _pendingLength = end - start;
      _flushPending();
    }
  }

  void _flushPending() {
    if (_pendingLength == 0) return;
    final series = <String, Series<Object?>>{
      for (final builder in _builders) builder.column.name: builder.build(),
    };
    _addChunk(series);
    series.forEach((name, values) => _recordColumnStats(name, values));
    _pendingLength = 0;
  }

  /// Folds a chunk's stored [values] into [name]'s running totals, skipping
  /// [deleted] rows.
  void _recordColumnStats(String name, Series<Object?> values,
      [Bitset? deleted]) {
    if (!_aggregateCaching || _uncacheableColumns.contains(name)) return;
    final stats = _numericStats[name];
    if (stats == null) return;
    if (!_addSeriesToStats(stats, values, deleted)) {
      _uncacheableColumns.add(name);
      _numericStats.remove(name);
    }
  }

  /// Adds every non-null stored value of numeric [series] to [stats],
  /// skipping [deleted] rows.
  ///
  /// Returns false when a value is not finite and cannot be cached.
  static bool _addSeriesToStats(_NumericStats stats, Series<Object?> series,
      [Bitset? deleted]) {
    for (var row = 0; row < series.length; row++) {
      if (deleted != null && deleted[row]) continue;
      final value = series.valueAt(row);
      if (value == null) continue;
      if (value is double && !value.isFinite) return false;
      stats.add(value as num);
    }
    return true;
  }

  void _addChunk(Map<String, Series<Object?>> series) {
    final segment = _FrameSegment(_SeriesChunk(series), _newSegmentId());
    _chunks.add(segment);
    _storedRows += segment.length;
    _livePrefix = null;
    _segmentsById = null;
    for (final index in _indexes) {
      index._onChunkAdded(segment);
    }
  }

  /// Returns the live rows before each chunk, with the total at the end.
  Int32List _buildLivePrefix() {
    final prefix = Int32List(_chunks.length + 1);
    for (var i = 0; i < _chunks.length; i++) {
      final chunk = _chunks[i];
      prefix[i + 1] =
          prefix[i] + chunk.length - (_deleted[chunk.id]?.count ?? 0);
    }
    return _livePrefix = prefix;
  }

  /// Finds the chunk and physical row of live row [index].
  ///
  /// Binary-searches the per-chunk live counts, then skips deleted rows
  /// 32 at a time inside the chunk.
  ({int chunk, int row}) _locationAt(int index) {
    if (index < 0 || index >= length) {
      throw RangeError.index(index, this, 'index');
    }
    final prefix = _livePrefix ?? _buildLivePrefix();
    var low = 0;
    var high = _chunks.length - 1;
    while (low < high) {
      final mid = (low + high + 1) >> 1;
      if (prefix[mid] <= index) {
        low = mid;
      } else {
        high = mid - 1;
      }
    }
    final local = index - prefix[low];
    final deleted = _deleted[_chunks[low].id];
    return (chunk: low, row: deleted == null ? local : deleted.nthClear(local));
  }

  _NumericStats _numericStatsFor(Column<Object?> column) {
    _schema._indexOf(column);
    _flushPending();
    if (_aggregateCaching) {
      final cached = _numericStats[column.name];
      if (cached != null) return cached;
    }
    final stats = _NumericStats(trackFrequencies: false);
    for (final chunk in _chunks) {
      final values = chunk.columns[column.name]!;
      final deleted = _deleted[chunk.id];
      for (var row = 0; row < chunk.length; row++) {
        if (deleted != null && deleted[row]) continue;
        final value = values.valueAt(row);
        if (value != null) stats.add(value as num);
      }
    }
    return stats;
  }

  /// Recounts [name]'s live values, tracking value frequencies so min and
  /// max survive later deletes without another scan.
  _NumericStats _rebuildNumericStats(String name) {
    final stats = _NumericStats();
    for (final segment in _chunks) {
      final values = segment.columns[name]!;
      final deleted = _deleted[segment.id];
      for (var row = 0; row < segment.length; row++) {
        if (deleted != null && deleted[row]) continue;
        final value = values.valueAt(row);
        if (value != null) stats.add(value as num);
      }
    }
    return stats;
  }

  static int _newSegmentId() => _nextSegmentId++;

  static (List<_FrameSegment>, Map<int, Bitset>) _copySegmentsForConcat(
      DataFrame frame) {
    final newSegments = <_FrameSegment>[];
    final deletes = <int, Bitset>{};
    for (final segment in frame._chunks) {
      final newId = _newSegmentId();
      newSegments.add(_FrameSegment(segment.data, newId));
      final deleted = frame._deleted[segment.id];
      if (deleted != null) deletes[newId] = deleted.copy();
    }
    return (newSegments, deletes);
  }

  /// Returns the sum of a numeric series' stored values; nulls hold zero.
  static num _typedSum(Series<Object?> values) => switch (values) {
        IntSeries() => values.sum(),
        FloatSeries() => values.sum(),
        LongSeries() => values.sum(),
        DoubleSeries() => values.sum(),
        _ => throw StateError('Column ${values.name} is not numeric'),
      };

  /// Whether [series] is the storage type for [kind].
  static bool _storesKind(Series<Object?> series, ColumnKind kind) =>
      switch (kind) {
        ColumnKind.ints => series is IntSeries,
        ColumnKind.longs => series is LongSeries,
        ColumnKind.floats => series is FloatSeries,
        ColumnKind.doubles => series is DoubleSeries,
        ColumnKind.strings => series is StringSeries,
        ColumnKind.bools => series is BoolSeries,
      };

  static void _validateChunkSize(int chunkSize) {
    if (chunkSize <= 0) {
      throw ArgumentError.value(chunkSize, 'chunkSize', 'Must be positive');
    }
  }
}

/// Some rows of one chunk, in order; a unit of work for [DataFrame.compact].
final class _Piece {
  final _FrameSegment segment;
  final List<int> rows;

  _Piece(this.segment, this.rows);

  Series<Object?> series(String name) => segment.columns[name]!;
}

/// The live values of one [DataFrame] column, typed as [T].
class DataFrameColumn<T> extends IterableBase<T> {
  final DataFrame _frame;
  final Column<T> _column;

  DataFrameColumn._(this._frame, this._column);

  @override
  int get length => _frame.length;

  /// Returns the value at live row [index].
  T operator [](int index) => _frame.get(_column, index);

  @override
  Iterator<T> get iterator {
    _frame._flushPending();
    return _ColumnIterator<T>(_frame, _column.name);
  }
}

/// Walks a column chunk by chunk, skipping deleted rows.
final class _ColumnIterator<T> implements Iterator<T> {
  final List<_FrameSegment> _chunks;
  final Map<int, Bitset> _deleted;
  final String _name;
  int _chunkIndex = -1;
  int _row = 0;
  Series<Object?>? _series;
  Bitset? _chunkDeleted;
  T? _current;

  _ColumnIterator(DataFrame frame, this._name)
      : _chunks = frame._chunks,
        _deleted = frame._deleted;

  @override
  T get current => _current as T;

  @override
  bool moveNext() {
    while (true) {
      final series = _series;
      if (series != null && _row < series.length) {
        final row = _row++;
        final deleted = _chunkDeleted;
        if (deleted != null && deleted[row]) continue;
        _current = series.valueAt(row) as T;
        return true;
      }
      if (++_chunkIndex >= _chunks.length) {
        _current = null;
        return false;
      }
      final chunk = _chunks[_chunkIndex];
      _series = chunk.columns[_name];
      _chunkDeleted = _deleted[chunk.id];
      _row = 0;
    }
  }
}

final class _SeriesChunk {
  final Map<String, Series<Object?>> columns;

  _SeriesChunk(this.columns);

  int get length => columns.values.first.length;
}

final class _FrameSegment {
  final _SeriesChunk data;
  final int id;

  _FrameSegment(this.data, this.id);

  Map<String, Series<Object?>> get columns => data.columns;
  int get length => data.length;
}

final class _RowPointer {
  final _FrameSegment segment;
  final int row;

  const _RowPointer(this.segment, this.row);
}

/// A non-copying snapshot of selected [DataFrame] rows.
///
/// Reads and totals go straight to the source frame's storage. The view
/// keeps the schema and rows it was created with.
class DataFrameView extends IterableBase<Map<String, Object?>> {
  final DataFrame _frame;
  final Schema _schema;
  final List<_RowPointer> _rows;

  DataFrameView._(this._frame, this._schema, List<_RowPointer> rows)
      : _rows = List.unmodifiable(rows);

  /// The typed columns of the selected rows.
  Schema get schema => _schema;

  @override
  int get length => _rows.length;

  /// Returns the values of [column] over the selected rows.
  DataFrameViewColumn<T> column<T>(Column<T> column) {
    _schema._indexOf(column);
    return DataFrameViewColumn._(this, column);
  }

  /// Returns the value of [column] in selected row [row].
  T get<T>(Column<T> column, int row) {
    _schema._indexOf(column);
    final pointer = _rows[row];
    return pointer.segment.columns[column.name]!.valueAt(pointer.row) as T;
  }

  /// Returns selected row [index] as a map from column name to value.
  Map<String, Object?> rowAt(int index) {
    final pointer = _rows[index];
    return Map.unmodifiable({
      for (final column in _schema)
        column.name: pointer.segment.columns[column.name]!.valueAt(pointer.row),
    });
  }

  /// Sums the non-null values of numeric [column] in the selected rows.
  num sum(Column<num?> column) => _numeric(column).$1;

  /// Returns the mean of numeric [column], or `null` when it has no values.
  double? mean(Column<num?> column) {
    final (total, count) = _numeric(column);
    return count == 0 ? null : total / count;
  }

  (num, int) _numeric(Column<num?> column) {
    _schema._indexOf(column);
    num total = 0;
    var count = 0;
    for (final pointer in _rows) {
      final value = pointer.segment.columns[column.name]!.valueAt(pointer.row);
      if (value == null) continue;
      total += value as num;
      count++;
    }
    return (total, count);
  }

  /// Narrows this view to the rows also selected by [where].
  DataFrameView filter(Where where) {
    final condition = where(const Columns._()).._validate(_frame);
    final selected = <_FrameSegment, Bitset>{};
    return DataFrameView._(_frame, _schema, [
      for (final pointer in _rows)
        if (selected.putIfAbsent(pointer.segment,
            () => condition._evaluate(pointer.segment))[pointer.row])
          pointer,
    ]);
  }

  /// Copies the selected rows into an independent [DataFrame].
  DataFrame materialize() {
    final chunks = <_FrameSegment>[];
    _FrameSegment? segment;
    var selectedRows = <int>[];
    for (final pointer in _rows) {
      if (segment != null &&
          !identical(pointer.segment, segment) &&
          selectedRows.isNotEmpty) {
        _frame._appendSelectedChunk(segment, selectedRows, chunks);
        selectedRows = <int>[];
      }
      segment = pointer.segment;
      selectedRows.add(pointer.row);
    }
    if (segment != null && selectedRows.isNotEmpty) {
      _frame._appendSelectedChunk(segment, selectedRows, chunks);
    }
    return _frame._fromSelectedChunks(chunks);
  }

  @override
  Iterator<Map<String, Object?>> get iterator => _iterate().iterator;

  Iterable<Map<String, Object?>> _iterate() sync* {
    for (var index = 0; index < length; index++) {
      yield rowAt(index);
    }
  }
}

/// The values of one column over a [DataFrameView]'s rows, typed as [T].
class DataFrameViewColumn<T> extends IterableBase<T> {
  final DataFrameView _view;
  final Column<T> _column;

  DataFrameViewColumn._(this._view, this._column);

  @override
  int get length => _view.length;

  T operator [](int index) => _view.get(_column, index);

  @override
  Iterator<T> get iterator => _iterate().iterator;

  Iterable<T> _iterate() sync* {
    for (var index = 0; index < length; index++) {
      yield this[index];
    }
  }
}

/// Running sum, count, min and max for one numeric column.
///
/// Stats start without value frequencies, so building and appending only
/// pay for a sum and two comparisons per value. The first delete that
/// removes the current min or max rebuilds them once with frequencies,
/// after which every delete stays cheap.
final class _NumericStats {
  final SplayTreeMap<num, int> _frequencies = SplayTreeMap<num, int>();
  bool _tracksFrequencies;
  num sum = 0;
  int count = 0;
  num? _minimum;
  num? _maximum;

  _NumericStats({bool trackFrequencies = true})
      : _tracksFrequencies = trackFrequencies;

  num? get minimum => _minimum;
  num? get maximum => _maximum;

  void add(num value) {
    if (count == 0 || value < _minimum!) _minimum = value;
    if (count == 0 || value > _maximum!) _maximum = value;
    sum += value;
    count++;
    if (_tracksFrequencies) {
      _frequencies.update(
        value,
        (frequency) => frequency + 1,
        ifAbsent: () => 1,
      );
    }
  }

  /// Removes [value] and returns whether [minimum] and [maximum] are still
  /// exact; callers rebuild the stats from live rows when this is false.
  bool remove(num value) {
    sum -= value;
    count--;
    if (!_tracksFrequencies) {
      return value != _minimum && value != _maximum;
    }
    final frequency = _frequencies[value];
    if (frequency == null) return false;
    if (frequency == 1) {
      _frequencies.remove(value);
      if (_frequencies.isEmpty) {
        _minimum = null;
        _maximum = null;
      } else {
        if (value == _minimum) _minimum = _frequencies.firstKey();
        if (value == _maximum) _maximum = _frequencies.lastKey();
      }
    } else {
      _frequencies[value] = frequency - 1;
    }
    return true;
  }

  _NumericStats copy() {
    final result = _NumericStats(trackFrequencies: _tracksFrequencies)
      ..sum = sum
      ..count = count
      .._minimum = _minimum
      .._maximum = _maximum;
    result._frequencies.addAll(_frequencies);
    return result;
  }

  void merge(_NumericStats other) {
    sum += other.sum;
    count += other.count;
    if (!_tracksFrequencies || !other._tracksFrequencies) {
      _tracksFrequencies = false;
      _frequencies.clear();
      if (_minimum == null ||
          other._minimum != null && other._minimum! < _minimum!) {
        _minimum = other._minimum;
      }
      if (_maximum == null ||
          other._maximum != null && other._maximum! > _maximum!) {
        _maximum = other._maximum;
      }
      return;
    }
    other._frequencies.forEach((value, frequency) {
      _frequencies.update(value, (current) => current + frequency,
          ifAbsent: () => frequency);
    });
    if (_frequencies.isNotEmpty) {
      _minimum = _frequencies.firstKey();
      _maximum = _frequencies.lastKey();
    }
  }
}
