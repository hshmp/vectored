// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';
import 'io/decompress.dart';
import 'parallel/pool.dart';
import 'expr.dart';
import 'read_support.dart';
import 'schema.dart';
import 'data_frame.dart';

// Reading Apache Arrow IPC data, the file format (Feather v2) and the
// stream format, uncompressed or with LZ4 or Zstandard batches. Columns
// of numbers, flags, text, bytes, dates, times and durations are read,
// dictionary-encoded or not; a struct reads as one column per field
// inside it, named `struct.field`. Metadata is FlatBuffers, read in place.

/// Reads Arrow IPC [bytes]; see [DataFrame.fromArrow].
DataFrame readArrow(
  Uint8List bytes, {
  List<Column<Object?>>? columns,
  required int chunkSize,
  Iterable<Column<num?>>? tracked,
  WorkerPool? workers,
}) {
  final reader = ArrowReader(bytes);
  final fields = reader.schema();
  // struct fields read as one column per field inside them
  final leaves = ArrowReader.leavesOf(fields);
  final plan = plannedColumns(
    [for (final leaf in leaves) (leaf.path, leaf.column, leaf.onRequest)],
    columns,
    'Arrow',
  );
  final sinks = [for (final (_, column) in plan) ColumnSink.of(column)];
  final sinkOf = <ArrowField, ColumnSink>{
    for (var i = 0; i < plan.length; i++) leaves[plan[i].$1]: sinks[i],
  };
  reader.readBatches(fields, sinkOf);
  if (sinks.isEmpty) throw const FormatException('No columns to read');
  return frameOfSinks(sinks,
      chunkSize: chunkSize, tracked: tracked, workers: workers);
}

/// The columns to read from a file whose fields are [fields] by name,
/// with the column each would make (`null` when it has no Vectored
/// kind) and the kinds it is read as only when asked, such as decimals
/// as doubles: all of them, or [requested] with each kind checked.
/// Returns each read field's position with its column.
List<(int, Column<Object?>)> plannedColumns(
  List<(String, Column<Object?>?, Set<ColumnKind>)> fields,
  List<Column<Object?>>? requested,
  String format,
) {
  if (requested == null) {
    final unknown = [
      for (final (name, column, onRequest) in fields)
        if (column == null)
          onRequest.isEmpty
              ? name
              : '$name (list it as '
                  '${onRequest.map((kind) => 'Column.${kind.name}').join(' or ')})',
    ];
    if (unknown.isNotEmpty) {
      throw FormatException('Vectored has no kind for the $format '
          'column${unknown.length == 1 ? '' : 's'} ${unknown.join(', ')}; '
          'list the columns to read instead');
    }
    return [
      for (var i = 0; i < fields.length; i++) (i, fields[i].$2!),
    ];
  }
  final position = {
    for (var i = 0; i < fields.length; i++) fields[i].$1: i,
  };
  return [
    for (final wanted in requested)
      () {
        final at = position[wanted.name];
        if (at == null) {
          throw FormatException('The $format data has no column '
              '"${wanted.name}"; it has '
              '${[for (final (name, _, _) in fields) name].join(', ')}');
        }
        final found = fields[at].$2;
        if (found == null && fields[at].$3.contains(wanted.kind)) {
          return (at, wanted);
        }
        if (found == null || !_widens(found.kind, wanted.kind)) {
          throw FormatException('The $format column "${wanted.name}" holds '
              '${found == null ? 'values Vectored has no kind for' : found.kind.label}, '
              'not ${wanted.kind.label}');
        }
        return (at, wanted);
      }(),
  ];
}

/// Whether values stored as [from] can be read into a [to] column
/// without loss.
bool _widens(ColumnKind from, ColumnKind to) =>
    from == to ||
    (from == ColumnKind.ints && to == ColumnKind.longs) ||
    (from == ColumnKind.floats && to == ColumnKind.doubles) ||
    (from == ColumnKind.ints && to == ColumnKind.doubles);

/// FlatBuffers tables read in place, little-endian.
final class Flat {
  final ByteData data;

  Flat(Uint8List bytes)
      : data = bytes.buffer.asByteData(bytes.offsetInBytes, bytes.length);

  int u8(int at) => data.getUint8(at);
  int u16(int at) => data.getUint16(at, Endian.little);
  int i16(int at) => data.getInt16(at, Endian.little);
  int i32(int at) => data.getInt32(at, Endian.little);
  int u32(int at) => data.getUint32(at, Endian.little);
  int i64(int at) => data.getInt64(at, Endian.little);

  /// The root table of the buffer starting at [at].
  int root(int at) => at + u32(at);

  /// Where field [id] of [table] is stored, or 0 when absent.
  int field(int table, int id) {
    final vtable = table - i32(table);
    final entry = 4 + id * 2;
    if (entry >= u16(vtable)) return 0;
    final offset = u16(vtable + entry);
    return offset == 0 ? 0 : table + offset;
  }

  int int16Of(int table, int id, int fallback) {
    final at = field(table, id);
    return at == 0 ? fallback : i16(at);
  }

  int int32Of(int table, int id, int fallback) {
    final at = field(table, id);
    return at == 0 ? fallback : i32(at);
  }

  int int64Of(int table, int id, int fallback) {
    final at = field(table, id);
    return at == 0 ? fallback : i64(at);
  }

  int uint8Of(int table, int id, int fallback) {
    final at = field(table, id);
    return at == 0 ? fallback : u8(at);
  }

  bool boolOf(int table, int id, bool fallback) {
    final at = field(table, id);
    return at == 0 ? fallback : u8(at) != 0;
  }

  /// The table in field [id], or 0.
  int tableOf(int table, int id) {
    final at = field(table, id);
    return at == 0 ? 0 : at + u32(at);
  }

  /// The string in field [id], or `null`.
  String? stringOf(int table, int id) {
    final at = field(table, id);
    if (at == 0) return null;
    final start = at + u32(at);
    final length = u32(start);
    return utf8.decode(
        data.buffer.asUint8List(data.offsetInBytes + start + 4, length));
  }

  /// The vector in field [id]: where its elements start, and how many.
  (int, int) vectorOf(int table, int id) {
    final at = field(table, id);
    if (at == 0) return (0, 0);
    final start = at + u32(at);
    return (start + 4, u32(start));
  }
}

/// An Arrow field: its name, type, and the column it reads into.
final class ArrowField {
  final String name;
  final bool nullable;
  final int type; // the Type union tag
  final int typeTable;
  final int dictionaryId; // -1 when not dictionary-encoded
  final int indexWidth; // bits of dictionary indices
  final List<ArrowField> children;
  final int unionMode;
  // the time unit of timestamps, times and durations: 0 seconds,
  // 1 milliseconds, 2 microseconds, 3 nanoseconds
  int unit = 1;
  Column<Object?>? column;
  // kinds it is read as only when asked, such as decimals as doubles
  Set<ColumnKind> onRequest = const {};
  // the column name: inside a struct, the struct's path, a dot, then name
  late String path = name;
  // whether some struct around it may be missing where it is not
  bool insideNullable = false;

  /// Whether this is a struct, read as a column per field inside it.
  bool get isStruct => type == _arrowStruct && dictionaryId < 0;

  ArrowField(this.name, this.nullable, this.type, this.typeTable,
      this.dictionaryId, this.indexWidth, this.children, this.unionMode);
}

// Arrow Type union tags
const int _arrowNull = 1;
const int arrowInt = 2;
const int arrowFloat = 3;
const int arrowBinary = 4;
const int arrowUtf8 = 5;
const int arrowBool = 6;
const int _arrowDecimal = 7;
const int arrowDate = 8;
const int _arrowTime = 9;
const int arrowTimestamp = 10;
const int _arrowStruct = 13;
const int _arrowUnion = 14;
const int _arrowFixedBinary = 15;
const int _arrowFixedList = 16;
const int arrowDuration = 18;
const int _arrowLargeBinary = 19;
const int arrowLargeUtf8 = 20;
const int _arrowRunEnd = 22;
const int _arrowBinaryView = 23;
const int arrowUtf8View = 24;
const int _arrowListView = 25;
const int _arrowLargeListView = 26;

final class ArrowReader {
  final Uint8List bytes;
  final Flat flat;
  final bool isFile;

  // per dictionary id: its values
  final Map<int, ColumnSink> _dictionaries = {};

  ArrowReader(this.bytes)
      : flat = Flat(bytes),
        isFile = bytes.length >= 12 &&
            _isMagic(bytes, 0) &&
            _isMagic(bytes, bytes.length - 6);

  static bool _isMagic(Uint8List bytes, int at) {
    const magic = [0x41, 0x52, 0x52, 0x4F, 0x57, 0x31]; // ARROW1
    for (var i = 0; i < 6; i++) {
      if (bytes[at + i] != magic[i]) return false;
    }
    return true;
  }

  Never _fail(String message) => throw FormatException(message);

  /// The message at [at]: its header type and table, where its body
  /// starts and how long it is, and where the next message starts; `null`
  /// at the end of the stream.
  (int, int, int, int, int)? _message(int at) {
    if (at + 4 > bytes.length) return null;
    var length = flat.i32(at);
    var start = at + 4;
    if (length == -1) {
      if (at + 8 > bytes.length) return null;
      length = flat.i32(at + 4);
      start = at + 8;
    }
    if (length == 0) return null;
    if (start + length > bytes.length) _fail('An Arrow message is cut short');
    final message = flat.root(start);
    final headerType = flat.uint8Of(message, 1, 0);
    final header = flat.tableOf(message, 2);
    final bodyLength = flat.int64Of(message, 3, 0);
    final body = start + length;
    if (body + bodyLength > bytes.length) _fail('An Arrow body is cut short');
    return (headerType, header, body, bodyLength, body + bodyLength);
  }

  int get _streamStart => isFile ? 8 : 0;

  /// The fields of the schema.
  List<ArrowField> schema() {
    int schemaTable;
    if (isFile) {
      final footerLength = flat.i32(bytes.length - 10);
      final footer = flat.root(bytes.length - 10 - footerLength);
      schemaTable = flat.tableOf(footer, 1);
    } else {
      final message = _message(0);
      if (message == null || message.$1 != 1) {
        _fail('Arrow data must start with its schema');
      }
      schemaTable = message.$2;
    }
    if (flat.int16Of(schemaTable, 0, 0) != 0) {
      _fail('Big-endian Arrow data is not supported');
    }
    final fields = _fieldsOf(schemaTable, 1);
    void type(ArrowField field) {
      if (!field.isStruct) {
        field.column = _columnOf(field);
        if (field.insideNullable) field.column = field.column?.nullable;
        return;
      }
      for (final child in field.children) {
        child.path = '${field.path}.${child.name}';
        child.insideNullable = field.insideNullable || field.nullable;
        type(child);
      }
    }

    fields.forEach(type);
    return fields;
  }

  /// The columns [fields] read into, in schema order: each field, or for a
  /// struct, the fields inside it.
  static List<ArrowField> leavesOf(List<ArrowField> fields) => [
        for (final field in fields)
          if (field.isStruct) ...leavesOf(field.children) else field,
      ];

  List<ArrowField> _fieldsOf(int table, int id) {
    final (start, count) = flat.vectorOf(table, id);
    return [
      for (var i = 0; i < count; i++)
        _field(start + i * 4 + flat.u32(start + i * 4)),
    ];
  }

  ArrowField _field(int table) {
    final dictionary = flat.tableOf(table, 4);
    var indexWidth = 32;
    if (dictionary != 0) {
      final indexType = flat.tableOf(dictionary, 1);
      if (indexType != 0) indexWidth = flat.int32Of(indexType, 0, 32);
    }
    final type = flat.uint8Of(table, 2, 0);
    final typeTable = flat.tableOf(table, 3);
    final unit =
        type == arrowTimestamp || type == arrowDuration || type == _arrowTime
            ? flat.int16Of(typeTable, 0, type == arrowTimestamp ? 0 : 1)
            : 1;
    return ArrowField(
      flat.stringOf(table, 0) ?? '',
      flat.boolOf(table, 1, false),
      type,
      typeTable,
      dictionary == 0 ? -1 : flat.int64Of(dictionary, 0, 0),
      indexWidth,
      _fieldsOf(table, 5),
      type == _arrowUnion ? flat.int16Of(typeTable, 0, 0) : 0,
    )..unit = unit;
  }

  /// The column [field] reads into, or `null` when Vectored has no kind
  /// for its values.
  Column<Object?>? _columnOf(ArrowField field) {
    final t = field.typeTable;
    Column<Object?>? column = switch (field.type) {
      arrowInt => switch ((flat.int32Of(t, 0, 0), flat.boolOf(t, 1, false))) {
          (8 || 16 || 32, true) || (8 || 16, false) => Column.ints(field.name),
          (64, true) || (32 || 64, false) => Column.longs(field.name),
          _ => null,
        },
      arrowFloat => switch (flat.int16Of(t, 0, 0)) {
          0 || 1 => Column.floats(field.name),
          2 => Column.doubles(field.name),
          _ => null,
        },
      arrowUtf8 ||
      arrowLargeUtf8 ||
      arrowUtf8View =>
        Column.strings(field.name),
      arrowBinary ||
      _arrowLargeBinary ||
      _arrowBinaryView ||
      _arrowFixedBinary =>
        Column.bytes(field.name),
      arrowBool => Column.bools(field.name),
      arrowDate => Column.dates(field.name),
      arrowTimestamp => Column.dateTimes(field.name),
      arrowDuration || _arrowTime => Column.durations(field.name),
      _ => null,
    };
    if (field.type == _arrowDecimal && field.dictionaryId < 0) {
      // decimals become doubles rounded, or longs when whole: lossy or
      // refusable, so only when asked
      field.onRequest = const {ColumnKind.doubles, ColumnKind.longs};
    }
    if (column != null && field.nullable) column = column.nullable;
    return column;
  }

  /// Reads every record batch, filling the sink of each field read.
  void readBatches(
      List<ArrowField> fields, Map<ArrowField, ColumnSink> sinkOf) {
    if (isFile) {
      final footerLength = flat.i32(bytes.length - 10);
      final footer = flat.root(bytes.length - 10 - footerLength);
      for (final id in [2, 3]) {
        final (start, count) = flat.vectorOf(footer, id);
        for (var i = 0; i < count; i++) {
          final block = start + i * 24; // offset, metadata length, body
          final message = _message(flat.i64(block));
          if (message == null) continue;
          _apply(message, fields, sinkOf);
        }
      }
      return;
    }
    var at = _streamStart;
    while (true) {
      final message = _message(at);
      if (message == null) return;
      _apply(message, fields, sinkOf);
      at = message.$5;
    }
  }

  void _apply((int, int, int, int, int) message, List<ArrowField> fields,
      Map<ArrowField, ColumnSink> sinkOf) {
    final (type, header, body, _, _) = message;
    if (type == 2) {
      _dictionary(header, body, fields);
    } else if (type == 3) {
      _batch(header, body, fields, sinkOf);
    }
  }

  /// Reads a dictionary batch: the text values of one dictionary.
  void _dictionary(int header, int body, List<ArrowField> fields) {
    final id = flat.int64Of(header, 0, 0);
    final data = flat.tableOf(header, 1);
    final isDelta = flat.boolOf(header, 2, false);
    ArrowField? owner;
    void find(List<ArrowField> list) {
      for (final field in list) {
        if (field.dictionaryId == id) owner ??= field;
        find(field.children);
      }
    }

    find(fields);
    final field = owner;
    final column = field?.column;
    if (field == null || column == null) return;
    final batch = _Batch(this, data, body);
    // the dictionary holds values of the field's own type; a delta adds
    // to the values before it
    final old = isDelta ? _dictionaries[id] : null;
    final sink = old ?? ColumnSink.of(column.nullable);
    final valueField = ArrowField(field.name, true, field.type, field.typeTable,
        -1, 32, field.children, field.unionMode);
    batch.read(valueField, sink);
    _dictionaries[id] = sink;
  }

  void _batch(int header, int body, List<ArrowField> fields,
      Map<ArrowField, ColumnSink> sinkOf) {
    final batch = _Batch(this, header, body);
    for (final field in fields) {
      _visit(batch, field, sinkOf, null);
    }
  }

  /// Reads or skips [field]; [above] marks with 1 the rows where a struct
  /// around it is missing, which are missing here too.
  void _visit(_Batch batch, ArrowField field,
      Map<ArrowField, ColumnSink> sinkOf, Uint8List? above) {
    if (field.isStruct) {
      final (count, nullCount) = batch._node();
      final (validity, validityLength) = batch._buffer();
      var missing = above;
      if (nullCount > 0 && validityLength > 0) {
        missing = above == null ? Uint8List(count) : Uint8List.fromList(above);
        if (missing.length != count) {
          throw FormatException('Struct ${field.path} has the wrong length');
        }
        for (var row = 0; row < count; row++) {
          if (batch.values.u8(validity + (row >> 3)) & (1 << (row & 7)) == 0) {
            missing[row] = 1;
          }
        }
      }
      for (final child in field.children) {
        _visit(batch, child, sinkOf, missing);
      }
      return;
    }
    final sink = sinkOf[field];
    if (sink == null) {
      batch.skip(field);
      return;
    }
    final start = sink.length;
    batch.read(field, sink);
    if (above != null) {
      if (sink.length - start != above.length) {
        throw FormatException('Struct field ${field.path} has the wrong '
            'length');
      }
      sink.markMissing(start, above);
    }
  }
}

/// One record batch being read field by field, in schema order.
final class _Batch {
  final ArrowReader reader;
  final Flat flat; // the metadata
  final int length;
  final int nodes;
  final int variadic; // counts of variadic buffers, per view field
  final int variadicCount;
  // the bytes the buffers are in, the file's own unless the batch was
  // compressed, with where each buffer starts and how long it is
  final Uint8List source;
  final Flat values;
  final Int64List starts;
  final Int64List lengths;
  int node = 0;
  int buffer = 0;
  int view = 0;

  _Batch._(this.reader, this.flat, this.length, this.nodes, this.variadic,
      this.variadicCount, this.source, this.values, this.starts, this.lengths);

  factory _Batch(ArrowReader reader, int header, int body) {
    final flat = reader.flat;
    final (nodes, _) = flat.vectorOf(header, 1);
    final (buffers, count) = flat.vectorOf(header, 2);
    final (variadic, variadicCount) = flat.vectorOf(header, 4);
    if (buffers + 16 * count > reader.bytes.length ||
        nodes + 16 * flat.vectorOf(header, 1).$2 > reader.bytes.length ||
        variadic + 8 * variadicCount > reader.bytes.length) {
      throw const FormatException('An Arrow batch header is damaged');
    }
    final starts = Int64List(count);
    final lengths = Int64List(count);
    for (var i = 0; i < count; i++) {
      starts[i] = body + flat.i64(buffers + 16 * i);
      lengths[i] = flat.i64(buffers + 16 * i + 8);
      if (starts[i] < body ||
          lengths[i] < 0 ||
          starts[i] + lengths[i] > reader.bytes.length) {
        throw const FormatException('An Arrow buffer runs past its body');
      }
    }
    var source = reader.bytes;
    var values = flat;
    final compression = flat.tableOf(header, 3);
    if (compression != 0) {
      source = _decompressed(
          reader.bytes, flat.uint8Of(compression, 0, 0), starts, lengths);
      values = Flat(source);
    }
    return _Batch._(reader, flat, flat.int64Of(header, 0, 0), nodes, variadic,
        variadicCount, source, values, starts, lengths);
  }

  /// Every buffer of a compressed batch decompressed with [codec], 0 for
  /// LZ4 frames and 1 for Zstandard, into one new list, each starting on
  /// a multiple of 8; [starts] and [lengths] are moved to match.
  static Uint8List _decompressed(
      Uint8List bytes, int codec, Int64List starts, Int64List lengths) {
    if (codec != 0 && codec != 1) {
      throw FormatException('Arrow compression codec $codec is not supported');
    }
    final parts = <Uint8List>[];
    var total = 0;
    for (var i = 0; i < starts.length; i++) {
      final start = starts[i];
      final stored = lengths[i];
      Uint8List part;
      if (stored == 0) {
        part = Uint8List(0);
      } else {
        // each buffer starts with its length uncompressed, or -1 when it
        // was left as it is
        if (stored < 8) {
          throw const FormatException('An Arrow buffer is cut short');
        }
        final size = ByteData.sublistView(bytes, start, start + 8)
            .getInt64(0, Endian.little);
        if (size == -1) {
          part = Uint8List.sublistView(bytes, start + 8, start + stored);
        } else if (size < 0 || size > 1 << 31) {
          throw const FormatException('An Arrow buffer is corrupt');
        } else if (codec == 0) {
          part = unlz4Frame(bytes, size, start + 8, start + stored);
        } else {
          part = unzstd(Uint8List.sublistView(bytes, start + 8, start + stored),
              null, size);
          if (part.length != size) {
            throw const FormatException('An Arrow buffer is corrupt');
          }
        }
      }
      parts.add(part);
      total += (part.length + 7) & ~7;
    }
    final out = Uint8List(total);
    var at = 0;
    for (var i = 0; i < parts.length; i++) {
      out.setRange(at, at + parts[i].length, parts[i]);
      starts[i] = at;
      lengths[i] = parts[i].length;
      at += (parts[i].length + 7) & ~7;
    }
    return out;
  }

  /// The next field node: its length and null count.
  (int, int) _node() {
    final at = nodes + 16 * node++;
    final count = flat.i64(at);
    final nullCount = flat.i64(at + 8);
    // every row read takes at least a bit of some buffer
    if (count < 0 ||
        count > 8 * source.length ||
        nullCount < 0 ||
        nullCount > count) {
      throw const FormatException('An Arrow batch has a damaged row count');
    }
    return (count, nullCount);
  }

  /// The next buffer: where it starts in [source], and its byte length.
  (int, int) _buffer() {
    if (buffer >= starts.length) {
      throw const FormatException('An Arrow batch has too few buffers');
    }
    final at = buffer++;
    return (starts[at], lengths[at]);
  }

  int _variadicBuffers() =>
      view < variadicCount ? flat.i64(variadic + 8 * view++) : 0;

  /// Steps over [field] and its children.
  void skip(ArrowField field) {
    node++;
    buffer += switch (field.dictionaryId >= 0 ? arrowInt : field.type) {
      _arrowNull || _arrowRunEnd => 0,
      _arrowStruct || _arrowFixedList => 1,
      arrowBinary ||
      arrowUtf8 ||
      _arrowLargeBinary ||
      arrowLargeUtf8 ||
      _arrowListView ||
      _arrowLargeListView =>
        3,
      _arrowBinaryView || arrowUtf8View => 2 + _variadicBuffers(),
      _arrowUnion => field.unionMode == 1 ? 2 : 1,
      _ => 2,
    };
    if (field.dictionaryId < 0) {
      for (final child in field.children) {
        skip(child);
      }
    }
  }

  /// Reads [field] into [sink].
  void read(ArrowField field, ColumnSink sink) {
    final (count, nullCount) = _node();
    final (validity, validityLength) = _buffer();
    bool missing(int row) =>
        nullCount > 0 &&
        validityLength > 0 &&
        values.u8(validity + (row >> 3)) & (1 << (row & 7)) == 0;
    final t = field.typeTable;

    if (field.dictionaryId >= 0) {
      final (indices, _) = _buffer();
      final dictionary = reader._dictionaries[field.dictionaryId];
      if (dictionary == null) {
        throw FormatException('Column ${field.name} uses a dictionary that '
            'never came');
      }
      final width = field.indexWidth;
      for (var row = 0; row < count; row++) {
        if (missing(row)) {
          sink.addNull();
          continue;
        }
        final index = switch (width) {
          8 => values.u8(indices + row),
          16 => values.u16(indices + row * 2),
          64 => values.i64(indices + row * 8),
          _ => values.u32(indices + row * 4),
        };
        if (index < 0 || index >= dictionary.length) {
          throw FormatException('Column ${field.name} refers to a value its '
              'dictionary lacks');
        }
        sink.addCopy(dictionary, index);
      }
      return;
    }

    // stored as the column stores them: copy whole buffers
    final bits = field.type == arrowInt ? flat.int32Of(t, 0, 0) : 0;
    final signed = field.type == arrowInt && flat.boolOf(t, 1, false);
    final validityAt = nullCount > 0 && validityLength > 0 ? validity : -1;
    final direct = switch ((field.type, sink)) {
      (arrowInt, IntSink()) => bits == 32 && signed,
      (arrowInt, LongSink()) => bits == 64 && signed,
      (arrowFloat, FloatSink()) => flat.int16Of(t, 0, 0) == 1,
      (arrowFloat, DoubleSink()) => flat.int16Of(t, 0, 0) == 2,
      (arrowDate, IntSink()) => flat.int16Of(t, 0, 1) == 0,
      (arrowTimestamp, LongSink()) => flat.int16Of(t, 0, 0) == 2,
      (arrowDuration, LongSink()) => flat.int16Of(t, 0, 1) == 2,
      _ => false,
    };
    if (direct) {
      final (data, _) = _buffer();
      sink.copyStored(source, data, count, validityAt);
      return;
    }
    if (field.type == arrowBool && sink is FlagSink) {
      final (data, _) = _buffer();
      sink.copyBits(source, data, count, validityAt);
      return;
    }
    if ((field.type == arrowUtf8View || field.type == _arrowBinaryView) &&
        sink is TextSink) {
      final (views, _) = _buffer();
      final buffers = [
        for (var i = _variadicBuffers(); i > 0; i--) _buffer().$1,
      ];
      sink.copyViews(source, views, buffers, count, validityAt);
      return;
    }
    if ((field.type == arrowUtf8 || field.type == arrowBinary) &&
        sink is TextSink) {
      final (offsets, offsetsLength) = _buffer();
      final (data, dataLength) = _buffer();
      if (offsetsLength < (count + 1) * 4) {
        throw FormatException('Column ${field.name} has too few offsets');
      }
      sink.copyText(source, offsets, data, dataLength, count, validityAt);
      return;
    }

    switch (field.type) {
      case arrowInt:
        final (data, _) = _buffer();
        final bits = flat.int32Of(t, 0, 0);
        final signed = flat.boolOf(t, 1, false);
        for (var row = 0; row < count; row++) {
          if (missing(row)) {
            sink.addNull();
            continue;
          }
          final value = switch ((bits, signed)) {
            (8, true) => values.data.getInt8(data + row),
            (8, false) => values.u8(data + row),
            (16, true) => values.i16(data + row * 2),
            (16, false) => values.u16(data + row * 2),
            (32, true) => values.i32(data + row * 4),
            (32, false) => values.u32(data + row * 4),
            _ => values.i64(data + row * 8),
          };
          if (bits == 64 && !signed && value < 0) {
            throw FormatException('Column ${field.name} holds a value past '
                'the range of Column.longs');
          }
          _addWhole(sink, value);
        }
      case arrowFloat:
        final (data, _) = _buffer();
        final precision = flat.int16Of(t, 0, 0);
        for (var row = 0; row < count; row++) {
          if (missing(row)) {
            sink.addNull();
            continue;
          }
          final value = switch (precision) {
            0 => halfFloat(values.u16(data + row * 2)),
            1 => values.data.getFloat32(data + row * 4, Endian.little),
            _ => values.data.getFloat64(data + row * 8, Endian.little),
          };
          if (sink is DoubleSink) {
            sink.add(value);
          } else {
            (sink as FloatSink).add(value);
          }
        }
      case arrowBool:
        final (data, _) = _buffer();
        final flags = sink as FlagSink;
        for (var row = 0; row < count; row++) {
          if (missing(row)) {
            sink.addNull();
            continue;
          }
          flags.add(values.u8(data + (row >> 3)) & (1 << (row & 7)) != 0);
        }
      case arrowUtf8 || arrowLargeUtf8 || arrowBinary || _arrowLargeBinary:
        final (offsets, _) = _buffer();
        final (data, dataLength) = _buffer();
        final large =
            field.type == arrowLargeUtf8 || field.type == _arrowLargeBinary;
        final text = sink as TextSink;
        for (var row = 0; row < count; row++) {
          if (missing(row)) {
            sink.addNull();
            continue;
          }
          final start = large
              ? values.i64(offsets + row * 8)
              : values.i32(offsets + row * 4);
          final end = large
              ? values.i64(offsets + row * 8 + 8)
              : values.i32(offsets + row * 4 + 4);
          if (start < 0 || end < start || end > dataLength) {
            throw FormatException(
                'Column ${field.name} has a value past its data');
          }
          text.addBytes(source, data + start, data + end);
        }
      case _arrowFixedBinary:
        final (data, dataLength) = _buffer();
        final width = flat.int32Of(t, 0, 0);
        if (width < 0 || width > 0 && count > dataLength ~/ width) {
          throw FormatException('Column ${field.name} has too few bytes');
        }
        final out = sink as TextSink;
        for (var row = 0; row < count; row++) {
          if (missing(row)) {
            sink.addNull();
            continue;
          }
          out.addBytes(source, data + row * width, data + row * width + width);
        }
      case arrowUtf8View || _arrowBinaryView:
        final (views, _) = _buffer();
        final dataBuffers = [
          for (var i = _variadicBuffers(); i > 0; i--) _buffer().$1,
        ];
        final text = sink as TextSink;
        for (var row = 0; row < count; row++) {
          if (missing(row)) {
            sink.addNull();
            continue;
          }
          final at = views + row * 16;
          final size = values.i32(at);
          final start = size <= 12
              ? at + 4
              : dataBuffers[values.i32(at + 8)] + values.i32(at + 12);
          if (size < 0 || start < 0 || start + size > source.length) {
            throw FormatException(
                'Column ${field.name} has a value past its data');
          }
          text.addBytes(source, start, start + size);
        }
      case arrowDate:
        final (data, _) = _buffer();
        final days = flat.int16Of(t, 0, 1) == 0;
        for (var row = 0; row < count; row++) {
          if (missing(row)) {
            sink.addNull();
            continue;
          }
          (sink as IntSink).add(days
              ? values.i32(data + row * 4)
              : floorDivide(values.i64(data + row * 8), 86400000));
        }
      case arrowTimestamp || arrowDuration || _arrowTime:
        final (data, _) = _buffer();
        // seconds, milliseconds, microseconds or nanoseconds; times of
        // day and durations count milliseconds unless they say otherwise
        final unit = flat.int16Of(t, 0, field.type == arrowTimestamp ? 0 : 1);
        final wide = field.type != _arrowTime || flat.int32Of(t, 1, 32) == 64;
        for (var row = 0; row < count; row++) {
          if (missing(row)) {
            sink.addNull();
            continue;
          }
          final raw =
              wide ? values.i64(data + row * 8) : values.i32(data + row * 4);
          (sink as LongSink).add(switch (unit) {
            0 => raw * 1000000,
            1 => raw * 1000,
            2 => raw,
            _ => floorDivide(raw, 1000),
          });
        }
      case _arrowDecimal:
        final (data, _) = _buffer();
        final scale = flat.int32Of(t, 1, 0);
        final width = flat.int32Of(t, 2, 128) ~/ 8;
        for (var row = 0; row < count; row++) {
          if (missing(row)) {
            sink.addNull();
            continue;
          }
          final at = data + row * width;
          final small = smallWhole(source, at, width, bigEndian: false);
          final big = small == null
              ? bigWhole(source, at, width, bigEndian: false)
              : null;
          switch (sink) {
            case DoubleSink():
              sink.add(small != null
                  ? decimalDouble(small, scale)
                  : bigDecimalDouble(big!, scale));
            case LongSink():
              sink.add(small != null
                  ? decimalLong(small, scale, field.name)
                  : bigDecimalLong(big!, scale, field.name));
            default:
              throw StateError('Decimals fill doubles or longs');
          }
        }
      default:
        throw FormatException('Column ${field.name} has an Arrow type '
            'Vectored cannot read');
    }
  }

  static void _addWhole(ColumnSink sink, int value) {
    switch (sink) {
      case IntSink():
        sink.add(value);
      case LongSink():
        sink.add(value);
      case DoubleSink():
        sink.add(value.toDouble());
      default:
        throw StateError('Not a number column');
    }
  }
}

int floorDivide(int a, int b) => (a - a % b) ~/ b;
