// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:collection';
import 'dart:typed_data';

import 'bitset.dart';
import 'running_quantile.dart';
import 'double_tensor.dart';
import 'float_tensor.dart';
import 'int_tensor.dart';
import 'long_tensor.dart';
import 'parallel/pool.dart';
import 'series.dart';
import 'text_series.dart';
import 'accurate_sum.dart';
import 'condition.dart';
import 'constraint.dart';
import 'group_by.dart';
import 'history.dart';
import 'index.dart';
import 'join.dart';
import 'derived.dart';
import 'edit.dart';
import 'expr.dart';
import 'live_group_by.dart';
import 'quantile.dart';
import 'monoid.dart';
import 'parallel_join.dart';
import 'parallel_work.dart';
import 'range_totals.dart';
import 'read_arrow.dart';
import 'read_csv.dart';
import 'read_json.dart';
import 'read_parquet.dart';
import 'schema.dart';
import 'sort.dart';
import 'spatial_index.dart';
import 'tracker.dart';
import 'vectored_file.dart';
import 'watch.dart';

/// A mutable, strongly typed table of [Column]s stored in chunks.
///
/// Every column has one fixed type, declared up front. Rows are appended
/// through [add], checked against the schema, and written straight into
/// typed buffers. Deletes are logical until [compact], and [concat] links
/// chunks without copying values.
class DataFrame {
  Schema _schema;
  final int _chunkSize;
  final List<FrameSegment> _chunks;
  List<ColumnBuilder> _builders;
  int _pendingLength = 0;

  // deleted rows per segment id; absent when a segment has none
  final Map<int, Bitset> _deleted;
  int _deletedCounter;

  // monoids kept current per column or expression; see [track]
  final Map<Expr<Object?>, ColumnTracking> _tracking;
  final bool _aggregateCaching;

  final List<SortedIndex<Object?>> _indexes = [];
  final List<SpatialIndex> _spatial = [];

  // set for tables opened from a .vctr file, so saving appends changes
  VctrOrigin? _vctrOrigin;
  final List<LiveGroupBy> _liveGroups = [];
  final List<RangeTotals<Object?>> _rangeTotals = [];

  // bumped when chunks are rebuilt, so indexes know to start over
  int _layout = 0;
  Map<int, FrameSegment>? _segmentsById;
  Map<int, int>? _positionsById;

  // rows stored in chunks, excluding the pending buffer
  int _storedRows;

  // live rows before each chunk; rebuilt lazily after edits
  Int32List? _livePrefix;

  RowBuilder? _rowBuilder;

  // the cores this table may use; see [DataFrame.of]
  WorkerPool? _workers;

  // which rows to keep as new ones arrive; see [keepLast] and [keepWithin]
  _Window? _window;

  // the latest time a [keepWithin] window has seen, in microseconds
  int? _newestMicros;

  // the watches told of every change; see [watch]
  ChangeHub? _hub;

  // the steps undo and redo replay; see [history]
  HistoryLog? _history;

  // rows of chunks a window let go of, so added rows keep their numbers
  int _droppedRows = 0;

  // set while a window drops rows, which are not steps
  bool _windowing = false;

  // set by freeze: no row or column changes again
  bool _frozen = false;

  // the rules every change keeps; see [require] and [unique]
  ConstraintRules? _rules;

  // set while undo replays steps, whose states already kept the rules
  bool _replaying = false;

  static int _nextSegmentId = 0;

  DataFrame._internal(
    this._schema,
    this._chunkSize,
    this._chunks,
    this._deleted,
    this._tracking,
    this._aggregateCaching,
  )   : _builders = [
          for (final column in _schema) ColumnBuilder.of(column, _chunkSize),
        ],
        _deletedCounter =
            _deleted.values.fold(0, (total, rows) => total + rows.count),
        _storedRows = _chunks.fold(0, (total, chunk) => total + chunk.length);

  /// Creates an empty frame with the given typed [columns].
  ///
  /// Every numeric column tracks its totals for instant [sum], [mean],
  /// [min], [max] and [count], unless you list only some of them in
  /// [tracked]. Tracking is lazy: the first read counts the rows once,
  /// and every edit after that keeps the totals current. Untracked columns
  /// are scanned each time they are asked.
  ///
  /// Give a [WorkerPool] as [workers] to spread large operations across
  /// its cores. Tables made from this one, by filters, joins and so on,
  /// use the same pool. Results are the same either way.
  ///
  /// ```dart
  /// final people = DataFrame([Column.ints('age'), Column.strings('name')]);
  /// ```
  factory DataFrame(
    List<Column<Object?>> columns, {
    int chunkSize = 1024,
    Iterable<Column<num?>>? tracked,
    WorkerPool? workers,
  }) {
    validateChunkSize(chunkSize);
    final schema = Schema.internal(columns);
    final defaults = <Column<Object?>>{};
    if (tracked == null) {
      defaults.addAll([
        for (final column in schema)
          if (column.kind.isNumeric) column,
      ]);
    } else {
      for (final column in tracked) {
        defaults.add(schema.columns[schema.indexOf(column)]);
      }
    }
    final frame = DataFrame._internal(schema, chunkSize, [], {}, {}, true)
      .._workers = workers;
    for (final column in defaults) {
      frame.trackDefaults(column);
    }
    return frame;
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
    WorkerPool? workers,
  }) {
    final frame = DataFrame(
      [for (final entry in data) entry.column],
      chunkSize: chunkSize,
      tracked: tracked,
      workers: workers,
    );
    final lengths = {for (final entry in data) entry.values.length};
    if (lengths.length > 1) {
      throw ArgumentError('All columns must have the same length');
    }
    frame.load([for (final entry in data) entry.values]);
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
    validateChunkSize(chunkSize);
    final schema = Schema.internal(series.keys.toList());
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
    final frame = DataFrame._internal(schema, chunkSize, [], {}, {}, false);
    frame.addChunk({
      for (final MapEntry(key: column, value: values) in series.entries)
        column.name: values,
    });
    return frame;
  }

  /// Reads CSV [bytes] into a frame of [columns].
  ///
  /// With a [header] (the default), the first record names the fields and
  /// each column is found by its name; fields with no column are skipped.
  /// Without one, the columns take the first fields in order.
  ///
  /// Values are parsed straight from the bytes as each column declares:
  /// whole numbers, decimals (also `NaN` and `inf`), `true`/`false` or
  /// `1`/`0`, ISO 8601 dates and date-times (UTC unless an offset is
  /// given), and durations as whole microseconds. An unquoted field equal
  /// to one of the [missing] markers is a missing value; a quoted one is
  /// always text, so `""` is the empty text. A bad value throws a
  /// [FormatException] naming its record and column.
  ///
  /// ```dart
  /// final sales = DataFrame.fromCsv(bytes, [
  ///   Column.strings('region'),
  ///   Column.doubles('amount').nullable,
  /// ]);
  /// ```
  factory DataFrame.fromCsv(
    Uint8List bytes,
    List<Column<Object?>> columns, {
    String separator = ',',
    bool header = true,
    Set<String> missing = const {''},
    int chunkSize = 1024,
    Iterable<Column<num?>>? tracked,
    WorkerPool? workers,
  }) {
    validateChunkSize(chunkSize);
    return readCsv(bytes, columns,
        separator: separator,
        header: header,
        missing: missing,
        chunkSize: chunkSize,
        tracked: tracked,
        workers: workers);
  }

  /// Reads JSON records in [bytes] into a frame of [columns].
  ///
  /// The records are objects, either in one top-level array or one after
  /// another as in JSON Lines. Each object is a row and its keys name
  /// columns; other keys are skipped, and a missing key or `null` is a
  /// missing value. Numbers fill number columns, `true` and `false` flag
  /// columns, and text fills text columns, or date columns when written in
  /// ISO 8601 as for [DataFrame.fromCsv]. A value that does not fit its
  /// column throws a [FormatException] naming its record and column.
  ///
  /// ```dart
  /// final people = DataFrame.fromJson(
  ///   utf8.encode('[{"name": "ada", "age": 36}, {"name": "grace"}]'),
  ///   [Column.strings('name'), Column.ints('age').nullable],
  /// );
  /// ```
  factory DataFrame.fromJson(
    Uint8List bytes,
    List<Column<Object?>> columns, {
    int chunkSize = 1024,
    Iterable<Column<num?>>? tracked,
    WorkerPool? workers,
  }) {
    validateChunkSize(chunkSize);
    return readJson(bytes, columns,
        chunkSize: chunkSize, tracked: tracked, workers: workers);
  }

  /// Reads Apache Arrow IPC [bytes], in the file format (Feather v2) or
  /// the stream format, into a frame.
  ///
  /// The columns come from the data's schema: whole numbers up to 32 bits
  /// as [Column.ints] and wider ones as [Column.longs], floating-point
  /// numbers of every width, flags, text and binary (including views),
  /// dates, timestamps as UTC date-times, and times of day and durations
  /// as durations, dictionary-encoded or not. Each field of a struct is a
  /// column of its own, named with dots: `address.city`, and missing
  /// wherever the struct is. Give [columns] to read only
  /// those, by name; each may also widen what is stored, such as whole
  /// numbers into [Column.longs]. Batches compressed with LZ4 or
  /// Zstandard are read too.
  ///
  /// Fixed-point decimals are read only when listed in [columns]: as
  /// [Column.doubles], each rounded to the nearest double, or as
  /// [Column.longs], exactly, refusing any value with a fraction. Lists
  /// and maps are not read yet.
  ///
  /// ```dart
  /// final trips = DataFrame.fromArrow(File('trips.arrow').readAsBytesSync());
  /// ```
  factory DataFrame.fromArrow(
    Uint8List bytes, {
    List<Column<Object?>>? columns,
    int chunkSize = 1024,
    Iterable<Column<num?>>? tracked,
    WorkerPool? workers,
  }) {
    validateChunkSize(chunkSize);
    return readArrow(bytes,
        columns: columns,
        chunkSize: chunkSize,
        tracked: tracked,
        workers: workers);
  }

  /// Reads Apache Parquet [bytes] into a frame.
  ///
  /// The columns come from the file's schema, as for [DataFrame.fromArrow]:
  /// whole numbers, floating-point numbers including half precision,
  /// flags, text, binary, dates, timestamps as UTC date-times, and times
  /// of day and durations as durations; struct fields as columns named
  /// with dots. Give [columns] to read only those, by
  /// name, widening where asked. Pages of both versions are read in every
  /// common encoding, uncompressed or compressed with Snappy, GZIP, LZ4 or
  /// Zstandard. Fixed-point decimals are read when listed in [columns], as
  /// for [DataFrame.fromArrow]. Lists and maps are not read yet.
  ///
  /// ```dart
  /// final trips = DataFrame.fromParquet(File('trips.parquet').readAsBytesSync());
  /// ```
  factory DataFrame.fromParquet(
    Uint8List bytes, {
    List<Column<Object?>>? columns,
    int chunkSize = 1024,
    Iterable<Column<num?>>? tracked,
    WorkerPool? workers,
  }) {
    validateChunkSize(chunkSize);
    return readParquet(bytes,
        columns: columns,
        chunkSize: chunkSize,
        tracked: tracked,
        workers: workers);
  }

  /// Reads a table saved with [VectoredFiles.toVectored].
  ///
  /// The bytes are laid out as Vectored holds a table in memory, so the
  /// frame wraps them in place instead of decoding them: [bytes] must not
  /// change while the frame is in use. Columns that were tracked are
  /// tracked again, with their totals already counted. Set [verify] to
  /// check every block against its checksum first.
  ///
  /// ```dart
  /// final sales = DataFrame.fromVectored(File('sales.vctr').readAsBytesSync());
  /// ```
  factory DataFrame.fromVectored(
    Uint8List bytes, {
    bool verify = false,
    WorkerPool? workers,
  }) =>
      readVctr(bytes, verify: verify, workers: workers);

  /// The typed columns of this frame.
  Schema get schema => _schema;

  /// The number of rows that have not been deleted.
  int get length {
    // a window applies once added rows are flushed into a chunk
    if (_window != null) flushPending();
    return physicalLength - _deletedCounter;
  }

  /// The number of stored rows, including rows marked for deletion.
  int get physicalLength => _storedRows + _pendingLength;

  /// The number of stored chunks, including a pending append buffer.
  int get physicalChunkCount => _chunks.length + (_pendingLength == 0 ? 0 : 1);

  // reading

  /// Returns the values of [column] over the live rows.
  DataFrameColumn<T> column<T>(Column<T> column) {
    _schema.indexOf(column);
    return DataFrameColumn._(this, column);
  }

  /// Returns the value of [column] in live row [row].
  T get<T>(Column<T> column, int row) {
    _schema.indexOf(column);
    flushPending();
    final location = locationAt(row);
    return _chunks[location.chunk].columns[column.name]!.valueAt(location.row)
        as T;
  }

  /// Returns live row [index] as a map from column name to value.
  Map<String, Object?> rowAt(int index) {
    flushPending();
    final location = locationAt(index);
    final chunk = _chunks[location.chunk];
    return Map.unmodifiable({
      for (final column in _schema)
        column.name: chunk.columns[column.name]!.valueAt(location.row),
    });
  }

  /// Returns the values of [source], a column or an expression such as
  /// `price * qty`, over the live rows.
  ///
  /// ```dart
  /// frame.values(price * qty); // [10.0, 4.0, 30.0]
  /// ```
  List<T> values<T>(Expr<T> source) {
    source.validate(_schema);
    flushPending();
    final out = <T>[];
    for (final chunk in _chunks) {
      final series = source.series(chunk);
      final deleted = _deleted[chunk.id];
      for (var row = 0; row < series.length; row++) {
        if (deleted != null && deleted[row]) continue;
        out.add(series.valueAt(row) as T);
      }
    }
    return out;
  }

  /// Returns [column]'s live values as one contiguous typed series.
  Series<Object?> toSeries(Column<Object?> column) {
    _schema.indexOf(column);
    flushPending();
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
    _writable();
    final row = _rowBuilder ??= RowBuilder.internal(this);
    final generation = ++row.generation;
    final rules = _rules;
    final captured = row.captured = rules == null ? null : {};
    fill(row);
    for (var i = 0; i < _builders.length; i++) {
      if (row.stamps[i] == generation) continue;
      final column = _builders[i].column;
      if (!column.isNullable) {
        throw ArgumentError('Missing value for column $column');
      }
      _builders[i].stageNull();
    }
    // columns left unset are missing: absent from [captured]
    if (rules != null) rules.checkNew(captured!);
    for (final builder in _builders) {
      builder.commit();
    }
    if (rules != null) rules.added(captured!);
    _hub?.rowsAdded(physicalLength - _deletedCounter, 1);
    _history?.record(AddedRows(_droppedRows + physicalLength, 1));
    _pendingLength++;
    if (_pendingLength >= _chunkSize) {
      flushPending();
    } else {
      _settle();
    }
  }

  /// Changes the value of [column] in live row [row] to [value].
  ///
  /// The value is checked like one being added, and everything kept
  /// current follows the edit: totals, sorted indexes and live groups.
  /// Tables linked to the same rows by [concat] keep their own values, and
  /// a [DataFrameView] of this table sees the new value.
  ///
  /// ```dart
  /// people.set(age, 0, 37);
  /// ```
  void set<T>(Column<T> column, int row, T value) =>
      edit(row, {_schema.indexOf(column): value});

  /// Changes several cells of live row [row] at once: only the columns
  /// [fill] sets change. Every value is checked before any changes, so a
  /// bad value leaves the row as it was.
  ///
  /// ```dart
  /// people.update(0, (row) => row
  ///   ..set(age, 37)
  ///   ..set(name, 'ada lovelace'));
  /// ```
  void update(int row, void Function(RowBuilder row) fill) {
    final edits = <int, Object?>{};
    fill(RowBuilder.internal(this)..edits = edits);
    edit(row, edits);
  }

  /// Watches this table's changes, delivered on [FrameWatch.changes].
  ///
  /// Both choices are yours, as both have costs. [detail] says how much
  /// each change reports: which columns and how many rows, or also each
  /// step at its row position. [delivery] says how often: each change,
  /// each turn of the event loop, at most once per interval, or only when
  /// you flush.
  ///
  /// ```dart
  /// final watch = frame.watch(
  ///     detail: ChangeDetail.rows, delivery: Delivery.eachTurn);
  /// watch.changes.listen((change) => print(change.steps));
  /// ```
  ///
  /// Changes are rows added, removed (by deletes or a window) and edited,
  /// and columns added and removed. [compact] changes no live row, so it
  /// reports nothing. A table with a window applies it to the rows added
  /// before each delivery, so a delivered change includes the rows that
  /// left.
  FrameWatch watch(
          {required ChangeDetail detail, required Delivery delivery}) =>
      (_hub ??= ChangeHub(() {
        if (_window != null) flushPending();
      }))
          .watch(detail, delivery);

  /// Marks live row [index] as deleted.
  ///
  /// Row data stays in its chunk until [compact] is called.
  void deleteRow(int index) {
    _writable();
    flushPending();
    final location = locationAt(index);
    final prefix = _livePrefix!; // built by locationAt
    _deleteStored(_chunks[location.chunk], location.row);
    // one live row fewer from the next chunk on: adjust the counts in
    // place rather than counting every chunk again on the next lookup;
    // already done when a watch wants row positions
    if (_livePrefix == null && prefix.length == _chunks.length + 1) {
      for (var i = location.chunk + 1; i < prefix.length; i++) {
        prefix[i]--;
      }
      _livePrefix = prefix;
    }
    _settle();
  }

  /// Keeps only the newest [rows] rows from now on: each time rows are
  /// added, the oldest leave, as with [deleteRow], so totals, quantiles,
  /// sorted indexes and live groups always describe the latest [rows].
  /// Memory stays in proportion to [rows], as chunks whose rows have all
  /// left are let go.
  ///
  /// ```dart
  /// readings.keepLast(10000); // a live view of the latest ten thousand
  /// ```
  ///
  /// Replaces any earlier window; [keepAll] removes it. Rows added one at
  /// a time join the window when the table next counts them: on any read.
  void keepLast(int rows) {
    _writable();
    RangeError.checkNotNegative(rows, 'rows');
    _window = _LastRows(rows);
    flushPending();
    _enforceWindow(null);
    _settle();
  }

  /// Keeps only rows whose [by] time lies within [span] of the latest
  /// time seen: each time rows are added, those that have fallen out
  /// leave, as with [deleteRow], so everything kept current describes the
  /// last [span] alone.
  ///
  /// ```dart
  /// telemetry.keepWithin(const Duration(minutes: 5), by: time);
  /// ```
  ///
  /// Rows are expected to arrive in roughly time order. A row arriving
  /// already older than the window never joins it; one arriving a little
  /// late leaves once the rows before it have left. Replaces any earlier
  /// window; [keepAll] removes it.
  void keepWithin(Duration span, {required Column<DateTime> by}) {
    _writable();
    if (span.isNegative) {
      throw ArgumentError.value(span, 'span', 'Must not be negative');
    }
    _schema.indexOf(by);
    if (by.kind != ColumnKind.dateTimes) {
      throw ArgumentError.value(by, 'by', 'Must be a date-time column');
    }
    _window = _Within(span, by);
    _newestMicros = null;
    flushPending();
    for (final chunk in _chunks) {
      _noteNewest(chunk, by);
    }
    _enforceWindow(null);
    _settle();
  }

  /// Stops dropping rows for [keepLast] or [keepWithin]; rows already
  /// gone stay gone.
  void keepAll() {
    _window = null;
    _newestMicros = null;
  }

  /// Applies the window after rows arrive, [fresh] being the chunk just
  /// added, if any: the oldest rows leave, then chunks with no rows left
  /// are let go.
  ///
  /// Undo keeps the chunks, so redo can put their rows back: they are let
  /// go of when rows next arrive.
  void _enforceWindow(FrameSegment? fresh, {bool letGo = true}) {
    if (_window == null) return;
    _windowing = true;
    try {
      _applyWindow(fresh);
    } finally {
      _windowing = false;
    }
    if (letGo) _dropDeadFront();
  }

  void _applyWindow(FrameSegment? fresh) {
    switch (_window) {
      case null:
        return;
      case _LastRows(:final rows):
        var excess = physicalLength - _deletedCounter - rows;
        for (var c = 0; excess > 0 && c < _chunks.length; c++) {
          final chunk = _chunks[c];
          for (var row = 0; excess > 0 && row < chunk.length; row++) {
            if (_deleted[chunk.id]?[row] ?? false) continue;
            _deleteStored(chunk, row);
            excess--;
          }
        }
      case _Within(:final span, :final by):
        if (fresh != null) _noteNewest(fresh, by);
        final newest = _newestMicros;
        if (newest == null) break;
        final cutoff = newest - span.inMicroseconds;
        // from the oldest, until a row still in the window
        front:
        for (final chunk in _chunks) {
          final times = by.series(chunk) as LongSeries;
          final data = times.tensor.buffer;
          final offset = times.tensor.offset;
          for (var row = 0; row < chunk.length; row++) {
            if (_deleted[chunk.id]?[row] ?? false) continue;
            if (data[offset + row] >= cutoff) break front;
            _deleteStored(chunk, row);
          }
        }
        // rows that arrived already too old
        if (fresh != null && _chunks.contains(fresh)) {
          final times = by.series(fresh) as LongSeries;
          final data = times.tensor.buffer;
          final offset = times.tensor.offset;
          for (var row = 0; row < fresh.length; row++) {
            if (_deleted[fresh.id]?[row] ?? false) continue;
            if (data[offset + row] < cutoff) _deleteStored(fresh, row);
          }
        }
    }
  }

  /// Raises the latest time seen to the latest in [chunk]'s [by] column.
  void _noteNewest(FrameSegment chunk, Column<DateTime> by) {
    final times = by.series(chunk) as LongSeries;
    final data = times.tensor.buffer;
    final offset = times.tensor.offset;
    var newest = _newestMicros;
    for (var row = 0; row < chunk.length; row++) {
      final time = data[offset + row];
      if (newest == null || time > newest) newest = time;
    }
    _newestMicros = newest;
  }

  /// Lets go of the leading chunks whose rows have all been deleted, so a
  /// window's memory stays in proportion to the rows it keeps.
  void _dropDeadFront() {
    var dead = 0;
    while (dead < _chunks.length) {
      final chunk = _chunks[dead];
      final deleted = _deleted[chunk.id];
      if (deleted == null || deleted.count != chunk.length) break;
      dead++;
    }
    if (dead == 0) return;
    final gone = _chunks.sublist(0, dead);
    _chunks.removeRange(0, dead);
    for (final chunk in gone) {
      _storedRows -= chunk.length;
      _droppedRows += chunk.length;
      _deletedCounter -= chunk.length;
      _deleted.remove(chunk.id);
      _vctrOrigin?.chunks.remove(chunk.id);
    }
    _livePrefix = null;
    _segmentsById = null;
    _positionsById = null;
    for (final index in _indexes) {
      index.onChunksDropped();
    }
    for (final live in _liveGroups) {
      live.onChunksDropped(gone);
    }
    for (final ranges in _rangeTotals) {
      ranges.onChunksDropped();
    }
    for (final tracking in _tracking.values) {
      tracking.chunksDropped(gone);
    }
  }

  /// Marks every live row matching [where] as deleted, in one pass, and
  /// returns how many there were. Totals, indexes and live groups stay
  /// exact, as with [deleteRow].
  ///
  /// ```dart
  /// observations.deleteWhere(seen.lt(cutoff)); // a sliding window
  /// ```
  int deleteWhere(Condition where) {
    _writable();
    flushPending();
    final condition = _prepare(where);
    final selections = this.selections(condition);
    var count = 0;
    for (var i = 0; i < _chunks.length; i++) {
      final chunk = _chunks[i];
      final selected = selections[i];
      final deleted = _deleted[chunk.id];
      for (final row in selected.toIndices()) {
        if (deleted != null && deleted[row]) continue;
        _deleteStored(chunk, row);
        count++;
      }
    }
    _settle();
    return count;
  }

  /// The number of rows deleted but still stored, until [compact] drops
  /// them.
  int get deletedCount => _deletedCounter;

  /// The share of stored rows that are deleted, from 0 to 1: a guide to
  /// when [compact] is worth its cost.
  double get deadRatio =>
      physicalLength == 0 ? 0 : _deletedCounter / physicalLength;

  /// Marks stored [row] of [chunk] deleted and takes it out of everything
  /// kept current.
  void _deleteStored(FrameSegment chunk, int row) {
    _writable();
    if (!_windowing) _history?.record(DeletedRow(chunk.id, row));
    _rules?.removed(chunk, row);
    for (final spatial in _spatial) {
      spatial.onRowLeaving(chunk, row);
    }
    final hub = _hub;
    if (hub != null && hub.wantsRows) {
      // the row's live position: live rows before its chunk, then live
      // rows before it in the chunk; the counts shift in place after
      final at = chunkPosition(chunk.id);
      final prefix = _livePrefix ?? _buildLivePrefix();
      final before = _deleted[chunk.id]?.countBelow(row) ?? 0;
      hub.rowRemoved(prefix[at] + row - before,
          hub.wantsValues ? _valuesAt(chunk, row) : null);
      (_deleted[chunk.id] ??= Bitset(chunk.length)).set(row);
      for (var i = at + 1; i < prefix.length; i++) {
        prefix[i]--;
      }
      _livePrefix = prefix;
    } else {
      hub?.rowRemoved(-1);
      (_deleted[chunk.id] ??= Bitset(chunk.length)).set(row);
      _livePrefix = null;
    }
    _deletedCounter++;
    for (final live in _liveGroups) {
      live.onRowDeleted(chunk, row);
    }
    for (final ranges in _rangeTotals) {
      ranges.onChunkChanged(chunk);
    }
    for (final MapEntry(key: source, value: tracking) in _tracking.entries) {
      if (!tracking.anyWarm) continue;
      final value = source.valueAt(chunk, row);
      if (value != null) tracking.removeValue(value, chunk, this, source);
    }
  }

  /// The values of stored [row] of [chunk], by column.
  RowValues _valuesAt(FrameSegment chunk, int row) =>
      {for (final column in _schema) column: column.valueAt(chunk, row)};

  /// Puts deleted stored [row] of [chunk] back, and back into everything
  /// kept current: the reverse of [_deleteStored].
  void _restoreStored(FrameSegment chunk, int row) {
    _writable();
    _history?.record(RestoredRow(chunk.id, row));
    _rules?.restored(chunk, row);
    final deleted = _deleted[chunk.id]!;
    deleted.clear(row);
    for (final spatial in _spatial) {
      spatial.onRowArrived(chunk, row);
    }
    if (deleted.count == 0) _deleted.remove(chunk.id);
    final hub = _hub;
    if (hub != null && hub.wantsRows) {
      final at = chunkPosition(chunk.id);
      final prefix = _livePrefix ?? _buildLivePrefix();
      hub.rowsAdded(prefix[at] + row - deleted.countBelow(row), 1);
      for (var i = at + 1; i < prefix.length; i++) {
        prefix[i]++;
      }
      _livePrefix = prefix;
    } else {
      hub?.rowsAdded(-1, 1);
      _livePrefix = null;
    }
    _deletedCounter--;
    for (final index in _indexes) {
      index.beforeEdit(chunk, row);
      index.afterEdit(chunk, row);
    }
    for (final live in _liveGroups) {
      live.onRowAdded(chunk, row);
    }
    for (final ranges in _rangeTotals) {
      ranges.onChunkChanged(chunk);
    }
    for (final MapEntry(key: source, value: tracking) in _tracking.entries) {
      if (!tracking.anyWarm) continue;
      final value = source.valueAt(chunk, row);
      if (value == null) continue;
      tracking.replaceValue(null, value, chunk, this, source);
    }
  }

  /// Ends one call's changes: watches get them, and the history makes
  /// them one step.
  void _settle() {
    _hub?.settle();
    _history?.endStep();
  }

  /// Keeps the latest [limit] steps for [FrameHistory.undo] and
  /// [FrameHistory.redo]: each call that adds, deletes or edits rows is
  /// one step.
  ///
  /// ```dart
  /// final history = frame.history(limit: 100);
  /// frame.deleteRow(0);
  /// history.undo(); // the row is back
  /// ```
  ///
  /// Keeping steps costs memory in proportion to what they changed: a
  /// deleted row costs a few numbers, and an edit its old values. Rows a
  /// window lets go of are not steps. [compact] moves every row, so it
  /// clears the history. One history at a time; close it to open another.
  FrameHistory history({required int limit}) {
    _writable();
    if (_history != null) {
      throw StateError('This table already keeps a history; close it first');
    }
    final log = HistoryLog(limit, () {
      flushPending();
      _settle();
    }, _undoStep, _settle, () => _history = null);
    return (_history = log).history;
  }

  /// Puts back what [step] did, newest first.
  void _undoStep(List<HistoryOp> step) {
    _replaying = true;
    try {
      _replayStep(step);
    } finally {
      _replaying = false;
    }
  }

  void _replayStep(List<HistoryOp> step) {
    Int64List? starts; // where each chunk's rows start, by row number
    for (var i = step.length - 1; i >= 0; i--) {
      switch (step[i]) {
        case AddedRows(:final first, :final count):
          starts ??= _rowStarts();
          for (var number = first + count - 1; number >= first; number--) {
            final (chunk, row) = _rowNumbered(number, starts) ?? (null, 0);
            if (chunk == null) continue;
            if (_deleted[chunk.id]?[row] ?? false) continue;
            _deleteStored(chunk, row);
          }
        case DeletedRow(:final segment, :final row):
          final chunk = _segmentOrNull(segment);
          if (chunk != null && (_deleted[chunk.id]?[row] ?? false)) {
            _restoreStored(chunk, row);
          }
        case RestoredRow(:final segment, :final row):
          final chunk = _segmentOrNull(segment);
          if (chunk != null && !(_deleted[chunk.id]?[row] ?? false)) {
            _deleteStored(chunk, row);
          }
        case EditedRow(:final segment, :final row, :final before):
          final chunk = _segmentOrNull(segment);
          if (chunk == null || (_deleted[chunk.id]?[row] ?? false)) continue;
          final values = <int, Object?>{
            for (final MapEntry(key: column, :value) in before.entries)
              if (_schema.columns.contains(column))
                _schema.indexOf(column): value,
          };
          if (values.isNotEmpty) editStored(chunk, row, null, values);
      }
    }
    _enforceWindow(null, letGo: false);
  }

  /// The row number each chunk starts at, then the number after the last.
  Int64List _rowStarts() {
    final starts = Int64List(_chunks.length + 1);
    starts[0] = _droppedRows;
    for (var i = 0; i < _chunks.length; i++) {
      starts[i + 1] = starts[i] + _chunks[i].length;
    }
    return starts;
  }

  /// The chunk and row of row [number], or null if it was let go of.
  (FrameSegment, int)? _rowNumbered(int number, Int64List starts) {
    if (number < starts[0] || number >= starts[starts.length - 1]) return null;
    var low = 0;
    var high = starts.length - 1;
    while (high - low > 1) {
      final middle = (low + high) >> 1;
      if (starts[middle] <= number) {
        low = middle;
      } else {
        high = middle;
      }
    }
    return (_chunks[low], number - starts[low]);
  }

  /// The chunk with segment [id], or null when this table no longer has it.
  FrameSegment? _segmentOrNull(int id) =>
      (_segmentsById ??= {for (final chunk in _chunks) chunk.id: chunk})[id];

  /// Adds [column] to every row, filled with [fill].
  ///
  /// A numeric column keeps running totals unless [track] is false.
  /// Returns the handle so it can be used straight away.
  Column<T> addColumn<T>(Column<T> column, T fill, {bool track = true}) {
    flushPending();
    return _addColumn(
        column, (segment) => List<Object?>.filled(segment.length, fill), track);
  }

  /// Adds [column] holding the current values of [source], such as
  /// `price * qty`, stored like any other column.
  ///
  /// The values are computed once, now; rows added later set [column]
  /// like any other column. To keep a result that always follows its
  /// inputs, use the expression itself instead: it works anywhere a column
  /// does.
  ///
  /// ```dart
  /// final revenue = frame.addColumnFrom(Column.doubles('revenue'), price * qty);
  /// ```
  Column<T> addColumnFrom<T>(Column<T> column, Expr<T> source,
      {bool track = true}) {
    source.validate(_schema);
    final fits = switch (column.kind) {
      ColumnKind.ints || ColumnKind.longs => isWhole(source.resultKind),
      ColumnKind.floats ||
      ColumnKind.doubles =>
        source.resultKind == ColumnKind.floats ||
            source.resultKind == ColumnKind.doubles,
      ColumnKind.strings ||
      ColumnKind.bools ||
      ColumnKind.bytes ||
      ColumnKind.dateTimes ||
      ColumnKind.dates ||
      ColumnKind.durations =>
        source.resultKind == column.kind,
    };
    if (!fits) {
      throw ArgumentError.value('$source', 'source',
          'Values of kind ${source.resultKind.label} do not fit column $column');
    }
    flushPending();
    return _addColumn(column, (segment) {
      final series = source.series(segment);
      return [
        for (var row = 0; row < series.length; row++) series.valueAt(row)
      ];
    }, track);
  }

  Column<T> _addColumn<T>(Column<T> column,
      List<Object?> Function(FrameSegment segment) valuesOf, bool track) {
    _writable();
    final schema = Schema.internal([..._schema, column]);
    final built = <Series<Object?>>[];
    // build every chunk first, so a value that does not fit changes nothing
    for (final segment in _chunks) {
      final builder = ColumnBuilder.of(column, segment.length);
      builder.load(valuesOf(segment), 0, segment.length);
      built.add(builder.build());
    }
    for (var i = 0; i < _chunks.length; i++) {
      final segment = _chunks[i];
      final series = built[i];
      // new chunk map; other frames may share the old one
      _chunks[i] = FrameSegment(
        SeriesChunk({...segment.columns, column.name: series}),
        segment.id,
      );
    }
    _schema = schema;
    _builders = [..._builders, ColumnBuilder.of(column, _chunkSize)];
    _rowBuilder = null;
    _segmentsById = null;
    _positionsById = null;
    if (column.kind.isNumeric && _aggregateCaching && track) {
      trackDefaults(column);
    }
    _hub?.columnAdded(column);
    _settle();
    return column;
  }

  /// Removes [column] from every row.
  void removeColumn(Column<Object?> column) {
    _writable();
    final index = _schema.indexOf(column);
    flushPending();
    _schema = Schema.internal([..._schema]..removeAt(index));
    for (var i = 0; i < _chunks.length; i++) {
      final segment = _chunks[i];
      _chunks[i] = FrameSegment(
        SeriesChunk({...segment.columns}..remove(column.name)),
        segment.id,
      );
    }
    _builders = [..._builders]..removeAt(index);
    _rowBuilder = null;
    _segmentsById = null;
    _positionsById = null;
    _tracking.removeWhere((source, _) => source.uses(column.name));
    _indexes.removeWhere((index) => index.source.uses(column.name));
    _liveGroups.removeWhere((live) => live.uses(column.name));
    _rangeTotals.removeWhere((ranges) => ranges.uses(column.name));
    _rules?.columnRemoved(column.name);
    _spatial.removeWhere((index) => index.uses(column.name));
    _hub?.columnRemoved(column);
    _settle();
  }

  // tracking

  /// Keeps [target] current on every edit, so reading it is instant.
  ///
  /// - An [Agg] tracks what it is computed from. Each part is kept at its
  ///   own cost: a [CommGroup] such as a sum updates in constant time, and
  ///   any other monoid refolds only the chunk a delete touches. Parts
  ///   already tracked are shared, and formulas such as
  ///   `revenue.sum() / qty.sum()` track every agg inside them.
  /// - A numeric column or expression tracks its default totals, the ones
  ///   behind [sum], [mean], [min], [max] and [count].
  ///
  /// Nothing is counted yet: the first read counts the live rows once, and
  /// edits keep the result current from then on. To have results ready
  /// before the first real read, read them once, as in `frame.sum(price)`.
  ///
  /// ```dart
  /// frame.track(price);                    // the built-in totals
  /// frame.track(price * qty);              // totals of an expression
  /// frame.track(price.variance());         // count, sum and sum of squares
  /// frame.track(sumOfSquares.over(price)); // your own monoid
  /// ```
  void track(Trackable target) {
    if (!_aggregateCaching) {
      throw StateError('Frames over shared series cannot track totals');
    }
    final monoids = _monoidsOf(target);
    flushPending();
    for (final (source, monoid) in monoids) {
      final tracking = _tracking[source] ??= ColumnTracking();
      tracking.add(monoid, source.resultKind, this, source);
    }
  }

  /// Stops keeping [target] current; its results are then computed on
  /// demand.
  ///
  /// For an [Agg], stops its parts. Parts are shared, so this stops them
  /// for every agg that uses them. For a column or expression, stops
  /// everything tracked on it.
  void untrack(Trackable target) {
    switch (target) {
      case Expr<Object?>():
        target.validate(_schema);
        _tracking.remove(target);
      case Agg<Object?>():
        for (final (source, monoid) in _monoidsOf(target)) {
          final tracking = _tracking[source];
          if (tracking == null) continue;
          tracking.remove(monoid);
          if (tracking.isEmpty) _tracking.remove(source);
        }
    }
  }

  /// Whether [target] is kept current: every part of an [Agg], or the
  /// default totals of a column or expression.
  bool isTracked(Trackable target) {
    switch (target) {
      case Expr<Object?>():
        target.validate(_schema);
        return _tracking[target]?.hasDefaults(target.resultKind) ?? false;
      case Agg<Object?>():
        return _monoidsOf(target)
            .every((entry) => _tracking[entry.$1]?.contains(entry.$2) ?? false);
    }
  }

  /// Computes [agg] over the live rows.
  ///
  /// Each tracked part answers instantly; only untracked parts scan, and
  /// each distinct part is computed once, however often it appears.
  ///
  /// ```dart
  /// frame.compute(salary.mean());
  /// frame.compute((price * qty).sum() / qty.sum());
  /// ```
  T compute<T>(Agg<T> agg) {
    for (final part in agg.parts) {
      part.source?.validate(_schema);
    }
    flushPending();
    final known = <AggPart, Object?>{};
    return agg.finish([
      for (final part in agg.parts)
        known.putIfAbsent(part, () => _computePart(part)),
    ]);
  }

  Object? _computePart(AggPart part) {
    final source = part.source;
    if (source == null) return length;
    return switch (part.aggregation) {
      final Monoid<Object?, Object?, Object?> monoid =>
        _foldMonoid(source, monoid),
      final Derived<Object?, Object?> derived => derived.compute([
          for (final monoid in derived.parts) _foldMonoid(source, monoid),
        ]),
      final QuantileAggregation quantile => _foldQuantile(source, quantile),
      final other => throw ArgumentError.value(
          other, 'aggregation', 'Build aggregations from Monoid or Derived'),
    };
  }

  /// One monoid's result over [source]: the tracker's answer when one is
  /// current, otherwise a scan of this monoid alone.
  Object? _foldMonoid(
      Expr<Object?> source, Monoid<Object?, Object?, Object?> monoid) {
    final tracking = _aggregateCaching ? _tracking[source] : null;
    final tracker = tracking == null ? null : tracking[monoid];
    if (tracker != null) {
      // the first read counts the rows; later edits keep the result current
      if (!tracker.warm) tracker.warmUp(this, source);
      if (!tracker.broken) return tracker.result(monoid, this, source);
    }
    var state = monoid.identity;
    for (final chunk in _chunks) {
      final part = foldSeries(monoid, source.series(chunk), _deleted[chunk.id]);
      state = monoid.combine(state, part);
    }
    return monoid.result(state);
  }

  /// A quantile of [source]: the tracker's when one is current, else by
  /// selection over the live rows.
  double? _foldQuantile(Expr<Object?> source, QuantileAggregation quantile) {
    final tracker = _aggregateCaching ? (_tracking[source]?[quantile]) : null;
    if (tracker != null) {
      if (!tracker.warm) tracker.warmUp(this, source);
      return tracker.result(quantile, this, source) as double?;
    }
    return scanQuantile(this, source, quantile.fraction);
  }

  /// The (source, aggregation) pairs [target] is kept current by: monoids,
  /// and quantiles.
  List<(Expr<Object?>, Aggregation<Object?, Object?>)> _monoidsOf(
      Trackable target) {
    switch (target) {
      case Expr<Object?>():
        target.validate(_schema);
        if (!target.resultKind.isNumeric) {
          throw ArgumentError.value('$target', 'target',
              'Only numeric columns have default totals; track an Agg');
        }
        return [
          for (final monoid
              in ColumnTracking.numericDefaults(target.resultKind))
            (target, monoid),
        ];
      case Agg<Object?>():
        return [
          for (final part in target.parts)
            if (part.source case final source?)
              for (final monoid in _partsOf(part.aggregation))
                (source..validate(_schema), monoid),
        ];
    }
  }

  /// What an aggregation is tracked as: its monoids, or itself for a
  /// median.
  static List<Aggregation<Object?, Object?>> _partsOf(
          Aggregation<Object?, Object?> aggregation) =>
      switch (aggregation) {
        Monoid<Object?, Object?, Object?>() => [aggregation],
        Derived<Object?, Object?>() => aggregation.parts,
        QuantileAggregation() => [aggregation],
        _ => throw ArgumentError.value(aggregation, 'aggregation',
            'Build aggregations from Monoid or Derived'),
      };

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
    final columns = [for (final key in keys) SortColumn.of(key, rows)];
    final order = sortedOrder(columns, rows.length);
    return parallelSorted(rows, order) ??
        _gatherFrame(rows, order, sameRows: true);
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
    final columns = [for (final key in keys) SortColumn.of(key, rows)];
    // one number key without nulls: heap straight on the raw keys
    if (columns case [final only] when !only.isText && only.nulls == null) {
      return _gatherFrame(rows, topByKeys(only.keys, count), sameRows: false);
    }
    final order = topRows(rows.length, count, (a, b) {
      for (final column in columns) {
        final result = column.compare(a, b);
        if (result != 0) return result;
      }
      return 0;
    });
    return _gatherFrame(rows, order, sameRows: false);
  }

  /// Returns a sorted index over [source], a column or an expression such
  /// as `price * qty`, kept current as rows are added and deleted. Asking
  /// again for the same source returns the same index.
  SortedIndex<T> index<T>(Expr<T> source) {
    source.validate(_schema);
    if (!_aggregateCaching) {
      throw StateError('Frames over shared series cannot keep indexes');
    }
    for (final index in _indexes) {
      if (index.source == source) return index as SortedIndex<T>;
    }
    final index = SortedIndex<T>.internal(this, source);
    _indexes.add(index);
    return index;
  }

  /// Stops maintaining the index over [source].
  void dropIndex(Expr<Object?> source) {
    source.validate(_schema);
    _indexes.removeWhere((index) => index.source == source);
  }

  RowSet _sortRows(List<SortKey> keys) {
    if (keys.isEmpty) throw ArgumentError('Sort by at least one column');
    for (final key in keys) {
      key.source.validate(_schema);
    }
    return RowSet.live(this);
  }

  /// Copies [rows] into a new frame in [order].
  ///
  /// When [sameRows], the result holds exactly this frame's live rows, so
  /// running totals are copied rather than recounted.
  DataFrame _gatherFrame(RowSet rows, Int32List order,
      {required bool sameRows}) {
    final chunks = <FrameSegment>[];
    // source arrays are looked up once per column, not once per chunk
    final gatherers = {
      for (final column in _schema)
        column.name: Gatherer.of(column, [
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
      chunks.add(FrameSegment(
        SeriesChunk({
          for (final column in _schema)
            column.name: gatherers[column.name]!.build(sourceOf, rowOf),
        }),
        newSegmentId(),
      ));
    }
    if (!sameRows) return fromSelectedChunks(chunks);
    return DataFrame._internal(
      _schema,
      _chunkSize,
      chunks,
      {},
      {
        for (final MapEntry(:key, :value) in _tracking.entries)
          key: value.copy(),
      },
      _aggregateCaching,
    ).._workers = _workers;
  }

  // querying

  /// Returns one flag per live row: set where [where] selects the row.
  ///
  /// ```dart
  /// final adults = frame.mask(age.gte(18));
  /// adults.count; // how many rows matched
  /// ```
  Bitset mask(Condition where) {
    final condition = _prepare(where);
    final output = Bitset(length);
    var logicalRow = 0;
    final selections = this.selections(condition);
    for (var i = 0; i < _chunks.length; i++) {
      final chunk = _chunks[i];
      final selected = selections[i];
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
  /// frame.filter(name.contains('lin'));
  /// frame.filter(name.contains(RegExp(r'^a')) | age.gt(60));
  /// ```
  DataFrame filter(Condition where) {
    final condition = _prepare(where);
    final selectedChunks = <FrameSegment>[];
    final selections = this.selections(condition);
    if (activePool != null) {
      final live = [
        for (var i = 0; i < _chunks.length; i++)
          _liveRows(selections[i], _chunks[i]),
      ];
      if (parallelFilter(live) case final frame?) return frame;
    }
    for (var i = 0; i < _chunks.length; i++) {
      _appendSelectedChunk(
        _chunks[i],
        _liveRows(selections[i], _chunks[i]).toIndices(),
        selectedChunks,
      );
    }
    return fromSelectedChunks(selectedChunks);
  }

  /// Returns a lightweight view of the rows selected by [where].
  ///
  /// Nothing is copied: the view points at this frame's rows, which makes it
  /// faster than [filter] when you only need to read or total the results.
  DataFrameView view(Condition where) {
    final condition = _prepare(where);
    final rows = <RowPointer>[];
    final selections = this.selections(condition);
    for (var i = 0; i < _chunks.length; i++) {
      final chunk = _chunks[i];
      for (final row in _liveRows(selections[i], chunk).toIndices()) {
        rows.add(RowPointer(chunk, row));
      }
    }
    return DataFrameView._internal(this, _schema, rows);
  }

  /// [agg] over any range of live rows, kept current as rows are added,
  /// deleted and edited; see [RangeTotals].
  ///
  /// Ranges are answered in about `log(chunks)` steps plus a scan of the
  /// two chunks at their ends, so a dashboard can ask for the total of any
  /// stretch of rows, or one value per chart bar, on every frame. Nothing
  /// is built until the first read.
  ///
  /// ```dart
  /// final peaks = readings.ranges(level.max());
  /// peaks.over(1000, 1999); // the highest level in those rows
  /// peaks.buckets(800);     // one peak per pixel column of a chart
  /// ```
  RangeTotals<T> ranges<T>(Agg<T> agg) {
    for (final part in agg.parts) {
      part.source?.validate(_schema);
    }
    final ranges = RangeTotals<T>.internal(this, agg);
    _rangeTotals.add(ranges);
    return ranges;
  }

  /// Groups rows by the values of the [keys]: columns, or expressions such
  /// as `at.date` for one group per day.
  ///
  /// Read each key from the result with its [Expr.column].
  ///
  /// ```dart
  /// frame.groupBy([city]).agg([Agg.count(), age.mean()]);
  /// frame.groupBy([at.local.date]).agg([amount.sum()]);
  /// ```
  GroupBy groupBy(List<Expr<Object?>> keys) {
    if (keys.isEmpty) {
      throw ArgumentError.value(keys, 'keys', 'Group by at least one column');
    }
    for (final key in keys) {
      key.validate(_schema);
    }
    return GroupBy.internal(this, List.unmodifiable(keys));
  }

  Condition _prepare(Condition condition) {
    flushPending();
    condition.validate(_schema);
    return condition;
  }

  /// Returns the live rows of [chunk] among [selected].
  Bitset _liveRows(Bitset selected, FrameSegment chunk) {
    final deleted = _deleted[chunk.id];
    return deleted == null ? selected : selected.andNot(deleted);
  }

  void _appendSelectedChunk(
    FrameSegment source,
    List<int> selectedRows,
    List<FrameSegment> output,
  ) {
    if (selectedRows.isEmpty) return;
    for (var start = 0; start < selectedRows.length; start += _chunkSize) {
      final end = (start + _chunkSize).clamp(0, selectedRows.length).toInt();
      final indices = selectedRows.sublist(start, end);
      output.add(FrameSegment(
        SeriesChunk({
          for (final column in _schema)
            column.name: _takeSeries(source.columns[column.name]!, indices),
        }),
        newSegmentId(),
      ));
    }
  }

  static Series<Object?> _takeSeries(
          Series<Object?> series, List<int> indices) =>
      switch (series) {
        IntSeries() => series.take(indices),
        FloatSeries() => series.take(indices),
        LongSeries() => series.take(indices),
        DoubleSeries() => series.take(indices),
        StringSeries() => series.take(indices),
        BytesSeries() => series.take(indices),
        BoolSeries() => series.take(indices),
        ObjectSeries() => series.take(indices),
      };

  // aggregates

  /// Returns the sum of numeric [source] over live rows.
  ///
  /// Instant when tracked, otherwise a typed scan. [source] can be a column
  /// or an expression such as `price * qty`.
  num sum(Expr<num?> source) =>
      _value(source, ColumnTracking.numericDefaults(source.resultKind)[1])
          as num;

  /// Returns the number of live rows where [source] holds a value.
  int count(Expr<Object?> source) => _value(source, Monoids.count) as int;

  /// Returns the mean of numeric [source], or `null` when it has no values.
  double? mean(Expr<num?> source) {
    final values = count(source);
    return values == 0 ? null : sum(source) / values;
  }

  /// Returns the median of [source]: its middle value, or the mean of the
  /// two middle values when there is an even number of them; `null` when
  /// empty. Instant when `source.median()` is tracked, otherwise found
  /// without sorting.
  double? median(Expr<num?> source) => quantile(source, 0.5);

  /// Returns the value [fraction] of the way up the sorted values of
  /// [source], from 0 (the smallest) to 1 (the largest), interpolated in
  /// a straight line between the two values it lies between; `null` when
  /// empty. Instant when `source.quantile(fraction)` is tracked, otherwise
  /// found without sorting.
  ///
  /// ```dart
  /// frame.quantile(latency, 0.95); // the 95th percentile
  /// ```
  double? quantile(Expr<num?> source, double fraction) {
    checkFraction(fraction);
    source.validate(_schema);
    flushPending();
    return _foldQuantile(source, QuantileAggregation(fraction));
  }

  /// Returns the smallest live value of [source], or `null` when empty.
  T? min<T extends num?>(Expr<T> source) =>
      _value(source, Monoids.min<num>()) as T?;

  /// Returns the largest live value of [source], or `null` when empty.
  T? max<T extends num?>(Expr<T> source) =>
      _value(source, Monoids.max<num>()) as T?;

  Object? _value(Expr<Object?> source, Monoid<Object?, Object?, Object?> m) {
    source.validate(_schema);
    flushPending();
    return _foldMonoid(source, m);
  }

  // combining and compacting

  /// Combines this table with [other], matching rows whose keys are
  /// equal.
  ///
  /// [on] lists this table's keys: columns, or expressions such as
  /// `at.date`. The other table's keys are the same columns unless
  /// [otherOn] names them. [keep] decides which rows come back:
  ///
  /// - [Keep.everyLeftRow]: every row of this table, with the other
  ///   table's columns added, missing where nothing matched.
  /// - [Keep.onlyMatches]: only rows matched in both tables.
  /// - [Keep.everyKey]: every row of both, side by side where they match.
  ///
  /// A row that matches several rows appears once per match, in the other
  /// table's order, and rows without a key never match. Key columns appear
  /// once. Columns that may now be missing become nullable, so read them
  /// with their `.nullable` handle. When both tables have a column of the
  /// same name, give the other one a new name with [rename], and read it
  /// with `column.named(newName)`.
  ///
  /// ```dart
  /// final withNames = orders.join(customers, on: [customerId]);
  /// withNames.get(customerName.nullable, 0);
  /// ```
  DataFrame join(DataFrame other,
      {required List<Expr<Object?>> on,
      List<Expr<Object?>>? otherOn,
      Keep keep = Keep.everyLeftRow,
      Map<Column<Object?>, String> rename = const {}}) {
    flushPending();
    other.flushPending();
    return joinRows(other, on, otherOn ?? on, keep, rename);
  }

  /// Combines this frame and [other] by linking their chunks.
  ///
  /// Both frames must declare the same columns. Nothing is copied, and later
  /// edits to either frame stay local to it.
  DataFrame concat(DataFrame other) {
    flushPending();
    other.flushPending();
    if (!_schema.sameColumns(other._schema)) {
      throw ArgumentError(
          'Frames must have the same columns: $_schema vs ${other._schema}');
    }
    final (leftChunks, leftDeletes) = _copySegmentsForConcat(this);
    final (rightChunks, rightDeletes) = _copySegmentsForConcat(other);
    // monoids tracked on both sides, joined left then right
    final aggregateCaching = _aggregateCaching && other._aggregateCaching;
    final tracking = <Expr<Object?>, ColumnTracking>{};
    if (aggregateCaching) {
      for (final MapEntry(key: source, value: left) in _tracking.entries) {
        final right = other._tracking[source];
        if (right == null) continue;
        final merged = left.merge(right);
        if (!merged.isEmpty) tracking[source] = merged;
      }
    }
    return DataFrame._internal(
      _schema,
      _chunkSize,
      [...leftChunks, ...rightChunks],
      {...leftDeletes, ...rightDeletes},
      tracking,
      aggregateCaching,
    ).._workers = _workers;
  }

  /// Drops deleted rows and merges small chunks to free memory.
  ///
  /// Chunks without deletes that are at least half full are kept as they
  /// are. Only changed or small chunks are rebuilt, copying their live rows
  /// straight between typed arrays. Values never change, so running totals
  /// carry over untouched. A frozen table is already compact, so this does
  /// nothing.
  void compact() {
    if (_frozen) return;
    _compact(pack: false);
  }

  /// Makes this table read-only for good, so Vectored can keep faster
  /// structures that no edit will ever invalidate.
  ///
  /// Freezing compacts the table and packs its rows into full chunks, all
  /// but the last, closes any [history] and drops any [keepLast] or
  /// [keepWithin] window. After that, everything that would change a row or
  /// a column throws a [StateError]: adds, edits, deletes, new and removed
  /// columns, windows, histories, and files or streams feeding the table.
  /// Reads, queries, indexes, watches and totals all work as before; to
  /// edit, take a [copy].
  ///
  /// What freezing buys: [ranges] answer sums, counts and any [CommGroup],
  /// and built-in mins and maxes, in constant time for any range. The cost
  /// is memory, one entry per row for each such part: 8 bytes for a whole
  /// number total, 16 for a decimal one and 4 for a min or max.
  ///
  /// ```dart
  /// prices.freeze();
  /// final peaks = prices.ranges(price.max());
  /// peaks.over(1000, 900000); // a few comparisons, however long the range
  /// ```
  void freeze() {
    if (_frozen) return;
    _history?.history.close();
    _window = null;
    _newestMicros = null;
    _compact(pack: true);
    _frozen = true;
  }

  /// Whether [freeze] made this table read-only.
  bool get isFrozen => _frozen;

  /// A table with the same rows, columns and totals, free to edit even when
  /// this one is frozen.
  ///
  /// Nothing is copied: both share their rows until either changes, and
  /// edits to either stay local to it. Totals kept by this table are kept
  /// by the copy too, worked out again on first read.
  DataFrame copy() {
    flushPending();
    final (chunks, deletes) = _copySegmentsForConcat(this);
    return DataFrame._internal(
      _schema,
      _chunkSize,
      chunks,
      deletes,
      {
        for (final MapEntry(key: source, value: tracking) in _tracking.entries)
          source: tracking.fresh(),
      },
      _aggregateCaching,
    ).._workers = _workers;
  }

  void _writable() {
    if (_frozen) {
      throw StateError('This table is frozen; edit a copy() instead');
    }
  }

  /// Compacts; with [pack], every chunk is full but the last.
  void _compact({required bool pack}) {
    flushPending();
    final output = <FrameSegment>[];
    final pieces = <_Piece>[];
    var pendingRows = 0;

    void emit() {
      if (pieces.isEmpty) return;
      output.add(FrameSegment(
        SeriesChunk({
          for (final column in _schema) column.name: _gather(column, pieces),
        }),
        newSegmentId(),
      ));
      pieces.clear();
      pendingRows = 0;
    }

    for (final chunk in _chunks) {
      final deleted = _deleted[chunk.id];
      if (deleted == null &&
          (pack
              ? pendingRows == 0 && chunk.length == _chunkSize
              : chunk.length * 2 >= _chunkSize)) {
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
    _deletedCounter = 0;
    _droppedRows = 0;
    _history?.clear();
    _livePrefix = null;
    _segmentsById = null;
    _positionsById = null;
    _layout++;
    for (final tracking in _tracking.values) {
      tracking.chunksChanged();
    }
  }

  /// Copies the [pieces] rows of [column] into one typed series.
  static Series<Object?> _gather(Column<Object?> column, List<_Piece> pieces) =>
      retag(column.kind, _gatherStored(column, pieces));

  static Series<Object?> _gatherStored(
      Column<Object?> column, List<_Piece> pieces) {
    final name = column.name;
    final total = pieces.fold(0, (count, piece) => count + piece.rows.length);
    final nulls = _gatherNulls(name, pieces, total);
    var at = 0;
    switch (storageKind(column.kind)) {
      case ColumnKind.dateTimes || ColumnKind.dates || ColumnKind.durations:
        throw StateError('Not a storage kind');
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
            (packedOf(piece.series(name)), piece.rows),
        ]);
        return StringSeries.fromText(name, text, nulls: nulls);
      case ColumnKind.bytes:
        final packed = TextSeries.gather(name, [
          for (final piece in pieces)
            ((piece.series(name) as BytesSeries).packed, piece.rows),
        ]);
        return BytesSeries.fromPacked(name, packed, nulls: nulls);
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

  static (List<FrameSegment>, Map<int, Bitset>) _copySegmentsForConcat(
      DataFrame frame) {
    final newSegments = <FrameSegment>[];
    final deletes = <int, Bitset>{};
    for (final segment in frame._chunks) {
      final newId = newSegmentId();
      newSegments.add(FrameSegment(segment.data, newId));
      final deleted = frame._deleted[segment.id];
      if (deleted != null) deletes[newId] = deleted.copy();
    }
    return (newSegments, deletes);
  }

  /// Whether [series] is the storage type for [kind].
  static bool _storesKind(Series<Object?> series, ColumnKind kind) =>
      switch (kind) {
        ColumnKind.ints => series is IntSeries && series is! DateSeries,
        ColumnKind.longs => series is LongSeries &&
            series is! DateTimeSeries &&
            series is! DurationSeries,
        ColumnKind.floats => series is FloatSeries,
        ColumnKind.doubles => series is DoubleSeries,
        ColumnKind.strings => series is StringSeries,
        ColumnKind.bools => series is BoolSeries,
        ColumnKind.bytes => series is BytesSeries,
        ColumnKind.dateTimes => series is DateTimeSeries,
        ColumnKind.dates => series is DateSeries,
        ColumnKind.durations => series is DurationSeries,
      };
}

/// Some rows of one chunk, in order; a unit of work for [DataFrame.compact].
final class _Piece {
  final FrameSegment segment;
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
    _frame.flushPending();
    return _ColumnIterator<T>(_frame, _column.name);
  }
}

/// Walks a column chunk by chunk, skipping deleted rows.
final class _ColumnIterator<T> implements Iterator<T> {
  final List<FrameSegment> _chunks;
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

final class SeriesChunk {
  final Map<String, Series<Object?>> columns;

  // every column has the same length; hot loops read it once per row
  final int length;

  SeriesChunk(this.columns) : length = columns.values.first.length;
}

final class FrameSegment {
  // replaced, never changed, when a cell is edited; see [DataFrame.set]
  SeriesChunk data;
  final int id;

  FrameSegment(this.data, this.id);

  Map<String, Series<Object?>> get columns => data.columns;
  int get length => data.length;
}

final class RowPointer {
  final FrameSegment segment;
  final int row;

  const RowPointer(this.segment, this.row);
}

/// A non-copying snapshot of selected [DataFrame] rows.
///
/// Reads and totals go straight to the source frame's storage. The view
/// keeps the schema and rows it was created with.
class DataFrameView extends IterableBase<Map<String, Object?>> {
  final DataFrame _frame;
  final Schema _schema;
  final List<RowPointer> _rows;

  DataFrameView._internal(this._frame, this._schema, List<RowPointer> rows)
      : _rows = List.unmodifiable(rows);

  /// The typed columns of the selected rows.
  Schema get schema => _schema;

  @override
  int get length => _rows.length;

  /// Returns the values of [column] over the selected rows.
  DataFrameViewColumn<T> column<T>(Column<T> column) {
    _schema.indexOf(column);
    return DataFrameViewColumn._(this, column);
  }

  /// Returns the value of [column] in selected row [row].
  T get<T>(Column<T> column, int row) {
    _schema.indexOf(column);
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
    _schema.indexOf(column);
    final whole = sumsWhole(column.kind);
    var wholeTotal = 0;
    // decimals keep the rounding error each addition drops
    var sum = 0.0;
    var error = 0.0;
    var count = 0;
    for (final pointer in _rows) {
      final value = pointer.segment.columns[column.name]!.valueAt(pointer.row);
      if (value == null) continue;
      count++;
      if (whole) {
        wholeTotal += value as int;
        continue;
      }
      final decimal = (value as num).toDouble();
      final total = sum + decimal;
      error += lostAdding(sum, decimal, total);
      sum = total;
    }
    return (whole ? wholeTotal : withError(sum, error), count);
  }

  /// Narrows this view to the rows also selected by [where].
  DataFrameView filter(Condition where) {
    final condition = where..validate(_frame._schema);
    final selected = <FrameSegment, Bitset>{};
    return DataFrameView._internal(_frame, _schema, [
      for (final pointer in _rows)
        if (selected.putIfAbsent(pointer.segment,
            () => condition.evaluate(pointer.segment))[pointer.row])
          pointer,
    ]);
  }

  /// Copies the selected rows into an independent [DataFrame].
  DataFrame materialize() {
    final chunks = <FrameSegment>[];
    FrameSegment? segment;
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
    return _frame.fromSelectedChunks(chunks);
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

/// The table's working parts, shared with the rest of the package and
/// left out of its exports.
extension DataFrameInternals on DataFrame {
  int get chunkSize => _chunkSize;

  /// Throws when the table is frozen.
  void checkWritable() => _writable();
  List<FrameSegment> get chunks => _chunks;
  List<ColumnBuilder> get builders => _builders;
  set builders(List<ColumnBuilder> value) => _builders = value;
  Map<int, Bitset> get deleted => _deleted;
  int get deletedCounter => _deletedCounter;
  set deletedCounter(int value) => _deletedCounter = value;
  Map<Expr<Object?>, ColumnTracking> get tracking => _tracking;
  bool get aggregateCaching => _aggregateCaching;
  List<SortedIndex<Object?>> get indexes => _indexes;
  List<SpatialIndex> get spatialIndexes => _spatial;

  /// The chunk with segment [id], or null when this table no longer has it.
  FrameSegment? segmentOrNull(int id) => _segmentOrNull(id);
  VctrOrigin? get vctrOrigin => _vctrOrigin;
  set vctrOrigin(VctrOrigin? value) => _vctrOrigin = value;
  List<LiveGroupBy> get liveGroups => _liveGroups;
  List<RangeTotals<Object?>> get rangeTotals => _rangeTotals;
  int get layout => _layout;
  set layout(int value) => _layout = value;
  int get storedRows => _storedRows;
  set storedRows(int value) => _storedRows = value;
  Int32List? get livePrefix => _livePrefix;
  set livePrefix(Int32List? value) => _livePrefix = value;
  WorkerPool? get workers => _workers;
  ConstraintRules? get constraintRules => _rules;
  set constraintRules(ConstraintRules? value) => _rules = value;

  /// Whether edits check the rules: not while undo replays a step.
  bool get checksRules => !_replaying;

  /// Forgets every undo step, after the rules changed.
  void historyCleared() => _history?.clear();

  /// Deletes stored [row] of [chunk] as [deleteRow] would, without ending
  /// the change.
  void deleteStored(FrameSegment chunk, int row) => _deleteStored(chunk, row);

  /// Puts deleted stored [row] of [chunk] back, as undo does, without
  /// ending the change.
  void restoreStored(FrameSegment chunk, int row) => _restoreStored(chunk, row);

  /// Ends a change made through the calls above.
  void settleChanges() => _settle();

  /// Runs [body] with edits that skip the rules, for changes a file
  /// already holds.
  void withoutRuleChecks(void Function() body) {
    final before = _replaying;
    _replaying = true;
    try {
      body();
    } finally {
      _replaying = before;
    }
  }

  set workers(WorkerPool? value) => _workers = value;

  void trackDefaults(Expr<Object?> source) {
    final tracking = _tracking[source] ??= ColumnTracking();
    for (final monoid in ColumnTracking.numericDefaults(source.resultKind)) {
      tracking.add(monoid, source.resultKind, this, source);
    }
  }

  /// A new frame of the first [count] picks: its row `i` is row
  /// `rowOf[i]` of this frame's chunk `chunkOf[i]`.
  DataFrame gatherPicked(Int32List chunkOf, Int32List rowOf, int count) {
    // source arrays are looked up once per column, not once per chunk
    final gatherers = {
      for (final column in _schema)
        column.name: Gatherer.of(column, [
          for (final chunk in _chunks) chunk.columns[column.name]!,
        ]),
    };
    final chunks = <FrameSegment>[];
    for (var start = 0; start < count; start += _chunkSize) {
      final end = start + _chunkSize < count ? start + _chunkSize : count;
      final sources = Int32List.sublistView(chunkOf, start, end);
      final rows = Int32List.sublistView(rowOf, start, end);
      chunks.add(FrameSegment(
        SeriesChunk({
          for (final column in _schema)
            column.name: gatherers[column.name]!.build(sources, rows),
        }),
        newSegmentId(),
      ));
    }
    return fromSelectedChunks(chunks);
  }

  /// Where the chunk with segment [id] sits among this frame's chunks.
  int chunkPosition(int id) => (_positionsById ??= {
        for (var i = 0; i < _chunks.length; i++) _chunks[i].id: i,
      })[id]!;

  /// Returns the chunk with segment [id].
  FrameSegment segment(int id) =>
      (_segmentsById ??= {for (final chunk in _chunks) chunk.id: chunk})[id]!;

  /// Wraps already-typed [chunks] in a new frame with this frame's schema.
  /// The new frame tracks the same monoids, counted from its own rows.
  DataFrame fromSelectedChunks(List<FrameSegment> chunks) {
    final tracking = {
      for (final MapEntry(:key, :value) in _tracking.entries)
        key: value.fresh(),
    };
    for (final MapEntry(key: source, value: columnTracking)
        in tracking.entries) {
      for (final chunk in chunks) {
        columnTracking.addChunk(chunk, source, null);
      }
    }
    return DataFrame._internal(_schema, _chunkSize, chunks, {}, tracking, true)
      .._workers = _workers;
  }

  /// Writes column-ordered [values] through the typed builders, chunk by
  /// chunk.
  void load(List<List<Object?>> values) {
    _writable();
    if (_rules != null) throw StateError('Rows loaded here skip the rules');
    final rowCount = values.isEmpty ? 0 : values.first.length;
    for (var start = 0; start < rowCount; start += _chunkSize) {
      final end = (start + _chunkSize).clamp(0, rowCount).toInt();
      for (var i = 0; i < _builders.length; i++) {
        _builders[i].load(values[i], start, end);
      }
      _hub?.rowsAdded(physicalLength - _deletedCounter, end - start);
      _history?.record(AddedRows(_droppedRows + physicalLength, end - start));
      _pendingLength = end - start;
      flushPending();
    }
  }

  void flushPending() {
    if (_pendingLength == 0) return;
    final series = <String, Series<Object?>>{
      for (final builder in _builders) builder.column.name: builder.build(),
    };
    addChunk(series);
    final chunk = _chunks.last;
    for (final MapEntry(key: source, value: tracking) in _tracking.entries) {
      tracking.addChunk(chunk, source, null);
    }
    _pendingLength = 0;
    _enforceWindow(chunk);
    _settle();
  }

  /// Tells any watches that [chunk]'s live rows arrived, at the end; call
  /// after its deletes are set.
  void noteArrived(FrameSegment chunk) {
    _rules?.arrived(chunk, _deleted[chunk.id]);
    _history?.record(
        AddedRows(_droppedRows + physicalLength - chunk.length, chunk.length));
    final hub = _hub;
    if (hub == null) return;
    final live = chunk.length - (_deleted[chunk.id]?.count ?? 0);
    if (live > 0) hub.rowsAdded(physicalLength - _deletedCounter - live, live);
  }

  /// Whether an edit should keep the old values: for the history or for
  /// watches that report them.
  bool get wantsOldValues => _history != null || (_hub?.wantsValues ?? false);

  /// Notes that stored [row] of [chunk], live row [at] when known, had
  /// [columns] edited from the values [before].
  void noteEdited(FrameSegment chunk, int row, int? at,
      Set<Column<Object?>> columns, RowValues? before) {
    _history?.record(EditedRow(chunk.id, row, before!));
    final hub = _hub;
    if (hub == null) return;
    if (at == null && hub.wantsRows) {
      final position = chunkPosition(chunk.id);
      final prefix = _livePrefix ?? _buildLivePrefix();
      at = prefix[position] + row - (_deleted[chunk.id]?.countBelow(row) ?? 0);
    }
    hub.rowEdited(at ?? -1, columns, before);
  }

  /// Ends an edit as one change.
  void settleEdit() => _settle();

  /// Adds the chunks of [batch], a frame of the same columns, as one
  /// change: everything kept current takes each in, the window applies,
  /// then watches and the history see the whole batch at once.
  void appendFrame(DataFrame batch) {
    _writable();
    flushPending();
    _rules?.checkBatch(batch._chunks);
    for (final source in batch._chunks) {
      addChunk({
        for (final column in _schema) column.name: source.columns[column.name]!,
      });
      final chunk = _chunks.last;
      for (final MapEntry(key: source, value: tracking) in _tracking.entries) {
        tracking.addChunk(chunk, source, null);
      }
      noteArrived(chunk);
      _enforceWindow(chunk);
    }
    _settle();
  }

  /// Applies any window after [chunk] arrived and everything kept current
  /// has taken it in.
  void afterChunkArrived(FrameSegment chunk) {
    _enforceWindow(chunk);
    _settle();
  }

  void addChunk(Map<String, Series<Object?>> series) {
    _writable();
    final segment = FrameSegment(SeriesChunk(series), newSegmentId());
    _chunks.add(segment);
    _storedRows += segment.length;
    _livePrefix = null;
    _segmentsById = null;
    _positionsById = null;
    for (final index in _indexes) {
      index.onChunkAdded(segment);
    }
    for (final spatial in _spatial) {
      spatial.onChunkAdded(segment);
    }
    for (final live in _liveGroups) {
      live.onChunkAdded(segment);
    }
    for (final ranges in _rangeTotals) {
      ranges.onChunkAdded(segment);
    }
  }

  /// Finds the chunk and physical row of live row [index].
  ///
  /// Binary-searches the per-chunk live counts, then skips deleted rows
  /// 32 at a time inside the chunk.
  ({int chunk, int row}) locationAt(int index) {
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
}

int newSegmentId() => DataFrame._nextSegmentId++;

/// Returns the sum of a numeric series' stored values; nulls hold zero.
num typedSum(Series<Object?> values) => switch (values) {
      IntSeries() => values.sum(),
      FloatSeries() => values.sum(),
      LongSeries() => values.sum(),
      DoubleSeries() => values.sum(),
      _ => throw StateError('Column ${values.name} is not numeric'),
    };

void validateChunkSize(int chunkSize) {
  if (chunkSize <= 0) {
    throw ArgumentError.value(chunkSize, 'chunkSize', 'Must be positive');
  }
}

/// A table over existing parts, for building results inside the package.
DataFrame buildFrame(
        Schema schema,
        int chunkSize,
        List<FrameSegment> chunks,
        Map<int, Bitset> deleted,
        Map<Expr<Object?>, ColumnTracking> tracking,
        bool aggregateCaching) =>
    DataFrame._internal(
        schema, chunkSize, chunks, deleted, tracking, aggregateCaching);

/// A view of [rows] of [frame], for building results inside the package.
DataFrameView buildView(
        DataFrame frame, Schema schema, List<RowPointer> rows) =>
    DataFrameView._internal(frame, schema, rows);

/// Which rows a table keeps as new ones arrive.
sealed class _Window {}

final class _LastRows extends _Window {
  final int rows;
  _LastRows(this.rows);
}

final class _Within extends _Window {
  final Duration span;
  final Column<DateTime> by;
  _Within(this.span, this.by);
}
