// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';
import 'bitset.dart';
import 'double_tensor.dart';
import 'float_tensor.dart';
import 'int_tensor.dart';
import 'long_tensor.dart';
import 'parallel/native.dart' as native;
import 'parallel/pool.dart';
import 'series.dart';
import 'text_series.dart';
import 'expr.dart';
import 'schema.dart';
import 'data_frame.dart';

/// Reading tables from files: what every reader shares.
///
/// Readers write each column's values in their stored form straight into
/// a [ColumnSink], with no per-value objects, then [frameOfSinks] cuts
/// the columns into chunks.

/// One column's values gathered while reading, in stored form: whole
/// numbers, decimals, flags, or text as UTF-8 bytes with offsets. Dates
/// are days since 1970, date-times and durations microseconds.
sealed class ColumnSink {
  final Column<Object?> column;
  int length = 0;

  // one byte per row, 1 where missing; made at the first missing value
  Uint8List? _missing;

  ColumnSink(this.column);

  factory ColumnSink.of(Column<Object?> column) =>
      switch (storageKind(column.kind)) {
        ColumnKind.ints => IntSink(column),
        ColumnKind.longs => LongSink(column),
        ColumnKind.floats => FloatSink(column),
        ColumnKind.doubles => DoubleSink(column),
        ColumnKind.strings || ColumnKind.bytes => TextSink(column),
        ColumnKind.bools => FlagSink(column),
        _ => throw StateError('No storage for ${column.kind}'),
      };

  /// Adds a missing value; throws a [FormatException] when the column
  /// does not allow one.
  void addNull() {
    if (!column.isNullable) {
      throw FormatException(
          'Column ${column.name} does not allow missing values');
    }
    _addPlaceholder();
    var missing = _missing ??= Uint8List(_capacity);
    if (missing.length < _capacity) {
      missing = _missing = _grown(missing, _capacity);
    }
    missing[length - 1] = 1;
  }

  /// Marks row `from + r` missing wherever `above[r]` is 1, as for the
  /// fields of a struct where the struct itself is missing.
  void markMissing(int from, Uint8List above) {
    var missing = _missing;
    for (var r = 0; r < above.length; r++) {
      if (above[r] == 0) continue;
      if (!column.isNullable) {
        throw FormatException(
            'Column ${column.name} does not allow missing values');
      }
      missing ??= _missing = Uint8List(_capacity);
      if (missing.length < _capacity) {
        missing = _missing = _grown(missing, _capacity);
      }
      missing[from + r] = 1;
    }
  }

  int get _capacity;
  void _addPlaceholder();

  /// Makes room for [rows] more rows at once, when a reader knows how many
  /// are coming.
  void reserve(int rows) {}

  /// Adds a copy of [from]'s row [row], as a dictionary lookup does;
  /// [from] holds values this column can take without loss.
  void addCopy(ColumnSink from, int row) {
    final missing = from._missing;
    if (missing != null && row < missing.length && missing[row] != 0) {
      addNull();
      return;
    }
    switch ((this, from)) {
      case (final IntSink to, final IntSink from):
        to.add(from._data[row]);
      case (final LongSink to, final IntSink from):
        to.add(from._data[row]);
      case (final LongSink to, final LongSink from):
        to.add(from._data[row]);
      case (final FloatSink to, final FloatSink from):
        to.add(from._data[row]);
      case (final DoubleSink to, final FloatSink from):
        to.add(from._data[row]);
      case (final DoubleSink to, final DoubleSink from):
        to.add(from._data[row]);
      case (final DoubleSink to, final IntSink from):
        to.add(from._data[row].toDouble());
      case (final FlagSink to, final FlagSink from):
        to.add(from._data[row] != 0);
      case (final TextSink to, final TextSink from):
        to.addBytes(
            from._bytes, row == 0 ? 0 : from._ends[row - 1], from._ends[row]);
      default:
        throw StateError('${from.column.kind} values cannot fill '
            '${column.kind}');
    }
  }

  /// Drops spare capacity worth keeping no longer, before chunks view the
  /// values.
  void trim() {}

  /// Before [count] rows are added in bulk: marks as missing those whose
  /// bit is clear in the validity bitmap starting at `bytes[start]`, as
  /// Arrow stores it. Throws when the column allows none.
  @pragma('vm:unsafe:no-bounds-checks')
  void _markValidity(Uint8List bytes, int start, int count) {
    Uint8List? missing;
    for (var i = 0; i < count; i += 8) {
      final byte = bytes[start + (i >> 3)];
      if (byte == 0xFF) continue; // eight rows present
      for (var b = 0; b < 8 && i + b < count; b++) {
        if (byte & (1 << b) != 0) continue;
        if (missing == null) {
          if (!column.isNullable) {
            throw FormatException(
                'Column ${column.name} does not allow missing values');
          }
          missing = _missing ??= Uint8List(_next(0, length + count));
          if (missing.length < length + count) {
            missing = _missing =
                _grown(missing, _next(missing.length, length + count));
          }
        }
        missing[length + i + b] = 1;
      }
    }
  }

  /// Adds [count] rows whose values are stored as this column stores
  /// them, `bytes[start, …)`, with missing rows marked by the validity
  /// bitmap at [validity], or none when it is negative.
  void copyStored(Uint8List bytes, int start, int count, int validity) {
    if (validity >= 0) _markValidity(bytes, validity, count);
    _copy(bytes, start, count);
  }

  void _copy(Uint8List bytes, int start, int count) =>
      throw StateError('${column.kind} values are not copied in bulk');

  /// Before [count] rows are added in bulk: marks those whose [present]
  /// byte is 0 as missing. Throws when the column allows none.
  void _markPage(Uint8List? present, int count) {
    if (present == null) return;
    var any = false;
    for (var i = 0; i < count; i++) {
      if (present[i] == 0) {
        any = true;
        break;
      }
    }
    if (!any) return;
    if (!column.isNullable) {
      throw FormatException(
          'Column ${column.name} does not allow missing values');
    }
    var missing = _missing ??= Uint8List(_next(0, length + count));
    if (missing.length < length + count) {
      missing =
          _missing = _grown(missing, _next(missing.length, length + count));
    }
    for (var i = 0; i < count; i++) {
      if (present[i] == 0) missing[length + i] = 1;
    }
  }

  /// Rows `[start, end)` as a series, copied.
  Series<Object?> build(int start, int end) {
    final missing = _missing;
    Bitset? nulls;
    if (missing != null) {
      final limit = missing.length < end ? missing.length : end;
      for (var row = start; row < limit; row++) {
        if (missing[row] != 0) (nulls ??= Bitset(end - start)).set(row - start);
      }
    }
    return retag(column.kind, _build(start, end, nulls));
  }

  Series<Object?> _build(int start, int end, Bitset? nulls);

  static int _next(int capacity, int needed) {
    var size = capacity < 64 ? 64 : capacity;
    while (size < needed) {
      size *= 2;
    }
    return size;
  }

  static Uint8List _grown(Uint8List list, int size) =>
      Uint8List(size)..setRange(0, list.length, list);
}

final class IntSink extends ColumnSink {
  Int32List _data = Int32List(0);

  IntSink(super.column);

  @override
  int get _capacity => _data.length;

  /// Adds whole number [value]; throws a [FormatException] beyond the
  /// range of 32 bits.
  @pragma('vm:prefer-inline')
  void add(int value) {
    if (value < -0x80000000 || value > 0x7fffffff) {
      throw FormatException('$value does not fit column ${column.name}; '
          'use Column.longs for values beyond ±2.1 billion');
    }
    if (length == _data.length) _grow();
    _data[length++] = value;
  }

  void _grow() {
    _data = Int32List(ColumnSink._next(_data.length, length + 1))
      ..setRange(0, length, _data);
  }

  @override
  void reserve(int rows) {
    if (length + rows > _data.length) {
      _data = Int32List(length + rows)..setRange(0, length, _data);
    }
  }

  @override
  void _addPlaceholder() {
    if (length == _data.length) _grow();
    _data[length++] = 0;
  }

  /// Adds [count] rows: [values] in order where [present] is not 0, or
  /// all of them when it is `null`.
  @pragma('vm:unsafe:no-bounds-checks')
  void addWholes(Int64List values, Uint8List? present, int count) {
    _markPage(present, count);
    if (length + count > _data.length) {
      _data = Int32List(ColumnSink._next(_data.length, length + count))
        ..setRange(0, length, _data);
    }
    final data = _data;
    var next = 0;
    for (var i = 0; i < count; i++) {
      if (present != null && present[i] == 0) {
        data[length + i] = 0;
        continue;
      }
      final value = values[next++];
      if (value < -0x80000000 || value > 0x7fffffff) {
        length += i;
        add(value); // throws with the message
      }
      data[length + i] = value;
    }
    length += count;
  }

  @override
  Series<Object?> _build(int start, int end, Bitset? nulls) => IntSeries(
      column.name, IntTensor.wrap(Int32List.sublistView(_data, start, end)),
      nulls: nulls);

  @override
  void _copy(Uint8List bytes, int start, int count) {
    if (length + count > _data.length) {
      _data = Int32List(ColumnSink._next(_data.length, length + count))
        ..setRange(0, length, _data);
    }
    final values = (bytes.offsetInBytes + start) % 4 == 0
        ? bytes.buffer.asInt32List(bytes.offsetInBytes + start, count)
        : Int32List.view(Uint8List.fromList(
                Uint8List.sublistView(bytes, start, start + count * 4))
            .buffer);
    _data.setRange(length, length + count, values);
    length += count;
  }

  @override
  void trim() {
    if (_data.length > length + (length >> 3)) _data = _data.sublist(0, length);
  }
}

final class LongSink extends ColumnSink {
  Int64List _data = Int64List(0);

  LongSink(super.column);

  @override
  int get _capacity => _data.length;

  @pragma('vm:prefer-inline')
  void add(int value) {
    if (length == _data.length) _grow();
    _data[length++] = value;
  }

  void _grow([int more = 1]) {
    _data = Int64List(ColumnSink._next(_data.length, length + more))
      ..setRange(0, length, _data);
  }

  @override
  void _addPlaceholder() => add(0);

  @override
  void reserve(int rows) {
    if (length + rows > _data.length) {
      _data = Int64List(length + rows)..setRange(0, length, _data);
    }
  }

  /// Adds [count] rows: [values] in order where [present] is not 0, or
  /// all of them when it is `null`.
  @pragma('vm:unsafe:no-bounds-checks')
  void addWholes(Int64List values, Uint8List? present, int count) {
    _markPage(present, count);
    if (length + count > _data.length) _grow(count);
    final data = _data;
    if (present == null) {
      data.setRange(length, length + count, values);
    } else {
      var next = 0;
      for (var i = 0; i < count; i++) {
        data[length + i] = present[i] == 0 ? 0 : values[next++];
      }
    }
    length += count;
  }

  @override
  Series<Object?> _build(int start, int end, Bitset? nulls) => LongSeries(
      column.name, LongTensor.wrap(Int64List.sublistView(_data, start, end)),
      nulls: nulls);

  @override
  void _copy(Uint8List bytes, int start, int count) {
    if (length + count > _data.length) {
      _data = Int64List(ColumnSink._next(_data.length, length + count))
        ..setRange(0, length, _data);
    }
    final values = (bytes.offsetInBytes + start) % 8 == 0
        ? bytes.buffer.asInt64List(bytes.offsetInBytes + start, count)
        : Int64List.view(Uint8List.fromList(
                Uint8List.sublistView(bytes, start, start + count * 8))
            .buffer);
    _data.setRange(length, length + count, values);
    length += count;
  }

  @override
  void trim() {
    if (_data.length > length + (length >> 3)) _data = _data.sublist(0, length);
  }
}

final class FloatSink extends ColumnSink {
  Float32List _data = Float32List(0);

  FloatSink(super.column);

  @override
  int get _capacity => _data.length;

  @pragma('vm:prefer-inline')
  void add(double value) {
    if (length == _data.length) {
      _data = Float32List(ColumnSink._next(_data.length, length + 1))
        ..setRange(0, length, _data);
    }
    _data[length++] = value;
  }

  @override
  void _addPlaceholder() => add(0);

  @override
  void reserve(int rows) {
    if (length + rows > _data.length) {
      _data = Float32List(length + rows)..setRange(0, length, _data);
    }
  }

  /// Adds [count] rows from [values], as for [LongSink.addWholes].
  @pragma('vm:unsafe:no-bounds-checks')
  void addDecimals(Float64List values, Uint8List? present, int count) {
    _markPage(present, count);
    if (length + count > _data.length) {
      _data = Float32List(ColumnSink._next(_data.length, length + count))
        ..setRange(0, length, _data);
    }
    final data = _data;
    var next = 0;
    for (var i = 0; i < count; i++) {
      data[length + i] =
          present != null && present[i] == 0 ? 0 : values[next++];
    }
    length += count;
  }

  @override
  Series<Object?> _build(int start, int end, Bitset? nulls) => FloatSeries(
      column.name, FloatTensor.wrap(Float32List.sublistView(_data, start, end)),
      nulls: nulls);

  @override
  void _copy(Uint8List bytes, int start, int count) {
    if (length + count > _data.length) {
      _data = Float32List(ColumnSink._next(_data.length, length + count))
        ..setRange(0, length, _data);
    }
    final values = (bytes.offsetInBytes + start) % 4 == 0
        ? bytes.buffer.asFloat32List(bytes.offsetInBytes + start, count)
        : Float32List.view(Uint8List.fromList(
                Uint8List.sublistView(bytes, start, start + count * 4))
            .buffer);
    _data.setRange(length, length + count, values);
    length += count;
  }

  @override
  void trim() {
    if (_data.length > length + (length >> 3)) _data = _data.sublist(0, length);
  }
}

final class DoubleSink extends ColumnSink {
  Float64List _data = Float64List(0);

  DoubleSink(super.column);

  @override
  int get _capacity => _data.length;

  @pragma('vm:prefer-inline')
  void add(double value) {
    if (length == _data.length) {
      _data = Float64List(ColumnSink._next(_data.length, length + 1))
        ..setRange(0, length, _data);
    }
    _data[length++] = value;
  }

  @override
  void _addPlaceholder() => add(0);

  @override
  void reserve(int rows) {
    if (length + rows > _data.length) {
      _data = Float64List(length + rows)..setRange(0, length, _data);
    }
  }

  /// Adds [count] rows from [values], as for [LongSink.addWholes].
  @pragma('vm:unsafe:no-bounds-checks')
  void addDecimals(Float64List values, Uint8List? present, int count) {
    _markPage(present, count);
    if (length + count > _data.length) {
      _data = Float64List(ColumnSink._next(_data.length, length + count))
        ..setRange(0, length, _data);
    }
    final data = _data;
    if (present == null) {
      data.setRange(length, length + count, values);
    } else {
      var next = 0;
      for (var i = 0; i < count; i++) {
        data[length + i] = present[i] == 0 ? 0 : values[next++];
      }
    }
    length += count;
  }

  /// Adds [count] rows of whole numbers as decimals, as for
  /// [LongSink.addWholes].
  @pragma('vm:unsafe:no-bounds-checks')
  void addWholes(Int64List values, Uint8List? present, int count) {
    _markPage(present, count);
    if (length + count > _data.length) {
      _data = Float64List(ColumnSink._next(_data.length, length + count))
        ..setRange(0, length, _data);
    }
    final data = _data;
    var next = 0;
    for (var i = 0; i < count; i++) {
      data[length + i] =
          present != null && present[i] == 0 ? 0 : values[next++].toDouble();
    }
    length += count;
  }

  @override
  Series<Object?> _build(int start, int end, Bitset? nulls) => DoubleSeries(
      column.name,
      DoubleTensor.wrap(Float64List.sublistView(_data, start, end)),
      nulls: nulls);

  @override
  void _copy(Uint8List bytes, int start, int count) {
    if (length + count > _data.length) {
      _data = Float64List(ColumnSink._next(_data.length, length + count))
        ..setRange(0, length, _data);
    }
    final values = (bytes.offsetInBytes + start) % 8 == 0
        ? bytes.buffer.asFloat64List(bytes.offsetInBytes + start, count)
        : Float64List.view(Uint8List.fromList(
                Uint8List.sublistView(bytes, start, start + count * 8))
            .buffer);
    _data.setRange(length, length + count, values);
    length += count;
  }

  @override
  void trim() {
    if (_data.length > length + (length >> 3)) _data = _data.sublist(0, length);
  }
}

final class FlagSink extends ColumnSink {
  Uint8List _data = Uint8List(0);

  FlagSink(super.column);

  @override
  int get _capacity => _data.length;

  @pragma('vm:prefer-inline')
  void add(bool value) {
    if (length == _data.length) {
      _data =
          ColumnSink._grown(_data, ColumnSink._next(_data.length, length + 1));
    }
    _data[length++] = value ? 1 : 0;
  }

  @override
  void _addPlaceholder() => add(false);

  @override
  void reserve(int rows) {
    if (length + rows > _data.length) {
      _data = ColumnSink._grown(_data, length + rows);
    }
  }

  /// Adds [count] rows of Arrow flags: one bit each at `bytes[start]`,
  /// with missing rows marked by the validity bitmap at [validity], or
  /// none when it is negative.
  @pragma('vm:unsafe:no-bounds-checks')
  void copyBits(Uint8List bytes, int start, int count, int validity) {
    if (validity >= 0) _markValidity(bytes, validity, count);
    if (length + count > _data.length) {
      _data = ColumnSink._grown(
          _data, ColumnSink._next(_data.length, length + count));
    }
    final data = _data;
    for (var i = 0; i < count; i++) {
      data[length + i] = (bytes[start + (i >> 3)] >> (i & 7)) & 1;
    }
    length += count;
  }

  /// Adds [count] rows, each true where its value is not 0, as for
  /// [LongSink.addWholes].
  @pragma('vm:unsafe:no-bounds-checks')
  void addWholes(Int64List values, Uint8List? present, int count) {
    _markPage(present, count);
    if (length + count > _data.length) {
      _data = ColumnSink._grown(
          _data, ColumnSink._next(_data.length, length + count));
    }
    final data = _data;
    var next = 0;
    for (var i = 0; i < count; i++) {
      data[length + i] =
          present != null && present[i] == 0 || values[next++] == 0 ? 0 : 1;
    }
    length += count;
  }

  @override
  Series<Object?> _build(int start, int end, Bitset? nulls) {
    final values = Bitset(end - start);
    for (var row = start; row < end; row++) {
      if (_data[row] != 0) values.set(row - start);
    }
    return BoolSeries(column.name, values, nulls: nulls);
  }
}

final class TextSink extends ColumnSink {
  Uint8List _bytes = Uint8List(0);
  int _used = 0;
  // where each row's text ends; row r spans [_ends[r - 1], _ends[r])
  Int32List _ends = Int32List(0);

  TextSink(super.column);

  @override
  int get _capacity => _ends.length;

  @override
  void reserve(int rows) {
    if (length + rows > _ends.length) {
      _ends = Int32List(length + rows)..setRange(0, length, _ends);
    }
  }

  void _room(int bytes) {
    if (length == _ends.length) {
      _ends = Int32List(ColumnSink._next(_ends.length, length + 1))
        ..setRange(0, length, _ends);
    }
    if (_used + bytes > _bytes.length) {
      _bytes = ColumnSink._grown(
          _bytes, ColumnSink._next(_bytes.length, _used + bytes));
    }
  }

  /// Adds the UTF-8 text in `source[start, end)`.
  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void addBytes(Uint8List source, int start, int end) {
    final width = end - start;
    if (length == _ends.length || _used + width > _bytes.length) _room(width);
    final bytes = _bytes;
    var used = _used;
    if (width <= 32) {
      // short texts copy faster by hand than through setRange
      for (var i = start; i < end; i++) {
        bytes[used++] = source[i];
      }
    } else {
      bytes.setRange(used, used + width, source, start);
      used += width;
    }
    _used = used;
    _ends[length++] = used;
  }

  /// Adds [count] rows: `source[starts[k], ends[k])` for the k-th present
  /// row, as for [LongSink.addWholes].
  @pragma('vm:unsafe:no-bounds-checks')
  void addRanges(Uint8List source, Int32List starts, Int32List ends,
      Uint8List? present, int count) {
    _markPage(present, count);
    var values = count;
    if (present != null) {
      values = 0;
      for (var i = 0; i < count; i++) {
        values += present[i];
      }
    }
    var bytes = 0;
    for (var k = 0; k < values; k++) {
      bytes += ends[k] - starts[k];
    }
    if (length + count > _ends.length) {
      _ends = Int32List(ColumnSink._next(_ends.length, length + count))
        ..setRange(0, length, _ends);
    }
    if (_used + bytes > _bytes.length) {
      _bytes = ColumnSink._grown(
          _bytes, ColumnSink._next(_bytes.length, _used + bytes));
    }
    final out = _bytes;
    final ends_ = _ends;
    var used = _used;
    var next = 0;
    for (var i = 0; i < count; i++) {
      if (present == null || present[i] != 0) {
        final from = starts[next];
        final to = ends[next++];
        if (to - from <= 32) {
          for (var b = from; b < to; b++) {
            out[used++] = source[b];
          }
        } else {
          out.setRange(used, used + to - from, source, from);
          used += to - from;
        }
      }
      ends_[length + i] = used;
    }
    _used = used;
    length += count;
  }

  /// Adds [count] rows of Arrow text: their 32-bit offsets at
  /// `bytes[offsetsAt]`, into the bytes at `bytes[dataAt]`, with missing
  /// rows marked by the validity bitmap at [validity], or none when it is
  /// negative.
  @pragma('vm:unsafe:no-bounds-checks')
  void copyText(Uint8List bytes, int offsetsAt, int dataAt, int dataLength,
      int count, int validity) {
    if (validity >= 0) _markValidity(bytes, validity, count);
    final view = ByteData.sublistView(bytes);
    final first = view.getInt32(offsetsAt, Endian.little);
    final last = view.getInt32(offsetsAt + count * 4, Endian.little);
    // offsets from a file: in order and inside the data, or the file is
    // damaged; checked before anything is sized by them
    if (first < 0 || last > dataLength) {
      throw const FormatException('Text offsets run past their data');
    }
    var previous = first;
    for (var i = 1; i <= count; i++) {
      final offset = view.getInt32(offsetsAt + i * 4, Endian.little);
      if (offset < previous) {
        throw const FormatException('Text offsets are out of order');
      }
      previous = offset;
    }
    if (length + count > _ends.length) {
      _ends = Int32List(ColumnSink._next(_ends.length, length + count))
        ..setRange(0, length, _ends);
    }
    if (_used + last - first > _bytes.length) {
      _bytes = ColumnSink._grown(
          _bytes, ColumnSink._next(_bytes.length, _used + last - first));
    }
    _bytes.setRange(_used, _used + last - first, bytes, dataAt + first);
    final shift = _used - first;
    final ends = _ends;
    for (var i = 0; i < count; i++) {
      ends[length + i] =
          view.getInt32(offsetsAt + (i + 1) * 4, Endian.little) + shift;
    }
    _used += last - first;
    length += count;
  }

  /// Adds [count] rows of Arrow text views: 16 bytes each at
  /// `bytes[viewsAt]`, texts of up to 12 bytes inline and longer ones in
  /// the data buffers starting at [buffers]; missing rows are marked by
  /// the validity bitmap at [validity], or none when it is negative.
  @pragma('vm:unsafe:no-bounds-checks')
  void copyViews(Uint8List bytes, int viewsAt, List<int> buffers, int count,
      int validity) {
    if (validity >= 0) _markValidity(bytes, validity, count);
    // views are 16-byte aligned: read them as whole numbers
    final views = (bytes.offsetInBytes + viewsAt) % 4 == 0
        ? bytes.buffer.asInt32List(bytes.offsetInBytes + viewsAt, count * 4)
        : Int32List.view(Uint8List.fromList(
                Uint8List.sublistView(bytes, viewsAt, viewsAt + count * 16))
            .buffer);
    // every view checked before the unchecked copy below
    var total = 0;
    for (var i = 0; i < count; i++) {
      final size = views[i * 4];
      if (size < 0) throw const FormatException('A text view is damaged');
      if (size > 12) {
        final buffer = views[i * 4 + 2];
        if (buffer < 0 || buffer >= buffers.length) {
          throw const FormatException('A text view is damaged');
        }
        final from = buffers[buffer] + views[i * 4 + 3];
        if (views[i * 4 + 3] < 0 || from + size > bytes.length) {
          throw const FormatException('A text view is damaged');
        }
      }
      total += size;
    }
    if (length + count > _ends.length) {
      _ends = Int32List(ColumnSink._next(_ends.length, length + count))
        ..setRange(0, length, _ends);
    }
    if (_used + total > _bytes.length) {
      _bytes = ColumnSink._grown(
          _bytes, ColumnSink._next(_bytes.length, _used + total));
    }
    final out = _bytes;
    final ends = _ends;
    final start = length;
    var used = _used;
    for (var i = 0; i < count; i++) {
      final size = views[i * 4];
      final from = size > 12
          ? buffers[views[i * 4 + 2]] + views[i * 4 + 3]
          : viewsAt + i * 16 + 4;
      final stop = from + size;
      for (var b = from; b < stop; b++) {
        out[used++] = bytes[b];
      }
      ends[start + i] = used;
    }
    _used = used;
    length += count;
  }

  /// Adds [text].
  void addString(String text) {
    final bytes = utf8.encode(text);
    addBytes(bytes, 0, bytes.length);
  }

  /// Adds one byte to the text being built; finish it with [endText].
  @pragma('vm:prefer-inline')
  void addByte(int byte) {
    if (_used == _bytes.length) _room(1);
    _bytes[_used++] = byte;
  }

  /// Ends the text built with [addByte] as the next row.
  void endText() {
    _room(0);
    _ends[length++] = _used;
  }

  @override
  void _addPlaceholder() => addBytes(_noBytes, 0, 0);

  @override
  Series<Object?> _build(int start, int end, Bitset? nulls) {
    final from = start == 0 ? 0 : _ends[start - 1];
    final offsets = Int32List(end - start + 1);
    for (var row = start; row < end; row++) {
      offsets[row - start + 1] = _ends[row] - from;
    }
    final bytes = _bytes.sublist(from, from + offsets[end - start]);
    final packed = TextSeries.fromBytes(column.name, bytes, offsets);
    return column.kind == ColumnKind.bytes
        ? BytesSeries.fromPacked(column.name, packed, nulls: nulls)
        : StringSeries.fromText(column.name, packed, nulls: nulls);
  }
}

/// Refuses binary columns for a text format such as CSV or JSON, which
/// has no way to write raw bytes.
void refuseBytes(List<Column<Object?>> columns, String format) {
  for (final column in columns) {
    if (column.kind == ColumnKind.bytes) {
      throw ArgumentError.value(
          column.name,
          'columns',
          '$format holds text, not raw bytes: read ${column.name} as '
              'Column.strings');
    }
  }
}

/// Values a sink holds per row in a slot of [_exportedSink] numbers.
const int exportSlots = 6;

/// Copies [sink]'s values into native memory nothing frees yet, and
/// writes where they are into `table[at, at + _exportSlots)`: rows, the
/// values and their byte length, the missing marks, and for text the
/// byte count and row ends. For workers handing columns back.
void exportSink(ColumnSink sink, Int64List table, int at) {
  int copy(TypedData data, int bytes) {
    final address = native.allocateRaw(bytes);
    native
        .viewUint8(address, bytes)
        .setRange(0, bytes, data.buffer.asUint8List(data.offsetInBytes, bytes));
    return address;
  }

  final rows = sink.length;
  table[at] = rows;
  final missing = sink._missing;
  table[at + 3] = missing == null
      ? 0
      : copy(missing, missing.length < rows ? missing.length : rows);
  table[at + 4] =
      missing == null ? 0 : (missing.length < rows ? missing.length : rows);
  switch (sink) {
    case IntSink(:final _data):
      table[at + 1] = copy(_data, rows * 4);
    case LongSink(:final _data):
      table[at + 1] = copy(_data, rows * 8);
    case FloatSink(:final _data):
      table[at + 1] = copy(_data, rows * 4);
    case DoubleSink(:final _data):
      table[at + 1] = copy(_data, rows * 8);
    case FlagSink(:final _data):
      table[at + 1] = copy(_data, rows);
    case TextSink(:final _bytes, :final _used, :final _ends):
      table[at + 1] = copy(_bytes, _used);
      table[at + 2] = _used;
      table[at + 5] = copy(_ends, rows * 4);
  }
}

/// A sink for [column] holding the values a worker exported at
/// `table[at]`, which it now owns.
ColumnSink adoptSink(Column<Object?> column, Int64List table, int at) {
  final sink = ColumnSink.of(column);
  final rows = table[at];
  Uint8List bytes(int address, int length) =>
      native.adoptBytes(address, length);
  if (table[at + 3] != 0) {
    sink._missing = bytes(table[at + 3], table[at + 4]);
  }
  switch (sink) {
    case IntSink():
      sink._data = bytes(table[at + 1], rows * 4).buffer.asInt32List(0, rows);
    case LongSink():
      sink._data = bytes(table[at + 1], rows * 8).buffer.asInt64List(0, rows);
    case FloatSink():
      sink._data = bytes(table[at + 1], rows * 4).buffer.asFloat32List(0, rows);
    case DoubleSink():
      sink._data = bytes(table[at + 1], rows * 8).buffer.asFloat64List(0, rows);
    case FlagSink():
      sink._data = bytes(table[at + 1], rows);
    case TextSink():
      sink._used = table[at + 2];
      sink._bytes = bytes(table[at + 1], sink._used);
      sink._ends = bytes(table[at + 5], rows * 4).buffer.asInt32List(0, rows);
  }
  sink.length = rows;
  return sink;
}

/// A frame of [parts], each one list of sinks per column in the same
/// order, read one after another; each part's rows make their own chunks.
DataFrame frameOfParts(
  List<List<ColumnSink>> parts, {
  required int chunkSize,
  Iterable<Column<num?>>? tracked,
  WorkerPool? workers,
}) {
  final first = parts.first;
  final frame = DataFrame([for (final sink in first) sink.column],
      chunkSize: chunkSize, tracked: tracked, workers: workers);
  for (final sinks in parts) {
    final rows = sinks.first.length;
    for (final sink in sinks) {
      if (sink.length != rows) {
        throw StateError('Column ${sink.column.name} read ${sink.length} '
            'values, not $rows');
      }
      sink.trim();
    }
    for (var start = 0; start < rows; start += chunkSize) {
      final end = start + chunkSize < rows ? start + chunkSize : rows;
      frame._appendChunk({
        for (final sink in sinks) sink.column.name: sink.build(start, end),
      });
    }
  }
  return frame;
}

/// A frame holding the values gathered in [sinks], cut into chunks.
DataFrame frameOfSinks(
  List<ColumnSink> sinks, {
  required int chunkSize,
  Iterable<Column<num?>>? tracked,
  WorkerPool? workers,
}) =>
    frameOfParts([sinks],
        chunkSize: chunkSize, tracked: tracked, workers: workers);

extension _FrameAppends on DataFrame {
  /// Adds a chunk of complete [series], keeping running totals current.
  void _appendChunk(Map<String, Series<Object?>> series) {
    addChunk(series);
    final chunk = chunks.last;
    for (final MapEntry(key: source, value: tracking)
        in this.tracking.entries) {
      tracking.addChunk(chunk, source, null);
    }
    noteArrived(chunk);
    afterChunkArrived(chunk);
  }
}

final _noBytes = Uint8List(0);

// decimals, stored as whole numbers with a scale: the value is
// `unscaled × 10^-scale`

final List<double> _powersOfTen = [
  for (var i = 0; i <= 22; i++) double.parse('1e$i'),
];

/// The decimal [unscaled] × 10^-[scale] as the nearest double.
double decimalDouble(int unscaled, int scale) {
  // both exact as doubles, so one division rounds once
  if (scale >= 0 && scale <= 22 && unscaled.abs() < 1 << 53) {
    return unscaled / _powersOfTen[scale];
  }
  return double.parse('${unscaled}e${-scale}');
}

/// The decimal [unscaled] × 10^-[scale] as the nearest double.
double bigDecimalDouble(BigInt unscaled, int scale) =>
    double.parse('${unscaled}e${-scale}');

/// The decimal [unscaled] × 10^-[scale] as a whole number; throws a
/// [FormatException] naming [column] when it has a fraction or is past
/// the range of [Column.longs].
int decimalLong(int unscaled, int scale, String column) {
  if (scale == 0) return unscaled;
  return bigDecimalLong(BigInt.from(unscaled), scale, column);
}

/// As [decimalLong], for an unscaled value of any size.
int bigDecimalLong(BigInt unscaled, int scale, String column) {
  var value = unscaled;
  if (scale > 0) {
    final divisor = BigInt.from(10).pow(scale);
    if (value % divisor != BigInt.zero) {
      throw FormatException('Column $column holds a decimal with a fraction; '
          'read it as Column.doubles instead');
    }
    value = value ~/ divisor;
  } else if (scale < 0) {
    value *= BigInt.from(10).pow(-scale);
  }
  if (!value.isValidInt) {
    throw FormatException('Column $column holds a value past the range of '
        'Column.longs');
  }
  return value.toInt();
}

/// The two's complement whole number in the [width] bytes at
/// `bytes[at]`, most significant first when [bigEndian], else last.
BigInt bigWhole(Uint8List bytes, int at, int width, {required bool bigEndian}) {
  var value = BigInt.zero;
  for (var i = 0; i < width; i++) {
    final byte = bytes[bigEndian ? at + i : at + width - 1 - i];
    value = (value << 8) | BigInt.from(byte);
  }
  final top = bytes[bigEndian ? at : at + width - 1];
  return top >= 0x80 ? value - (BigInt.one << (8 * width)) : value;
}

/// The two's complement whole number in the [width] bytes at
/// `bytes[at]`, as for [bigWhole]: as an int when it fits, else `null`.
int? smallWhole(Uint8List bytes, int at, int width, {required bool bigEndian}) {
  if (width == 0) return 0;
  final top = bytes[bigEndian ? at : at + width - 1];
  final fill = top >= 0x80 ? 0xFF : 0;
  // bytes past the low eight must only repeat the sign
  for (var i = 8; i < width; i++) {
    if (bytes[bigEndian ? at + width - 1 - i : at + i] != fill) return null;
  }
  var value = 0;
  final low = width < 8 ? width : 8;
  for (var i = low - 1; i >= 0; i--) {
    value = (value << 8) | bytes[bigEndian ? at + width - 1 - i : at + i];
  }
  if (low < 8) value = value.toSigned(8 * low);
  if (width > 8 && (value < 0) != (fill == 0xFF)) return null;
  return value;
}

/// The half-precision float with [bits].
double halfFloat(int bits) {
  final sign = bits & 0x8000 != 0 ? -1.0 : 1.0;
  final exponent = (bits >> 10) & 0x1F;
  final fraction = bits & 0x3FF;
  if (exponent == 0) return sign * fraction * 5.960464477539063e-8; // 2^-24
  if (exponent == 31) {
    return fraction == 0 ? sign * double.infinity : double.nan;
  }
  return sign * (1024 + fraction) * _pow2(exponent - 25);
}

double _pow2(int power) =>
    power >= 0 ? (1 << power).toDouble() : 1 / (1 << -power).toDouble();
