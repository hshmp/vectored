// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';
import 'io/decompress.dart';
import 'io/gzip.dart';
import 'io/read_tuning.dart';
import 'parallel/native.dart' as native;
import 'parallel/pool.dart';
import 'expr.dart';
import 'read_arrow.dart';
import 'read_support.dart';
import 'schema.dart';
import 'data_frame.dart';

// Reading Apache Parquet files with flat columns, and structs as one
// column per field inside them. Data pages of both
// versions are read, in the PLAIN, dictionary, RLE, delta and byte stream
// split encodings, compressed with Snappy, GZIP, LZ4 or Zstandard or not
// at all. Metadata is Thrift, read with [ThriftReader]. The Arrow schema
// Arrow writers embed tells durations apart from plain whole numbers.

/// Reads Parquet [bytes]; see [DataFrame.fromParquet].
DataFrame readParquet(
  Uint8List bytes, {
  List<Column<Object?>>? columns,
  required int chunkSize,
  Iterable<Column<num?>>? tracked,
  WorkerPool? workers,
}) {
  const magic = [0x50, 0x41, 0x52, 0x31]; // PAR1
  bool magicAt(int at) =>
      at >= 0 &&
      at + 4 <= bytes.length &&
      [for (var i = 0; i < 4; i++) bytes[at + i]].join() == magic.join();
  if (bytes.length < 12 || !magicAt(0) || !magicAt(bytes.length - 4)) {
    throw const FormatException('Not a Parquet file');
  }
  final metaLength =
      ByteData.sublistView(bytes, bytes.length - 8).getInt32(0, Endian.little);
  final metaStart = bytes.length - 8 - metaLength;
  if (metaStart < 4) throw const FormatException('Parquet footer is corrupt');
  final meta = ThriftReader(bytes, metaStart).struct();

  final arrowTypes = _embeddedArrowTypes(meta[5]);
  final fields = _parquetFields(meta[2] as List<Object?>? ?? const []);
  for (final field in fields) {
    field.column = field.columnOf(arrowTypes[field.name]);
  }
  final plan = plannedColumns(
    [for (final field in fields) (field.name, field.column, field.onRequest)],
    columns,
    'Parquet',
  );
  if (plan.isEmpty) throw const FormatException('No columns to read');
  final groups = [
    for (final group in meta[4] as List<Object?>? ?? const [])
      group as Map<int, Object?>,
  ];
  for (final group in groups) {
    for (final chunk in group[1] as List<Object?>) {
      if ((chunk as Map<int, Object?>)[1] != null) {
        throw const FormatException(
            'Parquet columns stored in other files are not supported');
      }
    }
  }
  if (workers != null &&
      !workers.isClosed &&
      groups.isNotEmpty &&
      bytes.length >= poolReadThreshold) {
    final parts = _readParquetPooled(bytes, fields, plan, groups, workers);
    if (parts != null) {
      return frameOfParts(parts,
          chunkSize: chunkSize, tracked: tracked, workers: workers);
    }
  }
  var total = 0;
  for (final group in groups) {
    total += group[3] as int;
  }
  final sinks = [
    for (final (_, column) in plan)
      ColumnSink.of(column)..reserve(_reservable(total, bytes))
  ];
  final scratch = _ParquetScratch();
  for (final group in groups) {
    final chunks = group[1] as List<Object?>;
    final rows = group[3] as int;
    for (var p = 0; p < plan.length; p++) {
      final field = fields[plan[p].$1];
      final chunk = chunks[field.leaf] as Map<int, Object?>;
      final before = sinks[p].length;
      _ParquetChunk(
              bytes, field, chunk[3] as Map<int, Object?>, sinks[p], scratch)
          .read();
      if (sinks[p].length - before != rows) {
        throw FormatException('Parquet column ${field.name} holds '
            '${sinks[p].length - before} values in a row group of $rows');
      }
    }
  }
  return frameOfSinks(sinks,
      chunkSize: chunkSize, tracked: tracked, workers: workers);
}

/// Every column of every row group decoded on [pool], one job each: per
/// row group, a sink per planned column; `null` to read on one core
/// instead when a job fails, so one core says what went wrong.
List<List<ColumnSink>>? _readParquetPooled(
    Uint8List bytes,
    List<_ParquetField> fields,
    List<(int, Column<Object?>)> plan,
    List<Map<int, Object?>> groups,
    WorkerPool pool) {
  final length = bytes.length;
  final shared = native.addressOf(bytes) == null
      ? (native.ownedUint8(length, zeroed: false)..setAll(0, bytes))
      : bytes;
  final address = native.addressOf(shared)!;
  final slots = plan.length * exportSlots;
  final table = native.ownedInt64(groups.length * slots);
  final tableAt = native.addressOf(table)!;
  try {
    pool.runAndWait([
      for (var g = 0; g < groups.length; g++)
        for (var p = 0; p < plan.length; p++)
          () {
            final field = fields[plan[p].$1];
            final chunk = (groups[g][1] as List<Object?>)[field.leaf]
                as Map<int, Object?>;
            final meta = chunk[3] as Map<int, Object?>;
            final sink = ColumnSink.of(plan[p].$2)
              ..reserve(_reservable(groups[g][3] as int, bytes));
            // a copy in this isolate's memory: lists in native memory read
            // slower in the decoding loops than the copy costs
            final start = _ParquetChunk.startOf(meta);
            final size = meta[7] as int;
            if (start < 0 || size < 0 || start + size > length) {
              throw StateError('read the chunk on one core to say why');
            }
            final local = Uint8List(size)
              ..setRange(0, size, native.viewUint8(address + start, size));
            _ParquetChunk(local, field, meta, sink, _ParquetScratch(),
                    base: start)
                .read();
            exportSink(sink, native.viewInt64(tableAt, groups.length * slots),
                g * slots + p * exportSlots);
          },
    ], keepAlive: [
      shared,
      table
    ]);
  } on StateError {
    return null;
  }
  final parts = [
    for (var g = 0; g < groups.length; g++)
      [
        for (var p = 0; p < plan.length; p++)
          adoptSink(plan[p].$2, table, g * slots + p * exportSlots),
      ],
  ];
  for (var g = 0; g < groups.length; g++) {
    final rows = groups[g][3] as int;
    for (final sink in parts[g]) {
      if (sink.length != rows) {
        throw FormatException('Parquet column ${sink.column.name} holds '
            '${sink.length} values in a row group of $rows');
      }
    }
  }
  return parts;
}

/// How many of [rows] rows to make room for at once: the count the
/// metadata states, unless it is more than a file of [bytes] could hold
/// values for, as when the file is damaged. Then rows get room as they
/// come.
int _reservable(int rows, Uint8List bytes) =>
    rows < 0 ? 0 : (rows > 8 * bytes.length ? 8 * bytes.length : rows);

/// The Arrow fields of the schema an Arrow writer embedded in the
/// key-value metadata [pairs], by name; empty when there is none.
Map<String, ArrowField> _embeddedArrowTypes(Object? pairs) {
  if (pairs is! List<Object?>) return const {};
  for (final pair in pairs) {
    final entry = pair as Map<int, Object?>;
    final key = entry[1];
    if (key is! Uint8List || utf8.decode(key) != 'ARROW:schema') continue;
    final value = entry[2];
    if (value is! Uint8List) return const {};
    try {
      final schema = base64.decode(utf8.decode(value).trim());
      return {
        for (final field in ArrowReader.leavesOf(ArrowReader(schema).schema()))
          field.path: field,
      };
    } on Object {
      return const {}; // not readable: go by the Parquet types alone
    }
  }
  return const {};
}

/// The leaf columns of a Parquet schema, flat ones with a kind. The
/// fields of a struct are columns of their own, named `struct.field`;
/// lists and maps become one field without a column.
List<_ParquetField> _parquetFields(List<Object?> schema) {
  final fields = <_ParquetField>[];
  var at = 1; // after the root
  var leaf = 0;

  // adds the field at [at] and what is inside it; [definition] counts the
  // optional groups around it
  void add(String prefix, int definition) {
    final element = schema[at] as Map<int, Object?>;
    final name = prefix + _name(element);
    final children = element[5] as int? ?? 0;
    final levels = definition + (element[3] == 1 ? 1 : 0);
    if (children == 0) {
      fields.add(_ParquetField(name, element, leaf++, levels, nested: false));
      at++;
      return;
    }
    final logical = element[10] as Map<int, Object?>?;
    final converted = element[6] as int?;
    final isList = element[3] == 2 ||
        logical?[2] != null ||
        logical?[3] != null ||
        converted == 1 ||
        converted == 2 ||
        converted == 3;
    if (!isList) {
      // a struct: one column per field inside it, named with dots
      at++;
      for (var i = 0; i < children; i++) {
        add('$name.', levels);
      }
      return;
    }
    // a list or map: step over its whole subtree
    var pending = children;
    var leaves = 0;
    at++;
    while (pending > 0) {
      final inner = schema[at++] as Map<int, Object?>;
      final more = inner[5] as int? ?? 0;
      pending += more - 1;
      if (more == 0) leaves++;
    }
    fields.add(_ParquetField(name, element, leaf, levels, nested: true));
    leaf += leaves;
  }

  while (at < schema.length) {
    add('', 0);
  }
  return fields;
}

String _name(Map<int, Object?> element) =>
    utf8.decode(element[4] as Uint8List? ?? Uint8List(0));

// physical types
const int _parquetBoolean = 0;
const int _parquetInt32 = 1;
const int _parquetInt64 = 2;
const int _parquetInt96 = 3;
const int _parquetFloat = 4;
const int _parquetDouble = 5;
const int _parquetBytes = 6;
const int _parquetFixedBytes = 7;

/// A leaf column of a Parquet file.
final class _ParquetField {
  final String name;
  final Map<int, Object?> element;
  final int leaf; // its position among the column chunks
  // the definition level of a present value: how many optional fields,
  // this one and the structs around it, it sits in; 0 when never missing
  final int definition;
  final bool nested;
  Column<Object?>? column;

  // how a stored whole number becomes the column's stored value: times
  // this, divided by [divide] rounding down
  int multiply = 1;
  int divide = 1;
  bool unsigned = false;
  // decimals: their scale, read as doubles or longs only when asked
  int? decimalScale;
  Set<ColumnKind> onRequest = const {};
  // half-precision floats, two bytes each
  bool half = false;

  _ParquetField(this.name, this.element, this.leaf, this.definition,
      {required this.nested});

  int get physical => element[1] as int? ?? -1;
  int get typeLength => element[2] as int? ?? 0;
  bool get optional => definition > 0;
  int? get converted => element[6] as int?;
  Map<int, Object?>? get logical => element[10] as Map<int, Object?>?;

  /// The column this field reads into, or `null` when Vectored has no kind
  /// for it; sets how values convert.
  Column<Object?>? columnOf(ArrowField? arrow) {
    if (nested || element[3] == 2) return null;
    final logical = this.logical;
    final converted = this.converted;
    if (logical?[5] case final Map<int, Object?> decimal) {
      decimalScale = decimal[1] as int? ?? 0;
    } else if (converted == 5) {
      decimalScale = element[7] as int? ?? 0;
    }
    if (decimalScale != null &&
        physical != _parquetBoolean &&
        physical != _parquetFloat &&
        physical != _parquetDouble) {
      // decimals become doubles rounded, or longs when whole: lossy or
      // refusable, so only when asked
      onRequest = const {ColumnKind.doubles, ColumnKind.longs};
      return null;
    }
    decimalScale = null;
    Column<Object?>? column;
    // scales to microseconds: 0 milliseconds, 1 microseconds, 2 nanoseconds
    void unit(int code) {
      if (code == 0) multiply = 1000;
      if (code == 2) divide = 1000;
    }

    int unitCode(Map<int, Object?> type) {
      final units = type[2] as Map<int, Object?>? ?? const {};
      return units.containsKey(1)
          ? 0
          : units.containsKey(3)
              ? 2
              : 1;
    }

    switch (physical) {
      case _parquetBoolean:
        column = Column.bools(name);
      case _parquetInt32:
        if (logical?[5] != null || converted == 5) return null; // decimal
        if (logical?[6] != null || converted == 6) {
          column = Column.dates(name);
        } else if (logical?[7] case final Map<int, Object?> time) {
          unit(unitCode(time));
          column = Column.durations(name);
        } else if (converted == 7) {
          multiply = 1000;
          column = Column.durations(name);
        } else {
          final integer = logical?[10] as Map<int, Object?>?;
          unsigned = integer?[2] == false || converted == 13;
          final bits = integer?[1] as int? ?? (converted == 13 ? 32 : 32);
          column =
              unsigned && bits == 32 ? Column.longs(name) : Column.ints(name);
        }
      case _parquetInt64:
        if (logical?[5] != null || converted == 5) return null;
        if (logical?[8] case final Map<int, Object?> stamp) {
          unit(unitCode(stamp));
          column = Column.dateTimes(name);
        } else if (converted == 9 || converted == 10) {
          if (converted == 9) multiply = 1000;
          column = Column.dateTimes(name);
        } else if (logical?[7] case final Map<int, Object?> time) {
          unit(unitCode(time));
          column = Column.durations(name);
        } else if (converted == 8) {
          column = Column.durations(name);
        } else if (arrow != null && arrow.type == arrowDuration) {
          final code = arrow.unit;
          if (code == 0) multiply = 1000000;
          if (code == 1) multiply = 1000;
          if (code == 3) divide = 1000;
          column = Column.durations(name);
        } else {
          final integer = logical?[10] as Map<int, Object?>?;
          unsigned = integer?[2] == false || converted == 14;
          column = Column.longs(name);
        }
      case _parquetInt96:
        column = Column.dateTimes(name);
      case _parquetFloat:
        column = Column.floats(name);
      case _parquetDouble:
        column = Column.doubles(name);
      case _parquetBytes:
        final text = logical?[1] != null ||
            logical?[4] != null ||
            logical?[12] != null ||
            converted == 0 ||
            converted == 4 ||
            converted == 19 ||
            (arrow != null &&
                (arrow.type == arrowUtf8 ||
                    arrow.type == arrowLargeUtf8 ||
                    arrow.type == arrowUtf8View));
        // without a text annotation the bytes are kept as they are
        column = text ? Column.strings(name) : Column.bytes(name);
      case _parquetFixedBytes:
        if (logical?[15] != null && typeLength == 2) {
          half = true;
          column = Column.floats(name);
        } else {
          column = Column.bytes(name); // ids, hashes, UUIDs
        }
      default:
        return null;
    }
    return optional ? column.nullable : column;
  }
}

/// The buffers a [_ParquetChunk] decodes pages into, kept from page to page
/// and chunk to chunk so that decoding allocates almost nothing: workers
/// share one heap and all pause while it is collected. They only grow, and
/// are Dart lists, not native memory, which the decoding loops read slower.
final class _ParquetScratch {
  Uint8List page = Uint8List(0); // a data page, decompressed
  Uint8List dictionaryPage = Uint8List(0); // the dictionary page, likewise
  Uint8List levels = Uint8List(0); // 1 for each present row
  Uint8List joined = Uint8List(0); // values put back together
  Int32List words = Int32List(0); // run-length values: levels, indices
  Int64List deltas = Int64List(0);
  Int64List moreDeltas = Int64List(0);
  final values = _PageValues();
  final dictionary = _PageValues();

  static int _size(int needed) {
    var size = 1024;
    while (size < needed) {
      size *= 2;
    }
    return size;
  }

  static Uint8List bytes(Uint8List list, int needed) =>
      list.length >= needed ? list : Uint8List(_size(needed));

  static Int32List ints(Int32List list, int needed) =>
      list.length >= needed ? list : Int32List(_size(needed));

  static Int64List longs(Int64List list, int needed) =>
      list.length >= needed ? list : Int64List(_size(needed));

  static Float64List doubles(Float64List list, int needed) =>
      list.length >= needed ? list : Float64List(_size(needed));
}

const int _pageNone = 0;
const int _pageWholes = 1;
const int _pageDecimals = 2;
const int _pageRanges = 3;

/// Decoded values of one page: the first [count] of whole numbers,
/// decimals, or byte ranges, by [kind]. The lists are reused, so they are
/// usually longer than [count].
final class _PageValues {
  int kind = _pageNone;
  int count = 0;
  Int64List whole = Int64List(0);
  Float64List decimal = Float64List(0);
  // byte arrays: where each value starts and ends in [source]
  Uint8List source = Uint8List(0);
  Int32List starts = Int32List(0);
  Int32List ends = Int32List(0);

  /// Room for [count] whole numbers.
  Int64List wholes(int count) {
    kind = _pageWholes;
    this.count = count;
    return whole = _ParquetScratch.longs(whole, count);
  }

  /// Room for [count] decimals.
  Float64List decimals(int count) {
    kind = _pageDecimals;
    this.count = count;
    return decimal = _ParquetScratch.doubles(decimal, count);
  }

  /// Room for [count] ranges of [source]; fill [starts] and [ends].
  void ranges(Uint8List source, int count) {
    kind = _pageRanges;
    this.count = count;
    this.source = source;
    starts = _ParquetScratch.ints(starts, count);
    ends = _ParquetScratch.ints(ends, count);
  }
}

/// The little-endian 32-bit whole number at `data[at]`.
@pragma('vm:prefer-inline')
int _int32At(Uint8List data, int at) => (data[at] |
        (data[at + 1] << 8) |
        (data[at + 2] << 16) |
        (data[at + 3] << 24))
    .toSigned(32);

/// One column chunk being read page by page into a sink.
final class _ParquetChunk {
  final Uint8List bytes;
  final _ParquetField field;
  final Map<int, Object?> meta;
  final ColumnSink sink;
  final _ParquetScratch scratch;
  // where `bytes[0]` is in the file: workers read their own copy of a
  // column chunk, which starts at its first page
  final int base;
  bool _hasDictionary = false;
  int _present = 0; // rows present on the page, set by [_levels]

  _ParquetChunk(this.bytes, this.field, this.meta, this.sink, this.scratch,
      {this.base = 0});

  /// Where the chunk's first page starts in the file.
  static int startOf(Map<int, Object?> meta) {
    final dataOffset = meta[9] as int;
    final dictionaryOffset = meta[11] as int?;
    return dictionaryOffset != null &&
            dictionaryOffset > 0 &&
            dictionaryOffset < dataOffset
        ? dictionaryOffset
        : dataOffset;
  }

  int get codec => meta[4] as int? ?? 0;

  Never _fail(String message) =>
      throw FormatException('Parquet column ${field.name}: $message');

  /// `bytes[start, end)` uncompressed, [size] bytes long: a view of
  /// [bytes], or of [into] when it had to be decompressed.
  Uint8List _uncompressed(int start, int end, int size, Uint8List into) {
    switch (codec) {
      case 0:
        return Uint8List.sublistView(bytes, start, end);
      case 1:
        return unsnappy(bytes, start, end, into);
      case 2:
        return gunzip(Uint8List.sublistView(bytes, start, end));
      case 6:
        return unzstd(Uint8List.sublistView(bytes, start, end), into, size);
      case 7:
        return unlz4(bytes, size, start, end, into);
      default:
        _fail('the ${const {
              3: 'LZO',
              4: 'Brotli',
              5: 'Hadoop LZ4',
            }[codec] ?? 'unknown'} codec is not supported');
    }
  }

  void read() {
    final total = meta[5] as int;
    final scratch = this.scratch;
    var at = startOf(meta) - base;
    var read = 0;
    // a page's row count, checked: never negative, never past the rows
    // the chunk has left
    int rowsOf(Object? count) {
      if (count is! int || count < 0 || count > total - read) {
        _fail('a page header is corrupt');
      }
      return count;
    }

    while (read < total) {
      final reader = ThriftReader(bytes, at);
      final header = reader.struct();
      at = reader.at;
      final type = header[1] as int;
      final size = header[2] as int;
      final compressed = header[3] as int;
      final end = at + compressed;
      if (size < 0 || compressed < 0 || size > 1 << 31) {
        _fail('a page header is corrupt');
      }
      if (end > bytes.length) _fail('a page is cut short');
      switch (type) {
        case 2:
          final page = header[7] as Map<int, Object?>;
          final data = _uncompressed(
              at,
              end,
              size,
              scratch.dictionaryPage =
                  _ParquetScratch.bytes(scratch.dictionaryPage, size));
          final entries = page[1];
          if (entries is! int || entries < 0 || entries > data.length * 8) {
            _fail('a dictionary page header is corrupt');
          }
          _plain(data, 0, data.length, entries, scratch.dictionary);
          _hasDictionary = true;
        case 0:
          final page = header[5] as Map<int, Object?>;
          final count = rowsOf(page[1]);
          final data = _uncompressed(at, end, size,
              scratch.page = _ParquetScratch.bytes(scratch.page, size));
          var position = 0;
          Uint8List? levels;
          if (field.optional) {
            if (data.length < 4) _fail('a page is cut short');
            final length = _int32At(data, 0);
            if (length < 0 || length > data.length - 4) {
              _fail('its levels run past their page');
            }
            levels = _levels(data, 4, 4 + length, count);
            position = 4 + length;
          }
          _page(page[2] as int, data, position, data.length, count, levels);
          read += count;
        case 3:
          final page = header[8] as Map<int, Object?>;
          final count = rowsOf(page[1]);
          final definition = page[5] as int;
          final repetition = page[6] as int;
          if (definition < 0 ||
              repetition < 0 ||
              definition + repetition > compressed ||
              definition + repetition > size) {
            _fail('its levels run past their page');
          }
          final isCompressed = page[7] as bool? ?? true;
          final levels = field.optional
              ? _levels(
                  bytes, at + repetition, at + repetition + definition, count)
              : null;
          final valuesStart = at + repetition + definition;
          final valuesSize = size - repetition - definition;
          final data = isCompressed
              ? _uncompressed(
                  valuesStart,
                  end,
                  valuesSize,
                  scratch.page =
                      _ParquetScratch.bytes(scratch.page, valuesSize))
              : Uint8List.sublistView(bytes, valuesStart, end);
          _page(page[4] as int, data, 0, data.length, count, levels);
          read += count;
        default:
          break; // index pages hold nothing to read
      }
      at = end;
    }
  }

  /// The [count] definition levels in `data[start, end)`, 1 where a row is
  /// present.
  Uint8List _levels(Uint8List data, int start, int end, int count) {
    final levels =
        scratch.levels = _ParquetScratch.bytes(scratch.levels, count);
    final definition = field.definition;
    if (definition == 1) {
      _present = _flags(data, start, end, count, levels);
      return levels;
    }
    // inside optional structs: present only at the deepest level
    final words = scratch.words = _ParquetScratch.ints(scratch.words, count);
    _hybrid(data, start, end, definition.bitLength, count, words);
    var present = 0;
    for (var i = 0; i < count; i++) {
      final here = words[i] == definition ? 1 : 0;
      levels[i] = here;
      present += here;
    }
    _present = present;
    return levels;
  }

  /// Decodes a data page of [count] rows and adds them to the sink;
  /// [levels] marks present rows with 1, or is `null` when all are.
  void _page(int encoding, Uint8List data, int start, int end, int count,
      Uint8List? levels) {
    var present = count;
    if (levels != null) {
      present = _present;
      if (present == count) levels = null; // every row is there
    }
    final values = scratch.values;
    switch (encoding) {
      case 0:
        _plain(data, start, end, present, values);
      case 2 || 8:
        _fromDictionary(data, start, end, present, values);
      case 3:
        _runLengthFlags(data, start, end, present, values);
      case 5:
        _deltaWhole(data, start, present, values);
      case 6:
        _deltaLengths(data, start, present, values);
      case 7:
        _deltaBytes(data, start, end, present, values);
      case 9:
        _byteStreamSplit(data, start, end, present, values);
      default:
        _fail('encoding $encoding is not supported');
    }
    if (values.count < present) _fail('a page holds too few values');
    _emit(values, levels, count);
  }

  /// Adds the [count] rows of a decoded page to the sink.
  void _emit(_PageValues values, Uint8List? levels, int count) {
    final sink = this.sink;
    if (field.decimalScale != null || field.half) {
      _convert(values);
    }
    switch (values.kind) {
      case _pageWholes:
        final whole = values.whole;
        final unsigned = field.unsigned;
        final multiply = field.multiply;
        final divide = field.divide;
        if (unsigned || multiply != 1 || divide != 1) {
          final int32 = field.physical == _parquetInt32;
          for (var i = 0; i < values.count; i++) {
            var value = whole[i];
            if (unsigned) {
              if (int32) {
                value &= 0xFFFFFFFF;
              } else if (value < 0) {
                _fail('a value is past the range of Column.longs');
              }
            }
            if (multiply != 1) value *= multiply;
            if (divide != 1) value = floorDivide(value, divide);
            whole[i] = value;
          }
        }
        switch (sink) {
          case IntSink():
            sink.addWholes(whole, levels, count);
          case LongSink():
            sink.addWholes(whole, levels, count);
          case FlagSink():
            sink.addWholes(whole, levels, count);
          case DoubleSink():
            sink.addWholes(whole, levels, count);
          default:
            _fail('whole numbers cannot fill ${sink.column.kind.label}');
        }
      case _pageDecimals:
        switch (sink) {
          case DoubleSink():
            sink.addDecimals(values.decimal, levels, count);
          case FloatSink():
            sink.addDecimals(values.decimal, levels, count);
          default:
            _fail('decimals cannot fill ${sink.column.kind.label}');
        }
      default:
        (sink as TextSink).addRanges(
            values.source, values.starts, values.ends, levels, count);
    }
  }

  /// Turns decimals into doubles or whole numbers, as the sink holds,
  /// and half floats into decimals.
  void _convert(_PageValues values) {
    final count = values.count;
    if (field.half) {
      final source = values.source;
      final starts = values.starts;
      final decimal = values.decimals(count);
      for (var i = 0; i < count; i++) {
        final at = starts[i];
        decimal[i] = halfFloat(source[at] | (source[at + 1] << 8));
      }
      return;
    }
    final scale = field.decimalScale!;
    final name = field.name;
    final toDoubles = sink is DoubleSink;
    if (values.kind == _pageWholes) {
      final whole = values.whole;
      if (toDoubles) {
        final decimal = values.decimals(count);
        for (var i = 0; i < count; i++) {
          decimal[i] = decimalDouble(whole[i], scale);
        }
      } else {
        for (var i = 0; i < count; i++) {
          whole[i] = decimalLong(whole[i], scale, name);
        }
      }
      return;
    }
    // big-endian two's complement bytes
    final source = values.source;
    final starts = values.starts;
    final ends = values.ends;
    if (toDoubles) {
      final decimal = values.decimals(count);
      for (var i = 0; i < count; i++) {
        final width = ends[i] - starts[i];
        final small = smallWhole(source, starts[i], width, bigEndian: true);
        decimal[i] = small != null
            ? decimalDouble(small, scale)
            : bigDecimalDouble(
                bigWhole(source, starts[i], width, bigEndian: true), scale);
      }
    } else {
      final whole = values.wholes(count);
      for (var i = 0; i < count; i++) {
        final width = ends[i] - starts[i];
        final small = smallWhole(source, starts[i], width, bigEndian: true);
        whole[i] = small != null
            ? decimalLong(small, scale, name)
            : bigDecimalLong(
                bigWhole(source, starts[i], width, bigEndian: true),
                scale,
                name);
      }
    }
  }

  int _width() => switch (field.physical) {
        _parquetBoolean => 0,
        _parquetInt32 || _parquetFloat => 4,
        _parquetInt64 || _parquetDouble => 8,
        _parquetInt96 => 12,
        _parquetFixedBytes => field.typeLength,
        _ => -1,
      };

  /// [count] values in PLAIN encoding, into [out].
  @pragma('vm:unsafe:no-bounds-checks')
  void _plain(Uint8List data, int start, int end, int count, _PageValues out) {
    final width = _width();
    if (width > 0 && start + count * width > end) {
      _fail('a page holds too few values');
    }
    final view = ByteData.sublistView(data);
    switch (field.physical) {
      case _parquetBoolean:
        if (start + ((count + 7) >> 3) > end) {
          _fail('a page holds too few values');
        }
        final whole = out.wholes(count);
        for (var i = 0; i < count; i++) {
          whole[i] = (data[start + (i >> 3)] >> (i & 7)) & 1;
        }
      case _parquetInt32:
        final whole = out.wholes(count);
        for (var i = 0; i < count; i++) {
          whole[i] = view.getInt32(start + i * 4, Endian.little);
        }
      case _parquetInt64:
        final whole = out.wholes(count);
        for (var i = 0; i < count; i++) {
          whole[i] = view.getInt64(start + i * 8, Endian.little);
        }
      case _parquetInt96:
        // nanoseconds of the day, then the Julian day
        final whole = out.wholes(count);
        for (var i = 0; i < count; i++) {
          final at = start + i * 12;
          final nanos = view.getInt64(at, Endian.little);
          final day = view.getInt32(at + 8, Endian.little);
          whole[i] = (day - 2440588) * Duration.microsecondsPerDay +
              floorDivide(nanos, 1000);
        }
      case _parquetFloat:
        final decimal = out.decimals(count);
        for (var i = 0; i < count; i++) {
          decimal[i] = view.getFloat32(start + i * 4, Endian.little);
        }
      case _parquetDouble:
        final decimal = out.decimals(count);
        for (var i = 0; i < count; i++) {
          decimal[i] = view.getFloat64(start + i * 8, Endian.little);
        }
      case _parquetBytes:
        out.ranges(data, count);
        final starts = out.starts;
        final ends = out.ends;
        var at = start;
        for (var i = 0; i < count; i++) {
          if (at + 4 > end) _fail('a page holds too few values');
          final length = _int32At(data, at);
          if (length < 0 || at + 4 + length > end) {
            _fail('a value runs past its page');
          }
          starts[i] = at + 4;
          ends[i] = at += 4 + length;
        }
      case _parquetFixedBytes:
        out.ranges(data, count);
        final starts = out.starts;
        final ends = out.ends;
        if (width < 0 || start + count * width > end) {
          _fail('a page holds too few values');
        }
        for (var i = 0; i < count; i++) {
          starts[i] = start + i * width;
          ends[i] = start + (i + 1) * width;
        }
      default:
        _fail('its physical type is not supported');
    }
  }

  /// [count] values looked up in the dictionary, into [out].
  @pragma('vm:unsafe:no-bounds-checks')
  void _fromDictionary(
      Uint8List data, int start, int end, int count, _PageValues out) {
    if (!_hasDictionary) _fail('a page needs a dictionary that never came');
    if (start >= end) _fail('a page is cut short');
    final dictionary = scratch.dictionary;
    final size = dictionary.count;
    final indices = scratch.words = _ParquetScratch.ints(scratch.words, count);
    _hybrid(data, start + 1, end, data[start], count, indices);
    for (var i = 0; i < count; i++) {
      final index = indices[i];
      if (index < 0 || index >= size) _fail('a value is not in the dictionary');
    }
    switch (dictionary.kind) {
      case _pageWholes:
        final from = dictionary.whole;
        final to = out.wholes(count);
        for (var i = 0; i < count; i++) {
          to[i] = from[indices[i]];
        }
      case _pageDecimals:
        final from = dictionary.decimal;
        final to = out.decimals(count);
        for (var i = 0; i < count; i++) {
          to[i] = from[indices[i]];
        }
      default:
        out.ranges(dictionary.source, count);
        final fromStarts = dictionary.starts;
        final fromEnds = dictionary.ends;
        final starts = out.starts;
        final ends = out.ends;
        for (var i = 0; i < count; i++) {
          final index = indices[i];
          starts[i] = fromStarts[index];
          ends[i] = fromEnds[index];
        }
    }
  }

  /// [count] flags in RLE encoding, after their 4-byte length, into [out].
  void _runLengthFlags(
      Uint8List data, int start, int end, int count, _PageValues out) {
    if (start + 4 > end) _fail('a page is cut short');
    final length = _int32At(data, start);
    final flags = scratch.joined = _ParquetScratch.bytes(scratch.joined, count);
    _flags(data, start + 4, start + 4 + length, count, flags);
    final whole = out.wholes(count);
    for (var i = 0; i < count; i++) {
      whole[i] = flags[i];
    }
  }

  /// [count] whole numbers in DELTA_BINARY_PACKED encoding, into [out].
  void _deltaWhole(Uint8List data, int start, int count, _PageValues out) {
    final (values, _, total) = _deltaPacked(data, start, count, out.whole);
    out.whole = values;
    out.kind = _pageWholes;
    out.count = total < count ? total : count;
    if (field.physical == _parquetInt32) {
      for (var i = 0; i < out.count; i++) {
        values[i] = values[i].toSigned(32);
      }
    }
  }

  /// [count] byte arrays in DELTA_LENGTH_BYTE_ARRAY encoding at [start],
  /// into [out]; where they end.
  int _deltaLengths(Uint8List data, int start, int count, _PageValues out) {
    final (lengths, at, total) =
        _deltaPacked(data, start, count, scratch.deltas);
    scratch.deltas = lengths;
    if (total < count) _fail('a page holds too few values');
    out.ranges(data, count);
    final starts = out.starts;
    final ends = out.ends;
    var position = at;
    for (var i = 0; i < count; i++) {
      final length = lengths[i];
      if (length < 0 || position + length > data.length) {
        _fail('a value runs past its page');
      }
      starts[i] = position;
      ends[i] = position += length;
    }
    return position;
  }

  /// [count] byte arrays in DELTA_BYTE_ARRAY encoding, into [out]: each
  /// shares a prefix with the one before.
  @pragma('vm:unsafe:no-bounds-checks')
  void _deltaBytes(
      Uint8List data, int start, int end, int count, _PageValues out) {
    final (prefixes, at, total) =
        _deltaPacked(data, start, count, scratch.moreDeltas);
    scratch.moreDeltas = prefixes;
    if (total < count) _fail('a page holds too few values');
    _deltaLengths(data, at, count, out); // the suffixes
    final suffixStarts = out.starts;
    final suffixEnds = out.ends;
    var bytes = 0;
    for (var i = 0; i < count; i++) {
      final prefix = prefixes[i];
      if (prefix < 0 || (i == 0 ? prefix > 0 : prefix > bytes)) {
        _fail('a value shares more than the one before');
      }
      bytes = prefix + suffixEnds[i] - suffixStarts[i];
    }
    var joined = scratch.joined;
    var used = 0;
    var previous = 0;
    for (var i = 0; i < count; i++) {
      final prefix = prefixes[i];
      final from = suffixStarts[i];
      final suffix = suffixEnds[i] - from;
      if (used + prefix + suffix > joined.length) {
        final grown =
            _ParquetScratch.bytes(Uint8List(0), (used + prefix + suffix) * 2);
        grown.setRange(0, used, joined);
        joined = scratch.joined = grown;
      }
      joined.setRange(used, used + prefix, joined, previous);
      joined.setRange(used + prefix, used + prefix + suffix, data, from);
      // the suffix ranges become the joined values, in place
      previous = used;
      suffixStarts[i] = used;
      used += prefix + suffix;
      suffixEnds[i] = used;
    }
    out.source = joined;
  }

  /// [count] fixed-width values in BYTE_STREAM_SPLIT encoding, into [out].
  @pragma('vm:unsafe:no-bounds-checks')
  void _byteStreamSplit(
      Uint8List data, int start, int end, int count, _PageValues out) {
    final width = _width();
    if (width <= 0) _fail('byte stream split needs fixed-width values');
    if (start + count * width > end) _fail('a page holds too few values');
    final joined =
        scratch.joined = _ParquetScratch.bytes(scratch.joined, count * width);
    for (var b = 0; b < width; b++) {
      final stream = start + b * count;
      for (var i = 0; i < count; i++) {
        joined[i * width + b] = data[stream + i];
      }
    }
    _plain(joined, 0, count * width, count, out);
  }
}

/// Values in DELTA_BINARY_PACKED encoding at [start], written into
/// [into] or a longer list when it is too short: that list, where the
/// encoding ends, and how many values it holds.
@pragma('vm:unsafe:no-bounds-checks')
(Int64List, int, int) _deltaPacked(
    Uint8List data, int start, int count, Int64List into) {
  var at = start;
  int varint() {
    var value = 0;
    var shift = 0;
    while (true) {
      if (at >= data.length) {
        throw const FormatException('Parquet delta data is cut short');
      }
      final byte = data[at++];
      value |= (byte & 0x7F) << shift;
      if (byte < 0x80) return value;
      shift += 7;
    }
  }

  int zigzag() {
    final value = varint();
    return (value >>> 1) ^ -(value & 1);
  }

  final blockSize = varint();
  final miniblocks = varint();
  final total = varint();
  var value = zigzag();
  // a page of [count] values holds no more than that
  if (miniblocks <= 0 ||
      blockSize % miniblocks != 0 ||
      total < 0 ||
      total > count) {
    throw const FormatException('Parquet delta data is corrupt');
  }
  final perMiniblock = blockSize ~/ miniblocks;
  final out = _ParquetScratch.longs(into, total);
  if (total > 0) out[0] = value;
  var produced = 1;
  while (produced < total) {
    final minDelta = zigzag();
    final widthsAt = at;
    at += miniblocks;
    for (var m = 0; m < miniblocks && produced < total; m++) {
      if (widthsAt + m >= data.length) {
        throw const FormatException('Parquet delta data is cut short');
      }
      final width = data[widthsAt + m];
      if (width > 64) {
        throw const FormatException('Parquet delta data is corrupt');
      }
      final take =
          total - produced < perMiniblock ? total - produced : perMiniblock;
      if (width <= 56) {
        // bits gathered a byte at a time into one whole number
        final mask = (1 << width) - 1;
        var buffer = 0;
        var bits = 0;
        var byte = at;
        for (var i = 0; i < take; i++) {
          while (bits < width) {
            buffer |= (byte < data.length ? data[byte] : 0) << bits;
            byte++;
            bits += 8;
          }
          value += minDelta + (buffer & mask);
          buffer >>>= width;
          bits -= width;
          out[produced++] = value;
        }
      } else {
        final reader = _BitReader(data, at);
        for (var i = 0; i < take; i++) {
          value += minDelta + reader.read(width);
          out[produced++] = value;
        }
      }
      at += (perMiniblock * width + 7) >> 3;
    }
  }
  return (out, at, total);
}

/// Reads little-endian bit-packed values.
final class _BitReader {
  final Uint8List data;
  int bit;

  _BitReader(this.data, int byte) : bit = byte * 8;

  int read(int width) {
    if (width == 0) return 0;
    var value = 0;
    var got = 0;
    while (got < width) {
      final byte = bit >> 3;
      final offset = bit & 7;
      final take = 8 - offset < width - got ? 8 - offset : width - got;
      final bits =
          byte < data.length ? (data[byte] >> offset) & ((1 << take) - 1) : 0;
      value |= bits << got;
      got += take;
      bit += take;
    }
    return value;
  }
}

/// [count] one-bit values in the RLE / bit-packed hybrid encoding in
/// `data[start, end)`, written into [out] as bytes; how many are 1. For
/// definition levels and flags.
@pragma('vm:unsafe:no-bounds-checks')
int _flags(Uint8List data, int start, int end, int count, Uint8List out) {
  if (end > data.length || count > out.length) {
    throw const FormatException('Parquet run-length data is corrupt');
  }
  var at = start;
  var produced = 0;
  var ones = 0;
  while (produced < count) {
    var header = 0;
    var shift = 0;
    while (true) {
      if (at >= end) {
        throw const FormatException('Parquet run-length data is cut short');
      }
      final byte = data[at++];
      header |= (byte & 0x7F) << shift;
      if (byte < 0x80) break;
      shift += 7;
      if (shift > 28) {
        throw const FormatException('Parquet run-length data is corrupt');
      }
    }
    // a run or group count of 0 would never move on
    if (header >> 1 == 0) {
      throw const FormatException('Parquet run-length data is corrupt');
    }
    if (header & 1 == 0) {
      // a run of one repeated value
      if (at >= end) {
        throw const FormatException('Parquet run-length data is cut short');
      }
      final value = data[at++] & 1;
      final run = header >> 1;
      final stop = produced + run < count ? produced + run : count;
      out.fillRange(produced, stop, value);
      if (value == 1) ones += stop - produced;
      produced = stop;
    } else {
      // groups of eight values, one byte each
      final groups = header >> 1;
      if (at + groups > end) {
        throw const FormatException('Parquet run-length data is cut short');
      }
      for (var g = 0; g < groups && produced < count; g++) {
        final byte = data[at + g];
        if (byte == 0xFF && produced + 8 <= count) {
          out.fillRange(produced, produced + 8, 1);
          produced += 8;
          ones += 8;
          continue;
        }
        for (var b = 0; b < 8 && produced < count; b++) {
          final bit = (byte >> b) & 1;
          out[produced++] = bit;
          ones += bit;
        }
      }
      at += groups;
    }
  }
  return ones;
}

/// [count] values of [width] bits in the RLE / bit-packed hybrid encoding
/// in `data[start, end)`, written into [out]; for dictionary indices.
@pragma('vm:unsafe:no-bounds-checks')
void _hybrid(
    Uint8List data, int start, int end, int width, int count, Int32List out) {
  if (width > 32 || end > data.length) {
    throw const FormatException('Parquet run-length data is corrupt');
  }
  var at = start;
  var produced = 0;
  final valueBytes = (width + 7) >> 3;
  final mask = (1 << width) - 1;
  while (produced < count) {
    if (at >= end) {
      throw const FormatException('Parquet run-length data is cut short');
    }
    var header = 0;
    var shift = 0;
    while (true) {
      if (at >= end) {
        throw const FormatException('Parquet run-length data is cut short');
      }
      final byte = data[at++];
      header |= (byte & 0x7F) << shift;
      if (byte < 0x80) break;
      shift += 7;
      if (shift > 28) {
        throw const FormatException('Parquet run-length data is corrupt');
      }
    }
    // a run or group count of 0 would never move on
    if (header >> 1 == 0) {
      throw const FormatException('Parquet run-length data is corrupt');
    }
    if (header & 1 == 0) {
      // a run of one repeated value
      final run = header >> 1;
      if (at + valueBytes > end) {
        throw const FormatException('Parquet run-length data is cut short');
      }
      var value = 0;
      for (var i = 0; i < valueBytes; i++) {
        value |= data[at++] << (8 * i);
      }
      final stop = produced + run < count ? produced + run : count;
      out.fillRange(produced, stop, value.toSigned(32));
      produced = stop;
    } else {
      // groups of eight bit-packed values, gathered a byte at a time
      final values = (header >> 1) * 8;
      final bytes = (values * width + 7) >> 3;
      final take = count - produced < values ? count - produced : values;
      var buffer = 0;
      var bits = 0;
      var byte = at;
      for (var i = 0; i < take; i++) {
        while (bits < width) {
          buffer |= (byte < end ? data[byte] : 0) << bits;
          byte++;
          bits += 8;
        }
        out[produced++] = (buffer & mask).toSigned(32);
        buffer >>>= width;
        bits -= width;
      }
      at += bytes;
    }
  }
}
