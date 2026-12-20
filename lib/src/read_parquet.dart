part of 'data_frame.dart';

// Reading Apache Parquet files with flat columns. Data pages of both
// versions are read, in the PLAIN, dictionary, RLE, delta and byte stream
// split encodings, compressed with Snappy, GZIP, LZ4 or Zstandard or not
// at all. Metadata is Thrift, read with [ThriftReader]. The Arrow schema
// Arrow writers embed tells durations apart from plain whole numbers.

/// Reads Parquet [bytes]; see [DataFrame.fromParquet].
DataFrame _readParquet(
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
  final plan = _plannedColumns(
    [for (final field in fields) (field.name, field.column)],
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
      bytes.length >= poolReadThreshold &&
      _worthPooling(groups)) {
    final parts = _readParquetPooled(bytes, fields, plan, groups, workers);
    if (parts != null) {
      return _frameOfParts(parts,
          chunkSize: chunkSize, tracked: tracked, workers: workers);
    }
  }
  final sinks = [for (final (_, column) in plan) _ColumnSink.of(column)];
  for (final group in groups) {
    final rowGroup = group;
    final chunks = rowGroup[1] as List<Object?>;
    final rows = rowGroup[3] as int;
    for (var p = 0; p < plan.length; p++) {
      final field = fields[plan[p].$1];
      final chunk = chunks[field.leaf] as Map<int, Object?>;
      final before = sinks[p].length;
      _ParquetChunk(bytes, field, chunk[3] as Map<int, Object?>, sinks[p])
          .read();
      if (sinks[p].length - before != rows) {
        throw FormatException('Parquet column ${field.name} holds '
            '${sinks[p].length - before} values in a row group of $rows');
      }
    }
  }
  return _frameOfSinks(sinks,
      chunkSize: chunkSize, tracked: tracked, workers: workers);
}

/// Whether decoding [groups] on a pool repays its cost. Decoding
/// allocates, and workers share one heap that pauses them all to collect,
/// so only the heavy decompression of Zstandard and GZIP outweighs it.
bool _worthPooling(List<Map<int, Object?>> groups) {
  for (final chunk in groups.first[1] as List<Object?>) {
    final meta = (chunk as Map<int, Object?>)[3] as Map<int, Object?>?;
    final codec = meta?[4] as int? ?? 0;
    if (codec == 2 || codec == 6) return true;
  }
  return false;
}

/// Every column of every row group decoded on [pool], one job each: per
/// row group, a sink per planned column; `null` to read on one core
/// instead when a job fails, so one core says what went wrong.
List<List<_ColumnSink>>? _readParquetPooled(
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
  final slots = plan.length * _exportSlots;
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
            final sink = _ColumnSink.of(plan[p].$2);
            _ParquetChunk(native.viewUint8(address, length), field,
                    chunk[3] as Map<int, Object?>, sink)
                .read();
            _exportSink(sink, native.viewInt64(tableAt, groups.length * slots),
                g * slots + p * _exportSlots);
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
          _adoptSink(plan[p].$2, table, g * slots + p * _exportSlots),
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

/// The Arrow fields of the schema an Arrow writer embedded in the
/// key-value metadata [pairs], by name; empty when there is none.
Map<String, _ArrowField> _embeddedArrowTypes(Object? pairs) {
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
        for (final field in _ArrowReader(schema).schema()) field.name: field,
      };
    } on Object {
      return const {}; // not readable: go by the Parquet types alone
    }
  }
  return const {};
}

/// The leaf columns of a Parquet schema, flat ones with a kind; nested
/// groups become one field without a column.
List<_ParquetField> _parquetFields(List<Object?> schema) {
  final fields = <_ParquetField>[];
  var at = 1; // after the root
  var leaf = 0;
  while (at < schema.length) {
    final element = schema[at] as Map<int, Object?>;
    final children = element[5] as int? ?? 0;
    if (children > 0) {
      // a nested group: step over its whole subtree
      var pending = children;
      var leaves = 0;
      at++;
      while (pending > 0) {
        final inner = schema[at++] as Map<int, Object?>;
        final more = inner[5] as int? ?? 0;
        pending += more - 1;
        if (more == 0) leaves++;
      }
      fields.add(_ParquetField(_name(element), element, leaf, nested: true));
      leaf += leaves;
      continue;
    }
    fields.add(_ParquetField(_name(element), element, leaf++, nested: false));
    at++;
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
  final bool nested;
  Column<Object?>? column;

  // how a stored whole number becomes the column's stored value: times
  // this, divided by [divide] rounding down
  int multiply = 1;
  int divide = 1;
  bool unsigned = false;

  _ParquetField(this.name, this.element, this.leaf, {required this.nested});

  int get physical => element[1] as int? ?? -1;
  int get typeLength => element[2] as int? ?? 0;
  bool get optional => element[3] == 1;
  int? get converted => element[6] as int?;
  Map<int, Object?>? get logical => element[10] as Map<int, Object?>?;

  /// The column this field reads into, or `null` when Vectored has no kind
  /// for it; sets how values convert.
  Column<Object?>? columnOf(_ArrowField? arrow) {
    if (nested || element[3] == 2) return null;
    final logical = this.logical;
    final converted = this.converted;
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
        } else if (arrow != null && arrow.type == _arrowDuration) {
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
                (arrow.type == _arrowUtf8 ||
                    arrow.type == _arrowLargeUtf8 ||
                    arrow.type == _arrowUtf8View));
        if (!text) return null;
        column = Column.strings(name);
      default:
        return null;
    }
    return optional ? column.nullable : column;
  }
}

/// Decoded values of one page: whole numbers, decimals, or byte ranges.
final class _PageValues {
  Int64List? whole;
  Float64List? decimal;
  // byte arrays: where each value starts and ends in [source]
  Uint8List? source;
  Int32List? starts;
  Int32List? ends;

  int get length => whole?.length ?? decimal?.length ?? starts?.length ?? 0;
}

/// One column chunk being read page by page into a sink.
final class _ParquetChunk {
  final Uint8List bytes;
  final _ParquetField field;
  final Map<int, Object?> meta;
  final _ColumnSink sink;
  _PageValues? dictionary;

  _ParquetChunk(this.bytes, this.field, this.meta, this.sink);

  int get codec => meta[4] as int? ?? 0;

  Never _fail(String message) =>
      throw FormatException('Parquet column ${field.name}: $message');

  /// `bytes[start, end)` uncompressed, [size] bytes long.
  Uint8List _uncompressed(int start, int end, int size) {
    switch (codec) {
      case 0:
        return Uint8List.sublistView(bytes, start, end);
      case 1:
        return unsnappy(bytes, start, end);
      case 2:
        return gunzip(Uint8List.sublistView(bytes, start, end));
      case 6:
        return unzstd(Uint8List.sublistView(bytes, start, end));
      case 7:
        return unlz4(bytes, size, start, end);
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
    final dataOffset = meta[9] as int;
    final dictionaryOffset = meta[11] as int?;
    var at = dictionaryOffset != null &&
            dictionaryOffset > 0 &&
            dictionaryOffset < dataOffset
        ? dictionaryOffset
        : dataOffset;
    var read = 0;
    while (read < total) {
      final reader = ThriftReader(bytes, at);
      final header = reader.struct();
      at = reader.at;
      final type = header[1] as int;
      final size = header[2] as int;
      final compressed = header[3] as int;
      final end = at + compressed;
      if (end > bytes.length) _fail('a page is cut short');
      switch (type) {
        case 2:
          final page = header[7] as Map<int, Object?>;
          final data = _uncompressed(at, end, size);
          dictionary = _plain(data, 0, data.length, page[1] as int);
        case 0:
          final page = header[5] as Map<int, Object?>;
          final count = page[1] as int;
          final data = _uncompressed(at, end, size);
          var position = 0;
          Uint8List? levels;
          if (field.optional) {
            final length =
                ByteData.sublistView(data, 0, 4).getInt32(0, Endian.little);
            levels = _hybrid(data, 4, 4 + length, 1, count);
            position = 4 + length;
          }
          _page(page[2] as int, data, position, data.length, count, levels);
          read += count;
        case 3:
          final page = header[8] as Map<int, Object?>;
          final count = page[1] as int;
          final definition = page[5] as int;
          final repetition = page[6] as int;
          final isCompressed = page[7] as bool? ?? true;
          final levels = field.optional
              ? _hybrid(bytes, at + repetition, at + repetition + definition, 1,
                  count)
              : null;
          final valuesStart = at + repetition + definition;
          final data = isCompressed
              ? _uncompressed(valuesStart, end, size - repetition - definition)
              : Uint8List.sublistView(bytes, valuesStart, end);
          _page(page[4] as int, data, 0, data.length, count, levels);
          read += count;
        default:
          break; // index pages hold nothing to read
      }
      at = end;
    }
  }

  /// Decodes a data page of [count] rows and adds them to the sink;
  /// [levels] marks present rows with 1, or is `null` when all are.
  void _page(int encoding, Uint8List data, int start, int end, int count,
      Uint8List? levels) {
    var present = count;
    if (levels != null) {
      present = 0;
      for (var i = 0; i < count; i++) {
        present += levels[i];
      }
    }
    final values = switch (encoding) {
      0 => _plain(data, start, end, present),
      2 || 8 => _fromDictionary(data, start, end, present),
      3 => _runLengthFlags(data, start, end, present),
      5 => _deltaWhole(data, start, end, present).$1,
      6 => _deltaLengths(data, start, end, present),
      7 => _deltaBytes(data, start, end, present),
      9 => _byteStreamSplit(data, start, end, present),
      _ => _fail('encoding $encoding is not supported'),
    };
    if (values.length < present) _fail('a page holds too few values');
    _emit(values, levels, count);
  }

  /// Adds the [count] rows of a decoded page to the sink.
  void _emit(_PageValues values, Uint8List? levels, int count) {
    final sink = this.sink;
    if (values.whole case final whole?) {
      final unsigned = field.unsigned;
      final multiply = field.multiply;
      final divide = field.divide;
      if (unsigned || multiply != 1 || divide != 1) {
        final int32 = field.physical == _parquetInt32;
        for (var i = 0; i < whole.length; i++) {
          var value = whole[i];
          if (unsigned) {
            if (int32) {
              value &= 0xFFFFFFFF;
            } else if (value < 0) {
              _fail('a value is past the range of Column.longs');
            }
          }
          if (multiply != 1) value *= multiply;
          if (divide != 1) value = _floorDivide(value, divide);
          whole[i] = value;
        }
      }
      switch (sink) {
        case _IntSink():
          sink.addWholes(whole, levels, count);
        case _LongSink():
          sink.addWholes(whole, levels, count);
        case _FlagSink():
          sink.addWholes(whole, levels, count);
        case _DoubleSink():
          sink.addWholes(whole, levels, count);
        default:
          _fail('whole numbers cannot fill ${sink.column.kind.label}');
      }
    } else if (values.decimal case final decimal?) {
      switch (sink) {
        case _DoubleSink():
          sink.addDecimals(decimal, levels, count);
        case _FloatSink():
          sink.addDecimals(decimal, levels, count);
        default:
          _fail('decimals cannot fill ${sink.column.kind.label}');
      }
    } else {
      (sink as _TextSink).addRanges(
          values.source!, values.starts!, values.ends!, levels, count);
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

  /// [count] values in PLAIN encoding.
  _PageValues _plain(Uint8List data, int start, int end, int count) {
    final out = _PageValues();
    final view = ByteData.sublistView(data);
    switch (field.physical) {
      case _parquetBoolean:
        final whole = out.whole = Int64List(count);
        for (var i = 0; i < count; i++) {
          whole[i] = (data[start + (i >> 3)] >> (i & 7)) & 1;
        }
      case _parquetInt32:
        final whole = out.whole = Int64List(count);
        for (var i = 0; i < count; i++) {
          whole[i] = view.getInt32(start + i * 4, Endian.little);
        }
      case _parquetInt64:
        final whole = out.whole = Int64List(count);
        for (var i = 0; i < count; i++) {
          whole[i] = view.getInt64(start + i * 8, Endian.little);
        }
      case _parquetInt96:
        // nanoseconds of the day, then the Julian day
        final whole = out.whole = Int64List(count);
        for (var i = 0; i < count; i++) {
          final at = start + i * 12;
          final nanos = view.getInt64(at, Endian.little);
          final day = view.getInt32(at + 8, Endian.little);
          whole[i] = (day - 2440588) * Duration.microsecondsPerDay +
              _floorDivide(nanos, 1000);
        }
      case _parquetFloat:
        final decimal = out.decimal = Float64List(count);
        for (var i = 0; i < count; i++) {
          decimal[i] = view.getFloat32(start + i * 4, Endian.little);
        }
      case _parquetDouble:
        final decimal = out.decimal = Float64List(count);
        for (var i = 0; i < count; i++) {
          decimal[i] = view.getFloat64(start + i * 8, Endian.little);
        }
      case _parquetBytes:
        final starts = out.starts = Int32List(count);
        final ends = out.ends = Int32List(count);
        out.source = data;
        var at = start;
        for (var i = 0; i < count; i++) {
          final length = view.getInt32(at, Endian.little);
          starts[i] = at + 4;
          ends[i] = at += 4 + length;
        }
      default:
        _fail('its physical type is not supported');
    }
    return out;
  }

  /// [count] values looked up in the dictionary.
  _PageValues _fromDictionary(Uint8List data, int start, int end, int count) {
    final dictionary = this.dictionary;
    if (dictionary == null) _fail('a page needs a dictionary that never came');
    final indices = _hybridWide(data, start + 1, end, data[start], count);
    final out = _PageValues();
    if (dictionary.whole case final whole?) {
      out.whole = Int64List.fromList([for (final i in indices) whole[i]]);
    } else if (dictionary.decimal case final decimal?) {
      out.decimal = Float64List.fromList([for (final i in indices) decimal[i]]);
    } else {
      final starts = dictionary.starts!;
      final ends = dictionary.ends!;
      out.source = dictionary.source;
      out.starts = Int32List.fromList([for (final i in indices) starts[i]]);
      out.ends = Int32List.fromList([for (final i in indices) ends[i]]);
    }
    return out;
  }

  /// [count] flags in RLE encoding, after their 4-byte length.
  _PageValues _runLengthFlags(Uint8List data, int start, int end, int count) {
    final length =
        ByteData.sublistView(data, start, start + 4).getInt32(0, Endian.little);
    final flags = _hybrid(data, start + 4, start + 4 + length, 1, count);
    return _PageValues()..whole = Int64List.fromList(flags);
  }

  /// [count] whole numbers in DELTA_BINARY_PACKED encoding, and where
  /// they end.
  (_PageValues, int) _deltaWhole(
      Uint8List data, int start, int end, int count) {
    final (values, at) = _deltaPacked(data, start, count);
    if (field.physical == _parquetInt32) {
      for (var i = 0; i < values.length; i++) {
        values[i] = values[i].toSigned(32);
      }
    }
    return (_PageValues()..whole = values, at);
  }

  /// [count] byte arrays in DELTA_LENGTH_BYTE_ARRAY encoding.
  _PageValues _deltaLengths(Uint8List data, int start, int end, int count) {
    final (lengths, at) = _deltaPacked(data, start, count);
    final out = _PageValues()..source = data;
    final starts = out.starts = Int32List(count);
    final ends = out.ends = Int32List(count);
    var position = at;
    for (var i = 0; i < count; i++) {
      starts[i] = position;
      ends[i] = position += lengths[i];
    }
    return out;
  }

  /// [count] byte arrays in DELTA_BYTE_ARRAY encoding: each shares a
  /// prefix with the one before.
  _PageValues _deltaBytes(Uint8List data, int start, int end, int count) {
    final (prefixes, at) = _deltaPacked(data, start, count);
    final suffixes = _deltaLengths(data, at, end, count);
    final builder = BytesBuilder(copy: false);
    final out = _PageValues();
    final starts = out.starts = Int32List(count);
    final ends = out.ends = Int32List(count);
    var previous = Uint8List(0);
    var used = 0;
    for (var i = 0; i < count; i++) {
      final suffix =
          Uint8List.sublistView(data, suffixes.starts![i], suffixes.ends![i]);
      final value = Uint8List(prefixes[i] + suffix.length)
        ..setRange(0, prefixes[i], previous)
        ..setRange(prefixes[i], prefixes[i] + suffix.length, suffix);
      builder.add(value);
      starts[i] = used;
      ends[i] = used += value.length;
      previous = value;
    }
    out.source = builder.takeBytes();
    return out;
  }

  /// [count] fixed-width values in BYTE_STREAM_SPLIT encoding.
  _PageValues _byteStreamSplit(Uint8List data, int start, int end, int count) {
    final width = _width();
    if (width <= 0) _fail('byte stream split needs fixed-width values');
    final joined = Uint8List(count * width);
    for (var b = 0; b < width; b++) {
      final stream = start + b * count;
      for (var i = 0; i < count; i++) {
        joined[i * width + b] = data[stream + i];
      }
    }
    return _plain(joined, 0, joined.length, count);
  }
}

/// Values in DELTA_BINARY_PACKED encoding at [start]: up to [count] of
/// them, and where the encoding ends.
(Int64List, int) _deltaPacked(Uint8List data, int start, int count) {
  var at = start;
  int varint() {
    var value = 0;
    var shift = 0;
    while (true) {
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
  final perMiniblock = blockSize ~/ miniblocks;
  final out = Int64List(total);
  if (total > 0) out[0] = value;
  var produced = 1;
  while (produced < total) {
    final minDelta = zigzag();
    final widthsAt = at;
    at += miniblocks;
    for (var m = 0; m < miniblocks && produced < total; m++) {
      final width = data[widthsAt + m];
      final reader = _BitReader(data, at);
      for (var i = 0; i < perMiniblock; i++) {
        final delta = reader.read(width);
        if (produced < total) {
          value += minDelta + delta;
          out[produced++] = value;
        }
      }
      at += (perMiniblock * width + 7) >> 3;
    }
  }
  return (count < total ? Int64List.sublistView(out, 0, count) : out, at);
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

/// [count] values of [width] bits in the RLE / bit-packed hybrid
/// encoding, as bytes; for definition levels and flags.
Uint8List _hybrid(Uint8List data, int start, int end, int width, int count) {
  final wide = _hybridWide(data, start, end, width, count);
  return Uint8List.fromList(wide);
}

/// [count] values of [width] bits in the RLE / bit-packed hybrid
/// encoding.
Int32List _hybridWide(
    Uint8List data, int start, int end, int width, int count) {
  final out = Int32List(count);
  var at = start;
  var produced = 0;
  final valueBytes = (width + 7) >> 3;
  while (produced < count) {
    if (at >= end) {
      throw const FormatException('Parquet run-length data is cut short');
    }
    var header = 0;
    var shift = 0;
    while (true) {
      final byte = data[at++];
      header |= (byte & 0x7F) << shift;
      if (byte < 0x80) break;
      shift += 7;
    }
    if (header & 1 == 0) {
      // a run of one repeated value
      final run = header >> 1;
      var value = 0;
      for (var i = 0; i < valueBytes; i++) {
        value |= data[at++] << (8 * i);
      }
      final stop = produced + run < count ? produced + run : count;
      out.fillRange(produced, stop, value);
      produced = stop;
    } else {
      // groups of eight bit-packed values
      final values = (header >> 1) * 8;
      final reader = _BitReader(data, at);
      for (var i = 0; i < values; i++) {
        final value = reader.read(width);
        if (produced < count) out[produced++] = value;
      }
      at += (values * width + 7) >> 3;
    }
  }
  return out;
}
