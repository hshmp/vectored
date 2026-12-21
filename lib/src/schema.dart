part of 'data_frame.dart';

/// How a [Column] stores its values.
enum ColumnKind {
  /// 32-bit whole numbers (about ±2.1 billion), packed with SIMD.
  ints('int'),

  /// 64-bit whole numbers, for timestamps and large ids.
  longs('long'),

  /// 32-bit decimals (about 7 significant digits), packed with SIMD.
  floats('float'),

  /// 64-bit decimals with full double precision.
  doubles('double'),

  /// Text, packed as UTF-8.
  strings('String'),

  /// True or false, one bit per row.
  bools('bool'),

  /// Instants in time, stored as 64-bit microseconds since 1970 (UTC).
  dateTimes('DateTime'),

  /// Calendar dates without a time of day, stored as days since 1970.
  dates('Date'),

  /// Lengths of time, stored as 64-bit microseconds.
  durations('Duration'),

  // new kinds go last: .vctr files store a kind by its position here

  /// Raw binary values of any length, such as hashes, ids or files.
  bytes('bytes');

  /// The name shown in a [Schema].
  final String label;

  const ColumnKind(this.label);

  bool get isNumeric =>
      this == ints || this == longs || this == floats || this == doubles;

  /// Whether values are dates, times or durations.
  bool get isTemporal =>
      this == dateTimes || this == dates || this == durations;
}

/// Text and binary kinds share one storage: every row's bytes back to
/// back, with offsets.
extension _PackedKind on ColumnKind {
  bool get isPacked => this == ColumnKind.strings || this == ColumnKind.bytes;
}

/// Whether [series] keeps its rows as packed bytes: text or binary.
bool _isPacked(Series<Object?> series) =>
    series is StringSeries || series is BytesSeries;

/// The packed bytes behind text or binary [series].
TextSeries _packedOf(Series<Object?> series) => switch (series) {
      StringSeries() => series.text,
      BytesSeries() => series.packed,
      _ => throw StateError('${series.name} is not text or bytes'),
    };

/// A typed handle to a column; the compiler checks every value against [T].
///
/// ```dart
/// final age = Column.ints('age');
/// final email = Column.strings('email').nullable; // Column<String?>
/// ```
///
/// Handles compare equal when their name, kind and nullability match.
///
/// A column is also an [Expr], so it filters, aggregates and does
/// arithmetic directly: `age.gt(30)`, `salary.sum()`, `price * qty`.
final class Column<T> extends Expr<T> {
  /// The column name.
  @override
  final String name;

  /// How the column stores its values.
  final ColumnKind kind;

  /// Whether rows may hold no value.
  final bool isNullable;

  const Column._(this.name, this.kind, this.isNullable);

  /// A column of 32-bit whole numbers (about ±2.1 billion).
  static Column<int> ints(String name) =>
      Column._(_checkName(name), ColumnKind.ints, false);

  /// A column of 64-bit whole numbers, for timestamps and large ids.
  static Column<int> longs(String name) =>
      Column._(_checkName(name), ColumnKind.longs, false);

  /// A column of 32-bit decimals (about 7 significant digits).
  static Column<double> floats(String name) =>
      Column._(_checkName(name), ColumnKind.floats, false);

  /// A column of full-precision 64-bit decimals.
  static Column<double> doubles(String name) =>
      Column._(_checkName(name), ColumnKind.doubles, false);

  /// A column of text.
  static Column<String> strings(String name) =>
      Column._(_checkName(name), ColumnKind.strings, false);

  /// A column of true/false flags.
  static Column<bool> bools(String name) =>
      Column._(_checkName(name), ColumnKind.bools, false);

  /// A column of raw binary values, such as hashes, ids or small files.
  ///
  /// Values compare byte by byte: filters, grouping, joins and sorting
  /// work on the exact bytes. Totals and averages do not apply.
  static Column<Uint8List> bytes(String name) =>
      Column._(_checkName(name), ColumnKind.bytes, false);

  /// A column of instants in time, exact to the microsecond.
  ///
  /// Any [DateTime] can be stored, local or UTC: the instant is kept, and
  /// values read back in UTC. Use `.local` on the column to read parts or
  /// format in the device's time zone.
  static Column<DateTime> dateTimes(String name) =>
      Column._(_checkName(name), ColumnKind.dateTimes, false);

  /// A column of calendar dates, such as birthdays or due dates.
  ///
  /// Store a [DateTime] with no time of day, like `DateTime(2024, 3, 10)`;
  /// its date is kept as written. Values read back as UTC midnight. A
  /// value with a time of day is rejected rather than cut short.
  static Column<DateTime> dates(String name) =>
      Column._(_checkName(name), ColumnKind.dates, false);

  /// A column of lengths of time, exact to the microsecond.
  static Column<Duration> durations(String name) =>
      Column._(_checkName(name), ColumnKind.durations, false);

  /// The same column, allowing rows without a value.
  Column<T?> get nullable => Column<T?>._(name, kind, true);

  /// A handle of the same type for a column called [name], such as one
  /// renamed by [DataFrame.join].
  Column<T> named(String name) =>
      Column<T>._(_checkName(name), kind, isNullable);

  /// Pairs this column with its [values] for [DataFrame.of].
  ColumnData<T> of(List<T> values) => ColumnData._(this, values);

  @override
  Column<T> get column => this;

  @override
  ColumnKind get _kind => kind;

  @override
  bool get _nullable => isNullable;

  @override
  Iterable<Column<Object?>> get _columns => [this];

  @override
  Series<Object?> _series(_FrameSegment chunk) => chunk.columns[name]!;

  @override
  Object? _valueAt(_FrameSegment chunk, int row) =>
      chunk.columns[name]!.valueAt(row);

  @override
  bool operator ==(Object other) =>
      other is Column &&
      other.name == name &&
      other.kind == kind &&
      other.isNullable == isNullable;

  @override
  int get hashCode => Object.hash(name, kind, isNullable);

  @override
  String toString() => '$name: ${kind.label}${isNullable ? '?' : ''}';

  static String _checkName(String name) {
    if (name.isEmpty) throw ArgumentError('Column names must not be empty');
    return name;
  }
}

/// A [Column] paired with its values, used to build a [DataFrame].
final class ColumnData<T> {
  final Column<T> column;
  final List<T> values;

  ColumnData._(this.column, this.values);
}

/// The ordered, typed columns of a [DataFrame].
///
/// ```dart
/// print(frame.schema); // {age: int, name: String, email: String?}
/// ```
final class Schema extends IterableBase<Column<Object?>> {
  final List<Column<Object?>> _columns;
  final Map<String, int> _indexByName;

  Schema._(List<Column<Object?>> columns)
      : _columns = List.unmodifiable(columns),
        _indexByName = {
          for (var i = 0; i < columns.length; i++) columns[i].name: i,
        } {
    if (columns.isEmpty) {
      throw ArgumentError('A frame needs at least one column');
    }
    if (_indexByName.length != columns.length) {
      throw ArgumentError('Column names must be unique');
    }
  }

  @override
  Iterator<Column<Object?>> get iterator => _columns.iterator;

  @override
  int get length => _columns.length;

  /// The column names in order.
  List<String> get names => [for (final column in _columns) column.name];

  /// Returns the column called [name], or `null` when there is none.
  Column<Object?>? operator [](String name) {
    final index = _indexByName[name];
    return index == null ? null : _columns[index];
  }

  /// Returns the position of [column], checking its type matches.
  int _indexOf(Column<Object?> column) {
    final index = _indexByName[column.name];
    if (index == null) {
      throw ArgumentError.value(column.name, 'column', 'Unknown column');
    }
    final declared = _columns[index];
    if (declared != column) {
      throw ArgumentError.value(
          '$column', 'column', 'This frame declares $declared');
    }
    return index;
  }

  /// Whether [other] holds the same columns, in any order.
  bool _sameColumns(Schema other) =>
      length == other.length && other._columns.every(_columns.contains);

  @override
  String toString() => '{${_columns.join(', ')}}';
}

/// Collects one row for [DataFrame.add].
///
/// Each [set] is checked by the compiler against the column's type.
/// Columns left unset must be nullable; they are stored as `null`.
final class RowBuilder {
  final DataFrame _frame;
  final List<int> _stamps;
  int _generation = 0;

  // set while editing a row: values gathered by column position
  Map<int, Object?>? _edits;

  RowBuilder._(this._frame) : _stamps = List.filled(_frame._schema.length, -1);

  /// Sets this row's value for [column].
  void set<T>(Column<T> column, T value) {
    final index = _frame._schema._indexOf(column);
    if (_edits case final edits?) {
      edits[index] = value;
      return;
    }
    final builder = _frame._builders[index];
    if (value == null) {
      builder.stageNull();
    } else {
      builder.stage(value);
    }
    _stamps[index] = _generation;
  }
}

/// A fixed-capacity typed buffer for one column's pending rows.
///
/// Values are staged at [length] and only kept once [commit] is called, so a
/// row that fails validation leaves no trace.
sealed class _ColumnBuilder {
  final Column<Object?> column;
  final int capacity;
  int length = 0;
  Bitset? _nulls;

  _ColumnBuilder(this.column, this.capacity);

  factory _ColumnBuilder.of(Column<Object?> column, int capacity) =>
      switch (column.kind) {
        ColumnKind.ints => _IntBuilder(column, capacity),
        ColumnKind.longs => _LongBuilder(column, capacity),
        ColumnKind.floats => _FloatBuilder(column, capacity),
        ColumnKind.doubles => _DoubleBuilder(column, capacity),
        ColumnKind.strings => _StringBuilder(column, capacity),
        ColumnKind.bools => _BoolBuilder(column, capacity),
        ColumnKind.bytes => _BytesBuilder(column, capacity),
        ColumnKind.dateTimes => _DateTimeBuilder(column, capacity),
        ColumnKind.dates => _DateBuilder(column, capacity),
        ColumnKind.durations => _DurationBuilder(column, capacity),
      };

  /// Stages [value] for the next row.
  void stage(Object value) {
    _write(value);
    _nulls?.clear(length);
  }

  /// Stages a missing value for the next row.
  void stageNull() {
    if (!column.isNullable) {
      throw ArgumentError.value(
          null, column.name, 'Column ${column.name} does not allow null');
    }
    _writePlaceholder();
    (_nulls ??= Bitset(capacity)).set(length);
  }

  /// Keeps the staged row.
  void commit() => length++;

  /// Stages and commits rows [start] to [end] of [values].
  void load(List<Object?> values, int start, int end) {
    for (var i = start; i < end; i++) {
      final value = values[i];
      if (value == null) {
        stageNull();
      } else {
        stage(value);
      }
      length++;
    }
  }

  /// Returns the committed rows as a series and empties the buffer.
  Series<Object?> build() {
    final series = _build(_takeNulls());
    length = 0;
    return series;
  }

  void _write(Object value);
  void _writePlaceholder();
  Series<Object?> _build(Bitset? nulls);

  Bitset? _takeNulls() {
    final nulls = _nulls;
    _nulls = null;
    if (nulls == null) return null;
    final used = nulls.prefix(length);
    return used.any ? used : null;
  }

  Never _doesNotFit(Object value, String hint) => throw ArgumentError.value(
      value, column.name, 'Does not fit column $column; $hint');
}

class _IntBuilder extends _ColumnBuilder {
  Int32List _data;

  _IntBuilder(super.column, super.capacity) : _data = Int32List(capacity);

  @override
  void _write(Object value) {
    final number = value as int;
    if (number < -0x80000000 || number > 0x7fffffff) {
      _doesNotFit(number, 'use Column.longs for values beyond ±2.1 billion');
    }
    _data[length] = number;
  }

  @override
  void _writePlaceholder() => _data[length] = 0;

  @override
  Series<Object?> _build(Bitset? nulls) {
    final full = length == capacity;
    final data = full ? _data : _data.sublist(0, length);
    if (full) _data = Int32List(capacity);
    return IntSeries(column.name, IntTensor.wrap(data), nulls: nulls);
  }
}

class _LongBuilder extends _ColumnBuilder {
  Int64List _data;

  _LongBuilder(super.column, super.capacity) : _data = Int64List(capacity);

  @override
  void _write(Object value) => _data[length] = value as int;

  @override
  void _writePlaceholder() => _data[length] = 0;

  @override
  Series<Object?> _build(Bitset? nulls) {
    final full = length == capacity;
    final data = full ? _data : _data.sublist(0, length);
    if (full) _data = Int64List(capacity);
    return LongSeries(column.name, LongTensor.wrap(data), nulls: nulls);
  }
}

final class _FloatBuilder extends _ColumnBuilder {
  Float32List _data;

  _FloatBuilder(super.column, super.capacity) : _data = Float32List(capacity);

  @override
  void _write(Object value) => _data[length] = value as double;

  @override
  void _writePlaceholder() => _data[length] = 0;

  @override
  Series<Object?> _build(Bitset? nulls) {
    final full = length == capacity;
    final data = full ? _data : _data.sublist(0, length);
    if (full) _data = Float32List(capacity);
    return FloatSeries(column.name, FloatTensor.wrap(data), nulls: nulls);
  }
}

final class _DoubleBuilder extends _ColumnBuilder {
  Float64List _data;

  _DoubleBuilder(super.column, super.capacity) : _data = Float64List(capacity);

  @override
  void _write(Object value) => _data[length] = value as double;

  @override
  void _writePlaceholder() => _data[length] = 0;

  @override
  Series<Object?> _build(Bitset? nulls) {
    final full = length == capacity;
    final data = full ? _data : _data.sublist(0, length);
    if (full) _data = Float64List(capacity);
    return DoubleSeries(column.name, DoubleTensor.wrap(data), nulls: nulls);
  }
}

final class _StringBuilder extends _ColumnBuilder {
  final List<String> _data;

  _StringBuilder(super.column, super.capacity)
      : _data = List.filled(capacity, '');

  @override
  void _write(Object value) => _data[length] = value as String;

  @override
  void _writePlaceholder() => _data[length] = '';

  @override
  Series<Object?> _build(Bitset? nulls) =>
      StringSeries(column.name, _data.sublist(0, length), nulls: nulls);
}

final class _BytesBuilder extends _ColumnBuilder {
  static final _empty = Uint8List(0);
  final List<Uint8List> _data;

  _BytesBuilder(super.column, super.capacity)
      : _data = List.filled(capacity, _empty);

  // a copy, so changing the caller's list later leaves the row alone
  @override
  void _write(Object value) =>
      _data[length] = Uint8List.fromList(value as Uint8List);

  @override
  void _writePlaceholder() => _data[length] = _empty;

  @override
  Series<Object?> _build(Bitset? nulls) =>
      BytesSeries(column.name, _data.sublist(0, length), nulls: nulls);
}

final class _BoolBuilder extends _ColumnBuilder {
  Bitset _data;

  _BoolBuilder(super.column, super.capacity) : _data = Bitset(capacity);

  @override
  void _write(Object value) => _data[length] = value as bool;

  @override
  void _writePlaceholder() => _data.clear(length);

  @override
  Series<Object?> _build(Bitset? nulls) {
    final values = _data.prefix(length);
    _data = Bitset(capacity);
    return BoolSeries(column.name, values, nulls: nulls);
  }
}

// temporal values are written in their stored form; values that are
// already stored ints pass straight through, as when frames are rebuilt

final class _DateTimeBuilder extends _LongBuilder {
  _DateTimeBuilder(super.column, super.capacity);

  @override
  void _write(Object value) => super._write(
      value is int ? value : (value as DateTime).microsecondsSinceEpoch);

  @override
  Series<Object?> _build(Bitset? nulls) =>
      _retag(column.kind, super._build(nulls));
}

final class _DateBuilder extends _IntBuilder {
  _DateBuilder(super.column, super.capacity);

  @override
  void _write(Object value) {
    if (value is int) return super._write(value);
    final date = value as DateTime;
    if (!DateSeries.isDate(date)) {
      _doesNotFit(date, 'a date has no time of day; use Column.dateTimes');
    }
    super._write(DateSeries.encode(date));
  }

  @override
  Series<Object?> _build(Bitset? nulls) =>
      _retag(column.kind, super._build(nulls));
}

final class _DurationBuilder extends _LongBuilder {
  _DurationBuilder(super.column, super.capacity);

  @override
  void _write(Object value) =>
      super._write(value is int ? value : (value as Duration).inMicroseconds);

  @override
  Series<Object?> _build(Bitset? nulls) =>
      _retag(column.kind, super._build(nulls));
}

/// How values of [kind] are physically stored.
ColumnKind _storageKind(ColumnKind kind) => switch (kind) {
      ColumnKind.dates => ColumnKind.ints,
      ColumnKind.dateTimes || ColumnKind.durations => ColumnKind.longs,
      _ => kind,
    };

/// [series], in its stored form, typed as values of [kind]; shares the
/// stored values.
Series<Object?> _retag(ColumnKind kind, Series<Object?> series) =>
    switch ((kind, series)) {
      (ColumnKind.dateTimes, LongSeries(:final tensor))
          when series is! DateTimeSeries =>
        DateTimeSeries(series.name, tensor, nulls: series.nulls),
      (ColumnKind.durations, LongSeries(:final tensor))
          when series is! DurationSeries =>
        DurationSeries(series.name, tensor, nulls: series.nulls),
      (ColumnKind.dates, IntSeries(:final tensor)) when series is! DateSeries =>
        DateSeries(series.name, tensor, nulls: series.nulls),
      // binary is stored like text; workers build both the same way
      (ColumnKind.bytes, StringSeries(:final text)) =>
        BytesSeries.fromPacked(series.name, text, nulls: series.nulls),
      _ => series,
    };

/// [series] with temporal values seen as their stored ints.
Series<Object?> _untag(Series<Object?> series) => switch (series) {
      DateTimeSeries(:final tensor) ||
      DurationSeries(:final tensor) =>
        LongSeries(series.name, tensor, nulls: series.nulls),
      DateSeries(:final tensor) =>
        IntSeries(series.name, tensor, nulls: series.nulls),
      _ => series,
    };
