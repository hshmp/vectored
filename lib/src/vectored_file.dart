part of 'data_frame.dart';

// The .vctr format: tables laid out as Vectored holds them in memory, so
// reading one wraps the bytes instead of decoding them.
//
//   [header]  "VCTR", version, the schema
//   [block]*  independent: its own directory of chunks and buffers
//   [footer]  where every block is
//   [trailer] where the footer is, then "VEND"; the last 24 bytes
//
// Everything is little-endian, and every buffer starts on a 64-byte
// boundary of the file, so typed views can wrap it in place. A block
// holds whole chunks: each column of each chunk is its values, its
// missing-value bits and, for text, its offsets, exactly as a chunk
// stores them. Tracked columns also keep each chunk's count, sum,
// minimum and maximum, so their totals are warm the moment a file is
// read. Each block carries a CRC-32 of its bytes, checked when asked: a
// reader following a growing file uses it to tell a finished block from
// one still being written.

const int _vctrVersion = 1;
const int _vctrAlign = 64;
const int _vctrSummaryBytes = 48;

// magic numbers, as little-endian words
const int _vctrMagic = 0x52544356; // VCTR
const int _blockMagic = 0x4B4C4256; // VBLK
const int _footerMagic = 0x52544656; // VFTR
const int _endMagic = 0x444E4556; // VEND

int _aligned(int at) => (at + _vctrAlign - 1) & ~(_vctrAlign - 1);

/// Writes frames as .vctr bytes: the header, then blocks, then a footer.
final class _VctrWriter {
  final Schema schema;
  final Set<String> tracked;
  final BytesBuilder _out = BytesBuilder(copy: false);
  final List<(int, int, int)> _blocks = []; // offset, length, rows
  int _length = 0;

  _VctrWriter(this.schema, this.tracked, int chunkSize) {
    final names = [for (final column in schema) utf8.encode(column.name)];
    var size = 32;
    for (final name in names) {
      size += 4 + name.length;
    }
    final header = ByteData(_aligned(size));
    header.setUint32(0, _vctrMagic, Endian.little);
    header.setUint16(4, _vctrVersion, Endian.little);
    header.setUint32(8, header.lengthInBytes, Endian.little);
    header.setUint32(12, schema.length, Endian.little);
    header.setUint32(16, chunkSize, Endian.little);
    var at = 32;
    final bytes = header.buffer.asUint8List();
    var c = 0;
    for (final column in schema) {
      header.setUint8(at, column.kind.index);
      header.setUint8(
          at + 1,
          (column.isNullable ? 1 : 0) |
              (tracked.contains(column.name) ? 2 : 0));
      header.setUint16(at + 2, names[c].length, Endian.little);
      bytes.setRange(at + 4, at + 4 + names[c].length, names[c]);
      at += 4 + names[c].length;
      c++;
    }
    _add(bytes);
  }

  void _add(Uint8List bytes) {
    _out.add(bytes);
    _length += bytes.length;
  }

  /// Adds one block holding [chunks], each a map from column name to its
  /// series, all rows live.
  void addBlock(List<Map<String, Series<Object?>>> chunks) {
    final columns = schema.toList();
    final trackedColumns = [
      for (final column in columns)
        if (tracked.contains(column.name)) column,
    ];
    final directory = 40 +
        chunks.length *
            (8 +
                16 * columns.length +
                _vctrSummaryBytes * trackedColumns.length);
    var at = _aligned(directory);
    // plan each buffer's place
    final pieces = <(int, Uint8List)>[];
    int place(Uint8List bytes) {
      final start = at;
      pieces.add((start, bytes));
      at = _aligned(at + bytes.length);
      return start;
    }

    final header = ByteData(_aligned(directory));
    var rows = 0;
    var entry = 40;
    for (final chunk in chunks) {
      final length = chunk.values.first.length;
      rows += length;
      header.setUint32(entry, length, Endian.little);
      entry += 8;
      for (final column in columns) {
        final series = chunk[column.name]!;
        final (values, offsets) = _rawOf(series);
        header.setUint32(entry, place(values), Endian.little);
        header.setUint32(entry + 4, values.length, Endian.little);
        final nulls = series.nulls;
        if (nulls != null && nulls.any) {
          header.setUint32(entry + 8, place(_wordBytes(nulls)), Endian.little);
        }
        if (offsets != null) {
          header.setUint32(entry + 12, place(offsets), Endian.little);
        }
        entry += 16;
      }
      for (final column in trackedColumns) {
        _summarize(header, entry, column, chunk[column.name]!);
        entry += _vctrSummaryBytes;
      }
    }
    final blockLength = at;
    header.setUint32(0, _blockMagic, Endian.little);
    header.setUint32(4, header.lengthInBytes, Endian.little);
    header.setUint64(8, blockLength, Endian.little);
    header.setUint64(16, _blocks.length, Endian.little);
    header.setUint32(24, chunks.length, Endian.little);
    header.setUint32(28, rows, Endian.little);

    final block = Uint8List(blockLength);
    block.setRange(0, header.lengthInBytes, header.buffer.asUint8List());
    for (final (start, bytes) in pieces) {
      block.setRange(start, start + bytes.length, bytes);
    }
    ByteData.sublistView(block).setUint32(32, _crc32(block), Endian.little);
    _blocks.add((_length, blockLength, rows));
    _add(block);
  }

  /// Ends the file: the footer and trailer.
  Uint8List finish() {
    final footer = ByteData(16 + 24 * _blocks.length);
    footer.setUint32(0, _footerMagic, Endian.little);
    footer.setUint32(4, _vctrVersion, Endian.little);
    footer.setUint64(8, _blocks.length, Endian.little);
    var at = 16;
    for (final (offset, length, rows) in _blocks) {
      footer.setUint64(at, offset, Endian.little);
      footer.setUint64(at + 8, length, Endian.little);
      footer.setUint64(at + 16, rows, Endian.little);
      at += 24;
    }
    final footerAt = _length;
    _add(footer.buffer.asUint8List());
    final trailer = ByteData(24);
    trailer.setUint64(0, footerAt, Endian.little);
    trailer.setUint64(8, footer.lengthInBytes, Endian.little);
    trailer.setUint32(16, _endMagic, Endian.little);
    _add(trailer.buffer.asUint8List());
    return _out.takeBytes();
  }

  /// The stored bytes of [series], and its text offsets from 0.
  static (Uint8List, Uint8List?) _rawOf(Series<Object?> series) {
    Uint8List view(TypedData data, int offset, int width, int count) =>
        data.buffer
            .asUint8List(data.offsetInBytes + offset * width, count * width);
    final length = series.length;
    switch (series) {
      case IntSeries(:final tensor):
        return (view(tensor.buffer, tensor.offset, 4, length), null);
      case LongSeries(:final tensor):
        return (view(tensor.buffer, tensor.offset, 8, length), null);
      case FloatSeries(:final tensor):
        return (view(tensor.buffer, tensor.offset, 4, length), null);
      case DoubleSeries(:final tensor):
        return (view(tensor.buffer, tensor.offset, 8, length), null);
      case BoolSeries(:final values):
        return (_wordBytes(values), null);
      case StringSeries(:final text):
        final offsets = text.offsets;
        final first = offsets[0];
        final last = offsets[length];
        final shifted = Int32List(length + 1);
        for (var i = 0; i <= length; i++) {
          shifted[i] = offsets[i] - first;
        }
        return (
          Uint8List.sublistView(text.bytes, first, last),
          shifted.buffer.asUint8List(),
        );
      default:
        throw StateError('No stored form for ${series.runtimeType}');
    }
  }

  static Uint8List _wordBytes(Bitset bits) {
    final words = bits.words;
    return words.buffer.asUint8List(words.offsetInBytes, words.length * 4);
  }

  /// Writes the totals of [series] at [at]: count, sum, minimum and
  /// maximum, and whether they can be trusted.
  static void _summarize(
      ByteData out, int at, Column<Object?> column, Series<Object?> series) {
    final whole = _sumsWhole(column.kind);
    final count = _foldSeries(Monoids.count, series, null) as int;
    out.setInt64(at, count, Endian.little);
    var valid = true;
    if (whole) {
      out.setInt64(at + 8, _foldSeries(Monoids.wholeSum, series, null) as int,
          Endian.little);
    } else {
      final total = _foldSeries(Monoids.decimalSum, series, null);
      final (sum, error) = switch (total) {
        DecimalTotal(:final sum, :final error) => (sum, error),
        final double sum => (sum, 0.0),
        _ => (0.0, 0.0),
      };
      if (!sum.isFinite || !error.isFinite) valid = false;
      out.setFloat64(at + 8, sum, Endian.little);
      out.setFloat64(at + 16, error, Endian.little);
    }
    final (low, high) = _typedExtremes(series, null);
    if (low != null && high != null) {
      if (whole) {
        out.setInt64(at + 24, low.toInt(), Endian.little);
        out.setInt64(at + 32, high.toInt(), Endian.little);
      } else {
        if (!low.isFinite || !high.isFinite) valid = false;
        out.setFloat64(at + 24, low.toDouble(), Endian.little);
        out.setFloat64(at + 32, high.toDouble(), Endian.little);
      }
    }
    out.setUint32(at + 40, valid ? 1 : 0, Endian.little);
  }
}

/// The schema at the start of a .vctr file, and where its first block
/// starts.
(List<Column<Object?>>, Set<String>, int, int) _vctrHeader(Uint8List bytes) {
  if (bytes.length < 32) throw const FormatException('Not a .vctr file');
  final data = ByteData.sublistView(bytes);
  if (data.getUint32(0, Endian.little) != _vctrMagic) {
    throw const FormatException('Not a .vctr file');
  }
  final version = data.getUint16(4, Endian.little);
  if (version > _vctrVersion) {
    throw FormatException('This .vctr file has version $version; this '
        'Vectored reads up to $_vctrVersion');
  }
  final headerLength = data.getUint32(8, Endian.little);
  final count = data.getUint32(12, Endian.little);
  final chunkSize = data.getUint32(16, Endian.little);
  if (headerLength > bytes.length) {
    throw const FormatException('The .vctr header is cut short');
  }
  final columns = <Column<Object?>>[];
  final tracked = <String>{};
  var at = 32;
  for (var c = 0; c < count; c++) {
    final kind = ColumnKind.values[data.getUint8(at)];
    final flags = data.getUint8(at + 1);
    final length = data.getUint16(at + 2, Endian.little);
    final name =
        utf8.decode(Uint8List.sublistView(bytes, at + 4, at + 4 + length));
    at += 4 + length;
    final column = _typedColumn(name, kind, flags & 1 != 0);
    columns.add(column);
    if (flags & 2 != 0) tracked.add(name);
  }
  return (columns, tracked, chunkSize, headerLength);
}

/// A column of [kind] called [name], typed as [Column.ints] and the
/// rest would make it.
Column<Object?> _typedColumn(String name, ColumnKind kind, bool nullable) {
  final Column<Object?> column = switch (kind) {
    ColumnKind.ints => Column.ints(name),
    ColumnKind.longs => Column.longs(name),
    ColumnKind.floats => Column.floats(name),
    ColumnKind.doubles => Column.doubles(name),
    ColumnKind.strings => Column.strings(name),
    ColumnKind.bools => Column.bools(name),
    ColumnKind.dateTimes => Column.dateTimes(name),
    ColumnKind.dates => Column.dates(name),
    ColumnKind.durations => Column.durations(name),
  };
  return nullable ? column.nullable : column;
}

/// The CRC-32 of [block], counting its checksum field as zeros.
int _crc32(Uint8List block) {
  var crc = _crcUpdate(0xFFFFFFFF, block, 0, 32);
  crc = _crcUpdate(crc, Uint8List(4), 0, 4);
  crc = _crcUpdate(crc, block, 36, block.length);
  return crc ^ 0xFFFFFFFF;
}

/// [crc] carried over `bytes[start, end)`, eight bytes a step.
@pragma('vm:unsafe:no-bounds-checks')
int _crcUpdate(int crc, Uint8List bytes, int start, int end) {
  final t = _crcTables;
  var i = start;
  while (i + 8 <= end) {
    final low = crc ^
        (bytes[i] |
            (bytes[i + 1] << 8) |
            (bytes[i + 2] << 16) |
            (bytes[i + 3] << 24));
    crc = t[7 * 256 + (low & 0xFF)] ^
        t[6 * 256 + ((low >>> 8) & 0xFF)] ^
        t[5 * 256 + ((low >>> 16) & 0xFF)] ^
        t[4 * 256 + (low >>> 24)] ^
        t[3 * 256 + bytes[i + 4]] ^
        t[2 * 256 + bytes[i + 5]] ^
        t[256 + bytes[i + 6]] ^
        t[bytes[i + 7]];
    i += 8;
  }
  for (; i < end; i++) {
    crc = t[(crc ^ bytes[i]) & 0xFF] ^ (crc >>> 8);
  }
  return crc;
}

/// Eight tables of 256: the CRC of one byte, then of that byte followed
/// by one to seven zero bytes.
final Uint32List _crcTables = () {
  final tables = Uint32List(8 * 256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = c & 1 != 0 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
    }
    tables[n] = c;
  }
  for (var n = 0; n < 256; n++) {
    var c = tables[n];
    for (var k = 1; k < 8; k++) {
      c = tables[c & 0xFF] ^ (c >>> 8);
      tables[k * 256 + n] = c;
    }
  }
  return tables;
}();

/// Reads .vctr blocks into a frame, wrapping their bytes in place.
final class _VctrReader {
  final Uint8List bytes;
  final ByteData data;
  final List<Column<Object?>> columns;
  final Set<String> tracked;
  final bool verify;

  _VctrReader(this.bytes, this.columns, this.tracked, {required this.verify})
      : data = ByteData.sublistView(bytes);

  /// The block at [at]: its length, or 0 when no whole block is there yet.
  int blockLength(int at) {
    if (at + 40 > bytes.length) return 0;
    if (data.getUint32(at, Endian.little) != _blockMagic) return 0;
    final length = data.getUint64(at + 8, Endian.little);
    if (at + length > bytes.length) return 0;
    return length;
  }

  /// Whether the block at [at], [length] bytes long, matches its checksum.
  bool intact(int at, int length) {
    final block = Uint8List.sublistView(bytes, at, at + length);
    return _crc32(block) == data.getUint32(at + 32, Endian.little);
  }

  /// Adds the chunks of the block at [at] to [frame], warming the totals
  /// of tracked columns from the summaries.
  void addBlock(DataFrame frame, int at) {
    final length = blockLength(at);
    if (length == 0) throw const FormatException('A .vctr block is cut short');
    if (verify && !intact(at, length)) {
      throw const FormatException('A .vctr block does not match its checksum');
    }
    final chunkCount = data.getUint32(at + 24, Endian.little);
    final trackedColumns = [
      for (final column in columns)
        if (tracked.contains(column.name)) column,
    ];
    var entry = at + 40;
    for (var k = 0; k < chunkCount; k++) {
      final rows = data.getUint32(entry, Endian.little);
      entry += 8;
      final series = <String, Series<Object?>>{};
      for (final column in columns) {
        final values = at + data.getUint32(entry, Endian.little);
        final valuesLength = data.getUint32(entry + 4, Endian.little);
        final nullsAt = data.getUint32(entry + 8, Endian.little);
        final offsetsAt = data.getUint32(entry + 12, Endian.little);
        entry += 16;
        final nulls = nullsAt == 0 ? null : _bits(at + nullsAt, rows);
        series[column.name] = _retag(
            column.kind,
            _seriesAt(column, values, valuesLength,
                offsetsAt == 0 ? 0 : at + offsetsAt, rows, nulls));
      }
      frame._addChunk(series);
      final chunk = frame._chunks.last;
      for (final column in trackedColumns) {
        _warm(frame, column, chunk, entry);
        entry += _vctrSummaryBytes;
      }
    }
  }

  Bitset _bits(int at, int rows) => Bitset.wrap(rows,
      bytes.buffer.asUint32List(bytes.offsetInBytes + at, (rows + 31) >> 5));

  Series<Object?> _seriesAt(Column<Object?> column, int at, int length,
      int offsetsAt, int rows, Bitset? nulls) {
    final buffer = bytes.buffer;
    final base = bytes.offsetInBytes;
    final name = column.name;
    return switch (_storageKind(column.kind)) {
      ColumnKind.ints => IntSeries(
          name, IntTensor.wrap(buffer.asInt32List(base + at, rows)),
          nulls: nulls),
      ColumnKind.longs => LongSeries(
          name, LongTensor.wrap(buffer.asInt64List(base + at, rows)),
          nulls: nulls),
      ColumnKind.floats => FloatSeries(
          name, FloatTensor.wrap(buffer.asFloat32List(base + at, rows)),
          nulls: nulls),
      ColumnKind.doubles => DoubleSeries(
          name, DoubleTensor.wrap(buffer.asFloat64List(base + at, rows)),
          nulls: nulls),
      ColumnKind.bools => BoolSeries(name, _bits(at, rows), nulls: nulls),
      ColumnKind.strings => StringSeries.fromText(
          name,
          TextSeries.fromBytes(name, buffer.asUint8List(base + at, length),
              buffer.asInt32List(base + offsetsAt, rows + 1)),
          nulls: nulls),
      _ => throw StateError('No storage for ${column.kind}'),
    };
  }

  /// Folds the summary at [at] for [column] of [chunk] into the column's
  /// default trackers, warming them; leaves them cold when the summary
  /// cannot be trusted.
  void _warm(
      DataFrame frame, Column<Object?> column, _FrameSegment chunk, int at) {
    final tracking = frame._tracking[column];
    if (tracking == null || !tracking.hasDefaults(column.kind)) return;
    final trackers = tracking._trackers.toList();
    final first = frame._chunks.length == 1;
    final valid = data.getUint32(at + 40, Endian.little) == 1;
    if (!valid || (!first && trackers.any((tracker) => !tracker.warm))) {
      // a summary that cannot be trusted, here or before: count on demand
      for (final tracker in trackers) {
        tracker.warm = false;
      }
      return;
    }
    final whole = _sumsWhole(column.kind);
    final count = data.getInt64(at, Endian.little);
    for (final tracker in trackers) {
      switch (tracker) {
        case _GroupTracker(:final monoid):
          final Object? part;
          if (identical(monoid, Monoids.count)) {
            part = count;
          } else if (identical(monoid, Monoids.wholeSum)) {
            part = data.getInt64(at + 8, Endian.little);
          } else if (identical(monoid, Monoids.decimalSum)) {
            part = (
              sum: data.getFloat64(at + 8, Endian.little),
              error: data.getFloat64(at + 16, Endian.little),
            );
          } else {
            tracker.warm = false;
            continue;
          }
          tracker.state = monoid.combine(tracker.state, part);
          if (_unsafeState(tracker.state)) tracker.broken = true;
          tracker.warm = true;
        case _ExtremeTracker():
          if (count > 0) {
            final num low = whole
                ? data.getInt64(at + 24, Endian.little)
                : data.getFloat64(at + 24, Endian.little);
            final num high = whole
                ? data.getInt64(at + 32, Endian.little)
                : data.getFloat64(at + 32, Endian.little);
            tracker._ranges?[chunk.id] = (low, high);
            if (tracker._minimum == null || low < tracker._minimum!) {
              tracker._minimum = low;
            }
            if (tracker._maximum == null || high > tracker._maximum!) {
              tracker._maximum = high;
            }
          }
          tracker.warm = true;
        default:
          tracker.warm = false;
      }
    }
  }
}

/// [frame]'s live rows as .vctr bytes; see [VectoredFiles.toVectored].
Uint8List _writeVctr(DataFrame frame, int blockRows) {
  frame._flushPending();
  final tracked = {
    for (final MapEntry(key: source, value: tracking)
        in frame._tracking.entries)
      if (source is Column<Object?> &&
          source.kind.isNumeric &&
          tracking.hasDefaults(source.kind))
        source.name,
  };
  final writer = _VctrWriter(frame._schema, tracked, frame._chunkSize);
  var block = <Map<String, Series<Object?>>>[];
  var rows = 0;
  for (final chunk in frame._chunks) {
    final live = _liveSeries(frame, chunk);
    if (live == null) continue;
    block.add(live);
    rows += live.values.first.length;
    if (rows >= blockRows) {
      writer.addBlock(block);
      block = [];
      rows = 0;
    }
  }
  if (block.isNotEmpty) writer.addBlock(block);
  return writer.finish();
}

/// The live rows of [chunk], by column; `null` when none are live.
Map<String, Series<Object?>>? _liveSeries(
    DataFrame frame, _FrameSegment chunk) {
  final deleted = frame._deleted[chunk.id];
  if (deleted == null || !deleted.any) {
    return {
      for (final column in frame._schema) column.name: column._series(chunk),
    };
  }
  final live = chunk.length - deleted.count;
  if (live == 0) return null;
  final sourceOf = Int32List(live);
  final rowOf = Int32List(live);
  var at = 0;
  for (var row = 0; row < chunk.length; row++) {
    if (!deleted[row]) rowOf[at++] = row;
  }
  return {
    for (final column in frame._schema)
      column.name:
          _Gatherer.of(column, [column._series(chunk)]).build(sourceOf, rowOf),
  };
}

/// Reads .vctr [bytes]; see [DataFrame.fromVectored].
DataFrame _readVctr(Uint8List bytes,
    {required bool verify, WorkerPool? workers}) {
  if (bytes.offsetInBytes % 8 != 0) {
    bytes = Uint8List.fromList(bytes); // typed views need aligned bytes
  }
  final (columns, tracked, chunkSize, headerLength) = _vctrHeader(bytes);
  final frame = DataFrame(columns,
      chunkSize: chunkSize < 1 ? 1024 : chunkSize,
      tracked: [
        for (final column in columns)
          if (tracked.contains(column.name)) column as Column<num?>,
      ],
      workers: workers);
  final reader = _VctrReader(bytes, columns, tracked, verify: verify);
  final data = ByteData.sublistView(bytes);
  final end = bytes.length;
  if (end >= headerLength + 24 &&
      data.getUint32(end - 8, Endian.little) == _endMagic) {
    // the footer says where every block is
    final footerAt = data.getUint64(end - 24, Endian.little);
    final count = data.getUint64(footerAt + 8, Endian.little);
    for (var b = 0; b < count; b++) {
      reader.addBlock(
          frame, data.getUint64(footerAt + 16 + 24 * b, Endian.little));
    }
  } else {
    // no footer yet, as while a file is written: walk the blocks
    var at = headerLength;
    while (true) {
      final length = reader.blockLength(at);
      if (length == 0) break;
      reader.addBlock(frame, at);
      at += length;
    }
  }
  return frame;
}

/// Saving tables in the .vctr format.
extension VectoredFiles on DataFrame {
  /// This table's live rows in the .vctr format, read back with
  /// [DataFrame.fromVectored].
  ///
  /// The bytes are laid out as the table is held in memory, in blocks of
  /// about [blockRows] rows, each readable on its own. Tracked columns
  /// keep their totals in the file.
  ///
  /// ```dart
  /// File('sales.vctr').writeAsBytesSync(sales.toVectored());
  /// ```
  Uint8List toVectored({int blockRows = 65536}) {
    RangeError.checkValueInInterval(blockRows, 1, 1 << 30, 'blockRows');
    return _writeVctr(this, blockRows);
  }
}

/// Working with .vctr files where they are, without reading them first.
abstract final class VectoredFile {
  /// The table in the .vctr file at [path], mapped into memory.
  ///
  /// Nothing is read up front: the operating system loads each part of the
  /// file the first time the table touches it, and shares those pages
  /// with every other reader. The table works like any other, and edits
  /// never reach the file. Set [verify] to check every block against its
  /// checksum first, which reads the whole file. Not available on the
  /// web, where [DataFrame.fromVectored] reads bytes instead.
  ///
  /// ```dart
  /// final sales = VectoredFile.open('sales.vctr');
  /// ```
  static DataFrame open(String path,
          {bool verify = false, WorkerPool? workers}) =>
      _readVctr(mapFile(path), verify: verify, workers: workers);
}
