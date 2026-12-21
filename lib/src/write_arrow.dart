// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';
import 'series.dart';
import 'expr.dart';
import 'read_arrow.dart';
import 'schema.dart';
import 'vectored_file.dart';
import 'data_frame.dart';

// Writing Apache Arrow IPC data in the file format (Feather v2), which
// Arrow, Polars, DuckDB, pandas and Spark all read. Vectored stores
// numbers, flags and text as Arrow lays them out, so most buffers are
// copied straight from the table's chunks.

/// Writing tables as Apache Arrow data.
extension ArrowFiles on DataFrame {
  /// This table's live rows in the Arrow IPC file format, also known as
  /// Feather v2, readable by [DataFrame.fromArrow] and by Arrow, Polars,
  /// DuckDB and pandas.
  ///
  /// Rows go in record batches of about [batchRows] rows. Whole numbers,
  /// decimals, flags and text keep their types; dates are Arrow dates,
  /// date-times UTC timestamps and durations Arrow durations, all to the
  /// microsecond.
  ///
  /// ```dart
  /// File('sales.arrow').writeAsBytesSync(sales.toArrow());
  /// ```
  Uint8List toArrow({int batchRows = 65536}) {
    RangeError.checkValueInInterval(batchRows, 1, 1 << 30, 'batchRows');
    flushPending();
    final writer = _ArrowWriter(schema.toList());
    var batch = <Map<String, Series<Object?>>>[];
    var rows = 0;
    for (final chunk in chunks) {
      final live = liveSeries(this, chunk);
      if (live == null) continue;
      batch.add(live);
      rows += live.values.first.length;
      if (rows >= batchRows) {
        writer.addBatch(batch, rows);
        batch = [];
        rows = 0;
      }
    }
    if (batch.isNotEmpty || writer.batches.isEmpty) {
      writer.addBatch(batch, rows);
    }
    return writer.finish();
  }
}

/// The Arrow schema of [columns] as an encapsulated IPC message, as
/// Arrow writers embed it in Parquet files.
Uint8List arrowSchemaMessage(List<Column<Object?>> columns) =>
    Uint8List.sublistView(_ArrowWriter(columns)._out.toBytes(), 8);

/// Builds an Arrow IPC file: the magic, the schema message, a message per
/// record batch, then a footer listing where each one starts.
final class _ArrowWriter {
  final List<Column<Object?>> columns;
  final _out = BytesBuilder(copy: false);
  int _length = 0;
  // per record batch: where its message starts, the metadata length and
  // the body length
  final List<(int, int, int)> batches = [];

  _ArrowWriter(this.columns) {
    _add(Uint8List.fromList([0x41, 0x52, 0x52, 0x4F, 0x57, 0x31, 0, 0]));
    _message(1, _schema(), Uint8List(0));
  }

  void _add(Uint8List bytes) {
    _out.add(bytes);
    _length += bytes.length;
  }

  /// The Schema table.
  _FbTable _schema() => _FbTable({
        0: const _FbScalar(0, 2), // little-endian
        1: _FbTables([for (final column in columns) _field(column)]),
      });

  static _FbTable _field(Column<Object?> column) {
    final (tag, type) = switch (column.kind) {
      ColumnKind.ints => (
          arrowInt,
          _FbTable({
            0: const _FbScalar(32, 4),
            1: const _FbScalar(1, 1),
          })
        ),
      ColumnKind.longs => (
          arrowInt,
          _FbTable({
            0: const _FbScalar(64, 4),
            1: const _FbScalar(1, 1),
          })
        ),
      ColumnKind.floats => (arrowFloat, _FbTable({0: const _FbScalar(1, 2)})),
      ColumnKind.doubles => (arrowFloat, _FbTable({0: const _FbScalar(2, 2)})),
      ColumnKind.strings => (arrowUtf8, _FbTable({})),
      ColumnKind.bools => (arrowBool, _FbTable({})),
      ColumnKind.bytes => (arrowBinary, _FbTable({})),
      ColumnKind.dates => (arrowDate, _FbTable({0: const _FbScalar(0, 2)})),
      ColumnKind.dateTimes => (
          arrowTimestamp,
          _FbTable({
            0: const _FbScalar(2, 2), // microseconds
            1: 'UTC',
          })
        ),
      ColumnKind.durations => (
          arrowDuration,
          _FbTable({0: const _FbScalar(2, 2)})
        ),
    };
    return _FbTable({
      0: column.name,
      1: _FbScalar(column.isNullable ? 1 : 0, 1),
      2: _FbScalar(tag, 1),
      3: type,
      5: _FbTables(const []),
    });
  }

  /// Adds one record batch of [rows] rows from [chunks], each a map from
  /// column name to its series, all rows live.
  void addBatch(List<Map<String, Series<Object?>>> chunks, int rows) {
    final nodes = ByteData(16 * columns.length);
    final buffers = <Uint8List>[];
    for (var c = 0; c < columns.length; c++) {
      final column = columns[c];
      final series = [for (final chunk in chunks) chunk[column.name]!];
      final (validity, nulls) = _validity(series, rows);
      nodes.setInt64(16 * c, rows, Endian.little);
      nodes.setInt64(16 * c + 8, nulls, Endian.little);
      buffers.add(validity);
      switch (column.kind) {
        case ColumnKind.strings || ColumnKind.bytes:
          final (offsets, bytes) = _text(series, rows);
          buffers
            ..add(offsets)
            ..add(bytes);
        case ColumnKind.bools:
          buffers.add(_flags(series, rows));
        default:
          buffers.add(_fixed(series, rows));
      }
    }
    // the body: every buffer on a multiple of 8
    final layout = ByteData(16 * buffers.length);
    var at = 0;
    for (var i = 0; i < buffers.length; i++) {
      layout.setInt64(16 * i, at, Endian.little);
      layout.setInt64(16 * i + 8, buffers[i].length, Endian.little);
      at += _padded(buffers[i].length);
    }
    final body = Uint8List(at);
    for (var i = 0; i < buffers.length; i++) {
      final start = layout.getInt64(16 * i, Endian.little);
      body.setRange(start, start + buffers[i].length, buffers[i]);
    }
    final header = _FbTable({
      0: _FbScalar(rows, 8),
      1: _FbStructs(nodes.buffer.asUint8List(), columns.length),
      2: _FbStructs(layout.buffer.asUint8List(), buffers.length),
    });
    batches.add(_message(3, header, body));
  }

  static int _padded(int length) => (length + 7) & ~7;

  /// The validity bitmap of [series], 1 for each present row, and how
  /// many rows are missing; an empty bitmap when none are.
  static (Uint8List, int) _validity(List<Series<Object?>> series, int rows) {
    var missing = 0;
    for (final part in series) {
      final nulls = part.nulls;
      if (nulls != null) missing += nulls.count;
    }
    if (missing == 0) return (Uint8List(0), 0);
    final bitmap = Uint8List((rows + 7) >> 3);
    var row = 0;
    for (final part in series) {
      final nulls = part.nulls;
      for (var i = 0; i < part.length; i++, row++) {
        if (nulls == null || !nulls[i]) bitmap[row >> 3] |= 1 << (row & 7);
      }
    }
    return (bitmap, missing);
  }

  /// The values of fixed-width [series] one after another.
  static Uint8List _fixed(List<Series<Object?>> series, int rows) {
    final parts = [for (final part in series) VctrWriter.rawOf(part).$1];
    final out = Uint8List(parts.fold(0, (total, part) => total + part.length));
    var at = 0;
    for (final part in parts) {
      out.setRange(at, at + part.length, part);
      at += part.length;
    }
    return out;
  }

  /// The flags of [series] as an Arrow bitmap.
  static Uint8List _flags(List<Series<Object?>> series, int rows) {
    final bitmap = Uint8List((rows + 7) >> 3);
    var row = 0;
    for (final part in series) {
      final values = (part as BoolSeries).values;
      for (var i = 0; i < part.length; i++, row++) {
        if (values[i]) bitmap[row >> 3] |= 1 << (row & 7);
      }
    }
    return bitmap;
  }

  /// The offsets and bytes of text [series], joined.
  static (Uint8List, Uint8List) _text(List<Series<Object?>> series, int rows) {
    final offsets = Int32List(rows + 1);
    final parts = <Uint8List>[];
    var row = 0;
    var used = 0;
    for (final part in series) {
      final (bytes, partOffsets) = VctrWriter.rawOf(part);
      final starts = Int32List.view(
          partOffsets!.buffer, partOffsets.offsetInBytes, part.length + 1);
      for (var i = 1; i <= part.length; i++) {
        offsets[row + i] = used + starts[i];
      }
      row += part.length;
      used += bytes.length;
      parts.add(bytes);
    }
    final bytes = Uint8List(used);
    var at = 0;
    for (final part in parts) {
      bytes.setRange(at, at + part.length, part);
      at += part.length;
    }
    return (offsets.buffer.asUint8List(), bytes);
  }

  /// Writes a message with [header] of [type] and its [body]: where it
  /// starts, its metadata length and its body length.
  (int, int, int) _message(int type, _FbTable header, Uint8List body) {
    final metadata = _flatBuffer(_FbTable({
      0: const _FbScalar(4, 2), // version 5
      1: _FbScalar(type, 1),
      2: header,
      3: _FbScalar(body.length, 8),
    }));
    // the continuation marker and length, then metadata padded so the
    // body starts on a multiple of 8
    final padded = _padded(8 + metadata.length) - 8;
    final prefix = ByteData(8)
      ..setUint32(0, 0xFFFFFFFF, Endian.little)
      ..setInt32(4, padded, Endian.little);
    final start = _length;
    _add(prefix.buffer.asUint8List());
    _add(metadata);
    _add(Uint8List(padded - metadata.length));
    _add(body);
    return (start, 8 + padded, body.length);
  }

  /// The finished file.
  Uint8List finish() {
    // the end of the stream, then the footer and its length
    _add((ByteData(8)..setUint32(0, 0xFFFFFFFF, Endian.little))
        .buffer
        .asUint8List());
    final blocks = ByteData(24 * batches.length);
    for (var i = 0; i < batches.length; i++) {
      final (offset, metadata, body) = batches[i];
      blocks
        ..setInt64(24 * i, offset, Endian.little)
        ..setInt32(24 * i + 8, metadata, Endian.little)
        ..setInt64(24 * i + 16, body, Endian.little);
    }
    final footer = _flatBuffer(_FbTable({
      0: const _FbScalar(4, 2),
      1: _schema(),
      2: _FbStructs(Uint8List(0), 0),
      3: _FbStructs(blocks.buffer.asUint8List(), batches.length),
    }));
    _add(footer);
    _add((ByteData(4)..setInt32(0, footer.length, Endian.little))
        .buffer
        .asUint8List());
    _add(Uint8List.fromList([0x41, 0x52, 0x52, 0x4F, 0x57, 0x31]));
    return _out.takeBytes();
  }
}

// a small FlatBuffers writer, laid out front to back: each table's
// vtable just before it, and everything a table refers to after it, so
// every offset points forward

/// A scalar field of [size] bytes.
final class _FbScalar {
  final int value;
  final int size;

  const _FbScalar(this.value, this.size);
}

/// A table: its fields by id, each a [_FbScalar], a String, a
/// [_FbTable], a [_FbTables] or a [_FbStructs].
final class _FbTable {
  final Map<int, Object> fields;

  _FbTable(this.fields);
}

/// A vector of tables.
final class _FbTables {
  final List<_FbTable> tables;

  _FbTables(this.tables);
}

/// A vector of [count] structs laid out in [bytes], 8-byte aligned.
final class _FbStructs {
  final Uint8List bytes;
  final int count;

  _FbStructs(this.bytes, this.count);
}

/// [root] as a FlatBuffer.
Uint8List _flatBuffer(_FbTable root) {
  final out = _FbWriter();
  out.reserve(8); // the root offset, then padding
  final at = out.table(root);
  out.data.setUint32(0, at, Endian.little);
  return Uint8List.sublistView(out.data, 0, out.length);
}

final class _FbWriter {
  ByteData data = ByteData(256);
  int length = 0;

  /// Room for [count] more bytes, zeroed; where they start.
  int reserve(int count) {
    if (length + count > data.lengthInBytes) {
      var size = data.lengthInBytes * 2;
      while (size < length + count) {
        size *= 2;
      }
      final grown = ByteData(size);
      for (var i = 0; i < length; i++) {
        grown.setUint8(i, data.getUint8(i));
      }
      data = grown;
    }
    final start = length;
    length += count;
    return start;
  }

  void align(int to, [int remainder = 0]) {
    while (length % to != remainder) {
      reserve(1);
    }
  }

  /// Writes [table] and what it refers to; where the table starts.
  int table(_FbTable table) {
    final ids = table.fields.keys.toList()..sort();
    final slots = ids.isEmpty ? 0 : ids.last + 1;
    // fields widest first, so they pack without gaps
    int sizeOf(Object field) => field is _FbScalar ? field.size : 4;
    final order = [...ids]..sort(
        (a, b) => sizeOf(table.fields[b]!).compareTo(sizeOf(table.fields[a]!)));
    final where = <int, int>{};
    var size = 4; // the vtable offset
    for (final id in order) {
      final width = sizeOf(table.fields[id]!);
      size = (size + width - 1) ~/ width * width;
      where[id] = size;
      size += width;
    }
    align(2);
    final vtable = reserve(4 + 2 * slots);
    data
      ..setUint16(vtable, 4 + 2 * slots, Endian.little)
      ..setUint16(vtable + 2, size, Endian.little);
    for (final id in ids) {
      data.setUint16(vtable + 4 + 2 * id, where[id]!, Endian.little);
    }
    align(8);
    final start = reserve(size);
    data.setInt32(start, start - vtable, Endian.little);
    final later = <(int, Object)>[];
    for (final id in ids) {
      final field = table.fields[id]!;
      final at = start + where[id]!;
      switch (field) {
        case _FbScalar(:final value, size: 1):
          data.setUint8(at, value);
        case _FbScalar(:final value, size: 2):
          data.setInt16(at, value, Endian.little);
        case _FbScalar(:final value, size: 4):
          data.setInt32(at, value, Endian.little);
        case _FbScalar(:final value):
          data.setInt64(at, value, Endian.little);
        default:
          later.add((at, field));
      }
    }
    for (final (at, field) in later) {
      final target = switch (field) {
        String() => _string(field),
        _FbTable() => this.table(field),
        _FbTables() => _tables(field),
        _FbStructs() => _structs(field),
        _ => throw StateError('Not a FlatBuffers field: $field'),
      };
      data.setUint32(at, target - at, Endian.little);
    }
    return start;
  }

  int _string(String text) {
    final bytes = utf8.encode(text);
    align(4);
    final start = reserve(4 + bytes.length + 1);
    data.setUint32(start, bytes.length, Endian.little);
    for (var i = 0; i < bytes.length; i++) {
      data.setUint8(start + 4 + i, bytes[i]);
    }
    return start;
  }

  int _tables(_FbTables vector) {
    align(4);
    final start = reserve(4 + 4 * vector.tables.length);
    data.setUint32(start, vector.tables.length, Endian.little);
    for (var i = 0; i < vector.tables.length; i++) {
      final slot = start + 4 + 4 * i;
      final at = table(vector.tables[i]);
      data.setUint32(slot, at - slot, Endian.little);
    }
    return start;
  }

  int _structs(_FbStructs vector) {
    align(8, 4); // the elements after the count start on a multiple of 8
    final start = reserve(4 + vector.bytes.length);
    data.setUint32(start, vector.count, Endian.little);
    for (var i = 0; i < vector.bytes.length; i++) {
      data.setUint8(start + 4 + i, vector.bytes[i]);
    }
    return start;
  }
}
