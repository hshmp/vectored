// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';

import 'data_frame.dart';
import 'expr.dart';
import 'schema.dart';
import 'series.dart';
import 'vectored_file.dart';
import 'write_arrow.dart';

// Writing Apache Parquet files: flat columns, uncompressed data pages
// (version 1) in the PLAIN encoding, with run-length definition levels for
// nullable columns. Metadata is Thrift in its compact protocol. Numbers
// carry their minimum, maximum and null count, so readers such as Polars
// and DuckDB can skip row groups. The Arrow schema is embedded too, as
// Arrow writers do, so durations stay durations.

/// Writing tables as Apache Parquet files.
extension ParquetFiles on DataFrame {
  /// This table's live rows as a Parquet file, readable by
  /// [DataFrame.fromParquet] and by Polars, DuckDB, pandas, Spark and
  /// Arrow.
  ///
  /// Rows go in row groups of about [rowGroupRows] rows, each a unit
  /// readers can skip by its statistics. Every kind keeps its type: whole
  /// numbers, decimals, flags, text and bytes as themselves, dates as
  /// Parquet dates, date-times as UTC timestamps to the microsecond, and
  /// durations as microseconds marked as durations in the embedded Arrow
  /// schema. Pages are not compressed, trading file size for speed.
  ///
  /// ```dart
  /// File('sales.parquet').writeAsBytesSync(sales.toParquet());
  /// ```
  Uint8List toParquet({int rowGroupRows = 1 << 20}) {
    RangeError.checkValueInInterval(rowGroupRows, 1, 1 << 30, 'rowGroupRows');
    flushPending();
    final writer = _ParquetWriter(schema.toList());
    var group = <Map<String, Series<Object?>>>[];
    var rows = 0;
    for (final chunk in chunks) {
      final live = liveSeries(this, chunk);
      if (live == null) continue;
      group.add(live);
      rows += live.values.first.length;
      if (rows >= rowGroupRows) {
        writer.addRowGroup(group, rows);
        group = [];
        rows = 0;
      }
    }
    if (group.isNotEmpty) writer.addRowGroup(group, rows);
    return writer.finish();
  }
}

// Parquet's physical types
const _boolean = 0;
const _int32 = 1;
const _int64 = 2;
const _float = 4;
const _double = 5;
const _byteArray = 6;

// the most rows in one data page
const _pageRows = 1 << 16;

final class _ParquetWriter {
  final List<Column<Object?>> columns;
  final _out = _Bytes();
  final List<_RowGroup> _groups = [];
  var _rows = 0;

  _ParquetWriter(this.columns) {
    _out.addAll(_magic);
  }

  static const _magic = [0x50, 0x41, 0x52, 0x31]; // PAR1

  void addRowGroup(List<Map<String, Series<Object?>>> parts, int rows) {
    final start = _out.length;
    final chunks = <_ChunkMeta>[];
    for (final column in columns) {
      final series = [for (final part in parts) part[column.name]!];
      chunks.add(_writeChunk(column, series));
    }
    _groups.add(_RowGroup(chunks, rows, _out.length - start));
    _rows += rows;
  }

  /// Writes one column of a row group as data pages; what its metadata
  /// says about it.
  _ChunkMeta _writeChunk(Column<Object?> column, List<Series<Object?>> parts) {
    final start = _out.length;
    final stats = _Stats(column.kind);
    var values = 0;
    var page = <Series<Object?>>[];
    var pageRows = 0;
    void emit() {
      if (page.isEmpty) return;
      _writePage(column, page, pageRows, stats);
      values += pageRows;
      page = [];
      pageRows = 0;
    }

    for (final part in parts) {
      if (pageRows > 0 && pageRows + part.length > _pageRows) emit();
      page.add(part);
      pageRows += part.length;
    }
    emit();
    return _ChunkMeta(column, start, values, _out.length - start, stats);
  }

  void _writePage(Column<Object?> column, List<Series<Object?>> parts, int rows,
      _Stats stats) {
    final body = _Bytes();
    if (column.isNullable) _definitionLevels(body, parts, rows);
    for (final part in parts) {
      stats.add(part);
    }
    if (column.kind == ColumnKind.bools) {
      _flags(body, parts, rows);
    } else {
      for (final part in parts) {
        _plain(body, column.kind, part);
      }
    }
    final header = _Thrift()
      ..i32(1, 0) // a data page
      ..i32(2, body.length)
      ..i32(3, body.length)
      ..beginStruct(5)
      ..i32(1, rows)
      ..i32(2, 0) // PLAIN
      ..i32(3, 3) // definition levels: RLE
      ..i32(4, 3) // repetition levels: RLE
      ..endStruct()
      ..stop();
    _out
      ..addAll(header.bytes)
      ..addAll(body.bytes);
  }

  /// One definition level per row, 1 when present: a 4-byte length, then
  /// the levels in the run-length and bit-packed hybrid, bit width 1.
  static void _definitionLevels(
      _Bytes body, List<Series<Object?>> parts, int rows) {
    final levels = _Bytes();
    if (parts.every((part) => part.nulls == null || !part.nulls!.any)) {
      levels
        ..varint(rows << 1) // one run
        ..add(1);
    } else {
      final groups = (rows + 7) >> 3;
      levels.varint(groups << 1 | 1); // bit-packed, 8 levels per byte
      final packed = Uint8List(groups);
      var row = 0;
      for (final part in parts) {
        final nulls = part.nulls;
        for (var i = 0; i < part.length; i++, row++) {
          if (nulls == null || !nulls[i]) packed[row >> 3] |= 1 << (row & 7);
        }
      }
      levels.addAll(packed);
    }
    body
      ..int32(levels.length)
      ..addAll(levels.bytes);
  }

  /// The present flags of [parts], packed eight to a byte across them.
  static void _flags(_Bytes body, List<Series<Object?>> parts, int rows) {
    final packed = Uint8List((rows + 7) >> 3);
    var count = 0;
    for (final part in parts) {
      final values = (part as BoolSeries).values;
      final nulls = part.nulls;
      for (var i = 0; i < part.length; i++) {
        if (nulls != null && nulls[i]) continue;
        if (values[i]) packed[count >> 3] |= 1 << (count & 7);
        count++;
      }
    }
    body.addRange(packed, 0, (count + 7) >> 3);
  }

  /// The present values of [part], one after another as PLAIN lays them.
  static void _plain(_Bytes body, ColumnKind kind, Series<Object?> part) {
    final nulls = part.nulls;
    final whole = nulls == null || !nulls.any;
    switch (kind) {
      case ColumnKind.strings || ColumnKind.bytes:
        final (bytes, offsetBytes) = VctrWriter.rawOf(part);
        final offsets = Int32List.view(
            offsetBytes!.buffer, offsetBytes.offsetInBytes, part.length + 1);
        for (var i = 0; i < part.length; i++) {
          if (!whole && nulls[i]) continue;
          final length = offsets[i + 1] - offsets[i];
          body
            ..int32(length)
            ..addRange(bytes, offsets[i], offsets[i + 1]);
        }
      default:
        final (bytes, _) = VctrWriter.rawOf(part);
        if (whole) {
          body.addAll(bytes);
        } else {
          final width = bytes.length ~/ (part.length == 0 ? 1 : part.length);
          for (var i = 0; i < part.length; i++) {
            if (!nulls[i]) body.addRange(bytes, i * width, (i + 1) * width);
          }
        }
    }
  }

  Uint8List finish() {
    final meta = _Thrift()
      ..i32(1, 1) // version
      ..beginList(2, _Thrift.struct, columns.length + 1)
      // the root, then a leaf per column
      ..beginElement()
      ..binary(4, utf8.encode('schema'))
      ..i32(5, columns.length)
      ..endElement();
    for (final column in columns) {
      _schemaElement(meta, column);
    }
    meta
      ..i64(3, _rows)
      ..beginList(4, _Thrift.struct, _groups.length);
    for (final group in _groups) {
      meta
        ..beginElement()
        ..beginList(1, _Thrift.struct, group.chunks.length);
      for (final chunk in group.chunks) {
        _columnChunk(meta, chunk);
      }
      meta
        ..i64(2, group.bytes)
        ..i64(3, group.rows)
        ..endElement();
    }
    final arrow = base64.encode(arrowSchemaMessage(columns));
    meta
      ..beginList(5, _Thrift.struct, 1)
      ..beginElement()
      ..binary(1, utf8.encode('ARROW:schema'))
      ..binary(2, utf8.encode(arrow))
      ..endElement()
      ..binary(6, utf8.encode('Vectored'))
      // every column ordered by its type, so readers trust min and max
      ..beginList(7, _Thrift.struct, columns.length);
    for (var i = 0; i < columns.length; i++) {
      meta
        ..beginElement()
        ..beginStruct(1)
        ..endStruct()
        ..endElement();
    }
    meta.stop();
    _out
      ..addAll(meta.bytes)
      ..int32(meta.length)
      ..addAll(_magic);
    return _out.takeBytes();
  }

  static void _schemaElement(_Thrift meta, Column<Object?> column) {
    final (physical, converted) = switch (column.kind) {
      ColumnKind.bools => (_boolean, null),
      ColumnKind.ints => (_int32, null),
      ColumnKind.longs || ColumnKind.durations => (_int64, null),
      ColumnKind.floats => (_float, null),
      ColumnKind.doubles => (_double, null),
      ColumnKind.strings => (_byteArray, 0), // UTF8
      ColumnKind.bytes => (_byteArray, null),
      ColumnKind.dates => (_int32, 6), // DATE
      ColumnKind.dateTimes => (_int64, 10), // TIMESTAMP_MICROS
    };
    meta
      ..beginElement()
      ..i32(1, physical)
      ..i32(3, column.isNullable ? 1 : 0)
      ..binary(4, utf8.encode(column.name));
    if (converted != null) meta.i32(6, converted);
    switch (column.kind) {
      case ColumnKind.strings:
        meta
          ..beginStruct(10)
          ..beginStruct(1) // STRING
          ..endStruct()
          ..endStruct();
      case ColumnKind.dates:
        meta
          ..beginStruct(10)
          ..beginStruct(6) // DATE
          ..endStruct()
          ..endStruct();
      case ColumnKind.dateTimes:
        meta
          ..beginStruct(10)
          ..beginStruct(8) // TIMESTAMP
          ..boolean(1, true) // adjusted to UTC
          ..beginStruct(2)
          ..beginStruct(2) // MICROS
          ..endStruct()
          ..endStruct()
          ..endStruct()
          ..endStruct();
      case ColumnKind.ints || ColumnKind.longs:
        meta
          ..beginStruct(10)
          ..beginStruct(10) // INTEGER
          ..byte(1, column.kind == ColumnKind.ints ? 32 : 64)
          ..boolean(2, true) // signed
          ..endStruct()
          ..endStruct();
      default:
        break;
    }
    meta.endElement();
  }

  static void _columnChunk(_Thrift meta, _ChunkMeta chunk) {
    final column = chunk.column;
    meta
      ..beginElement()
      ..i64(2, chunk.start)
      ..beginStruct(3)
      ..i32(
          1,
          switch (column.kind) {
            ColumnKind.bools => _boolean,
            ColumnKind.ints || ColumnKind.dates => _int32,
            ColumnKind.floats => _float,
            ColumnKind.doubles => _double,
            ColumnKind.strings || ColumnKind.bytes => _byteArray,
            _ => _int64,
          })
      ..beginList(2, _Thrift.i32Type, 2)
      ..listI32(0) // PLAIN
      ..listI32(3) // RLE
      ..beginList(3, _Thrift.binaryType, 1)
      ..listBinary(utf8.encode(column.name))
      ..i32(4, 0) // uncompressed
      ..i64(5, chunk.values)
      ..i64(6, chunk.bytes)
      ..i64(7, chunk.bytes)
      ..i64(9, chunk.start);
    chunk.stats.write(meta);
    meta
      ..endStruct()
      ..endElement();
  }
}

final class _RowGroup {
  final List<_ChunkMeta> chunks;
  final int rows;
  final int bytes;
  _RowGroup(this.chunks, this.rows, this.bytes);
}

final class _ChunkMeta {
  final Column<Object?> column;
  final int start;
  final int values;
  final int bytes;
  final _Stats stats;
  _ChunkMeta(this.column, this.start, this.values, this.bytes, this.stats);
}

/// A column chunk's null count, and for numbers its least and greatest
/// value.
final class _Stats {
  final ColumnKind kind;
  var nulls = 0;
  num? min;
  num? max;
  // a NaN leaves decimals without a meaningful order
  var unordered = false;

  _Stats(this.kind);

  bool get _ranged => switch (kind) {
        ColumnKind.ints ||
        ColumnKind.longs ||
        ColumnKind.floats ||
        ColumnKind.doubles ||
        ColumnKind.dates ||
        ColumnKind.dateTimes ||
        ColumnKind.durations =>
          true,
        _ => false,
      };

  void add(Series<Object?> part) {
    final partNulls = part.nulls;
    if (partNulls != null) nulls += partNulls.count;
    if (!_ranged || unordered) return;
    final (bytes, _) = VctrWriter.rawOf(part);
    final data = ByteData.sublistView(bytes);
    for (var i = 0; i < part.length; i++) {
      if (partNulls != null && partNulls[i]) continue;
      final num value = switch (kind) {
        ColumnKind.ints ||
        ColumnKind.dates =>
          data.getInt32(i * 4, Endian.little),
        ColumnKind.floats => data.getFloat32(i * 4, Endian.little),
        ColumnKind.doubles => data.getFloat64(i * 8, Endian.little),
        _ => data.getInt64(i * 8, Endian.little),
      };
      if (value.isNaN) {
        unordered = true;
        return;
      }
      if (min == null || value < min!) min = value;
      if (max == null || value > max!) max = value;
    }
  }

  void write(_Thrift meta) {
    meta
      ..beginStruct(12)
      ..i64(3, nulls);
    final min = this.min;
    final max = this.max;
    if (!unordered && min != null && max != null) {
      // zeros are written signed so either zero falls within the range
      meta
        ..binary(5, _plainOf(max == 0 ? 0.0 : max))
        ..binary(6, _plainOf(min == 0 ? -0.0 : min));
    }
    meta.endStruct();
  }

  Uint8List _plainOf(num value) {
    switch (kind) {
      case ColumnKind.ints || ColumnKind.dates:
        return (ByteData(4)..setInt32(0, value.toInt(), Endian.little))
            .buffer
            .asUint8List();
      case ColumnKind.floats:
        return (ByteData(4)..setFloat32(0, value.toDouble(), Endian.little))
            .buffer
            .asUint8List();
      case ColumnKind.doubles:
        return (ByteData(8)..setFloat64(0, value.toDouble(), Endian.little))
            .buffer
            .asUint8List();
      default:
        return (ByteData(8)..setInt64(0, value.toInt(), Endian.little))
            .buffer
            .asUint8List();
    }
  }
}

/// A growing byte buffer.
final class _Bytes {
  Uint8List _data = Uint8List(256);
  int length = 0;

  void _room(int more) {
    if (length + more <= _data.length) return;
    var size = _data.length * 2;
    while (size < length + more) {
      size *= 2;
    }
    _data = Uint8List(size)..setRange(0, length, _data);
  }

  void add(int byte) {
    _room(1);
    _data[length++] = byte;
  }

  void addAll(List<int> bytes) => addRange(bytes, 0, bytes.length);

  void addRange(List<int> bytes, int start, int end) {
    _room(end - start);
    _data.setRange(length, length + end - start, bytes, start);
    length += end - start;
  }

  void int32(int value) {
    _room(4);
    final data = _data;
    data[length] = value;
    data[length + 1] = value >> 8;
    data[length + 2] = value >> 16;
    data[length + 3] = value >> 24;
    length += 4;
  }

  void varint(int value) {
    var rest = value;
    while (rest >= 0x80 || rest < 0) {
      add((rest & 0x7F) | 0x80);
      rest >>>= 7;
    }
    add(rest);
  }

  Uint8List get bytes => Uint8List.sublistView(_data, 0, length);

  Uint8List takeBytes() => Uint8List.fromList(bytes);
}

/// Thrift's compact protocol, written field by field.
final class _Thrift {
  static const boolTrue = 1;
  static const boolFalse = 2;
  static const byteType = 3;
  static const i32Type = 5;
  static const i64Type = 6;
  static const binaryType = 8;
  static const list = 9;
  static const struct = 12;

  final _out = _Bytes();
  final List<int> _last = [0];

  Uint8List get bytes => _out.bytes;
  int get length => _out.length;

  void _field(int id, int type) {
    final delta = id - _last.last;
    if (delta > 0 && delta <= 15) {
      _out.add(delta << 4 | type);
    } else {
      _out
        ..add(type)
        ..varint(_zigzag(id));
    }
    _last.last = id;
  }

  static int _zigzag(int value) => (value << 1) ^ (value >> 63);

  void i32(int id, int value) {
    _field(id, i32Type);
    _out.varint(_zigzag(value));
  }

  void i64(int id, int value) {
    _field(id, i64Type);
    _out.varint(_zigzag(value));
  }

  void byte(int id, int value) {
    _field(id, byteType);
    _out.add(value & 0xFF);
  }

  void boolean(int id, bool value) => _field(id, value ? boolTrue : boolFalse);

  void binary(int id, List<int> value) {
    _field(id, binaryType);
    _out
      ..varint(value.length)
      ..addAll(value);
  }

  void beginStruct(int id) {
    _field(id, struct);
    _last.add(0);
  }

  void endStruct() {
    _out.add(0);
    _last.removeLast();
  }

  void beginList(int id, int elementType, int count) {
    _field(id, list);
    if (count < 15) {
      _out.add(count << 4 | elementType);
    } else {
      _out
        ..add(0xF0 | elementType)
        ..varint(count);
    }
  }

  void beginElement() => _last.add(0);
  void endElement() => endStruct();

  void listI32(int value) => _out.varint(_zigzag(value));

  void listBinary(List<int> value) => _out
    ..varint(value.length)
    ..addAll(value);

  /// Ends the outermost struct.
  void stop() => _out.add(0);
}
