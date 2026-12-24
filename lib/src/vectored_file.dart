// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';
import 'bitset.dart';
import 'double_tensor.dart';
import 'float_tensor.dart';
import 'io/file_access.dart';
import 'io/map_file.dart';
import 'int_tensor.dart';
import 'long_tensor.dart';
import 'parallel/pool.dart';
import 'series.dart';
import 'text_series.dart';
import 'accurate_sum.dart';
import 'expr.dart';
import 'monoid.dart';
import 'schema.dart';
import 'sort.dart';
import 'tracker.dart';
import 'data_frame.dart';
import 'edit.dart';

// The .vctr format: tables laid out as Vectored holds them in memory, so
// reading one wraps the bytes instead of decoding them.
//
//   [header]  "VCTR", version, two commit slots, the schema
//   [block]*  independent: its own directory of chunks and buffers
//   [footer]  the manifest: every chunk of the table in order, as the
//             block holding it, and the record of its deleted rows
//   [trailer] where the footer is, then "VEND"; the last 24 bytes
//
// Saving changes appends: edited chunks go in new blocks marked as read
// only through a manifest, deleted rows of unchanged chunks in small
// delete records, then a new footer. Readers that walk blocks in order,
// following a file as it grows, pass both over.
//
// A commit slot names how far the file is whole: where the trailer of
// its last committed footer ends, a sequence number and a CRC-32 of both.
// Committing forces everything before it to disk first, then writes the
// slot the last commit did not use, so a crash while writing one slot
// leaves the other. Readers start from the slot with the higher sequence
// that checks out, passing over everything before it, and walk only what
// came after. Version 1 files have no slots and are walked from the start.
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

const int _vctrVersion = 2;

// where the two commit slots are, in version 2 headers, and their size
const int _commitSlots = 32;
const int _commitSlotBytes = 16;
const int _vctrAlign = 64;
const int _vctrSummaryBytes = 48;

// magic numbers, as little-endian words
const int _vctrMagic = 0x52544356; // VCTR
const int _blockMagic = 0x4B4C4256; // VBLK
const int _footerMagic = 0x52544656; // VFTR
const int _deletesMagic = 0x4C454456; // VDEL

// block flags
const int _savedBlock = 1; // read only through a manifest

/// A chunk of a .vctr table: the block holding it, its position there,
/// and where the record of its deleted rows is, or 0.
typedef ChunkEntry = (int, int, int);
const int _endMagic = 0x444E4556; // VEND

/// The bytes a footer and its trailer take, from the footer's first 16
/// bytes in [data] at [at].
int _footerSpan(ByteData data, int at) =>
    16 + 24 * data.getUint64(at + 8, Endian.little) + 24;

int _aligned(int at) => (at + _vctrAlign - 1) & ~(_vctrAlign - 1);

/// Writes frames as .vctr bytes: the header, then blocks, then a footer.
final class VctrWriter {
  final Schema schema;
  final Set<String> tracked;
  final BytesBuilder _out = BytesBuilder(copy: false);
  final void Function(Uint8List bytes)? _emit;
  List<ChunkEntry> manifest;
  int _blockCount = 0;
  int _length;
  final bool _wroteHeader;

  /// A writer that keeps the bytes, from the header on, or hands them to
  /// [emit]. To append, give where the file's blocks end as [length] and
  /// the chunks it holds as [manifest]; the header is then not written
  /// again.
  VctrWriter(this.schema, this.tracked, int chunkSize,
      {void Function(Uint8List bytes)? emit,
      int length = 0,
      List<ChunkEntry>? manifest})
      : _emit = emit,
        _length = length,
        _wroteHeader = length == 0,
        manifest = manifest ?? [] {
    if (length > 0) return;
    final names = [for (final column in schema) utf8.encode(column.name)];
    var size = _commitSlots + 2 * _commitSlotBytes;
    for (final name in names) {
      size += 4 + name.length;
    }
    final header = ByteData(_aligned(size));
    header.setUint32(0, _vctrMagic, Endian.little);
    header.setUint16(4, _vctrVersion, Endian.little);
    header.setUint32(8, header.lengthInBytes, Endian.little);
    header.setUint32(12, schema.length, Endian.little);
    header.setUint32(16, chunkSize, Endian.little);
    var at = _commitSlots + 2 * _commitSlotBytes;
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
    final emit = _emit;
    if (emit != null) {
      emit(bytes);
    } else {
      _out.add(bytes);
    }
    _length += bytes.length;
  }

  /// Adds [frame]'s live rows in blocks of about [blockRows] rows.
  void addFrame(DataFrame frame, int blockRows) {
    frame.flushPending();
    var block = <Map<String, Series<Object?>>>[];
    var rows = 0;
    for (final chunk in frame.chunks) {
      final live = liveSeries(frame, chunk);
      if (live == null) continue;
      block.add({for (final column in schema) column.name: live[column.name]!});
      rows += live.values.first.length;
      if (rows >= blockRows) {
        addBlock(block);
        block = [];
        rows = 0;
      }
    }
    if (block.isNotEmpty) addBlock(block);
  }

  /// Adds one block holding [chunks], each a map from column name to its
  /// series, all rows live, and returns where it starts. Its chunks join
  /// the manifest unless it is [saved], read only through a manifest.
  int addBlock(List<Map<String, Series<Object?>>> chunks,
      {bool saved = false}) {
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
        final (values, offsets) = rawOf(series);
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
    header.setUint64(16, _blockCount++, Endian.little);
    header.setUint32(24, chunks.length, Endian.little);
    header.setUint32(28, rows, Endian.little);
    header.setUint32(36, saved ? _savedBlock : 0, Endian.little);

    final block = Uint8List(blockLength);
    block.setRange(0, header.lengthInBytes, header.buffer.asUint8List());
    for (final (start, bytes) in pieces) {
      block.setRange(start, start + bytes.length, bytes);
    }
    ByteData.sublistView(block).setUint32(32, _crc32(block), Endian.little);
    final start = _length;
    if (!saved) {
      for (var k = 0; k < chunks.length; k++) {
        manifest.add((start, k, 0));
      }
    }
    _add(block);
    return start;
  }

  /// Adds a record of the rows of a chunk that [deleted] marks, and
  /// returns where it starts.
  int addDeletes(Bitset deleted) {
    final words = deleted.words;
    final record = ByteData(_aligned(16 + words.length * 4));
    record.setUint32(0, _deletesMagic, Endian.little);
    record.setUint32(4, deleted.length, Endian.little);
    record.setUint64(8, record.lengthInBytes, Endian.little);
    final bytes = record.buffer.asUint8List();
    bytes.setRange(16, 16 + words.length * 4,
        words.buffer.asUint8List(words.offsetInBytes, words.length * 4));
    final start = _length;
    _add(bytes);
    return start;
  }

  /// Ends the file: the footer and trailer.
  Uint8List finish() {
    final footer = ByteData(16 + 24 * manifest.length);
    footer.setUint32(0, _footerMagic, Endian.little);
    footer.setUint32(4, _vctrVersion, Endian.little);
    footer.setUint64(8, manifest.length, Endian.little);
    var at = 16;
    for (final (block, chunk, deletes) in manifest) {
      footer.setUint64(at, block, Endian.little);
      footer.setUint32(at + 8, chunk, Endian.little);
      footer.setUint64(at + 16, deletes, Endian.little);
      at += 24;
    }
    final footerAt = _length;
    _add(footer.buffer.asUint8List());
    final trailer = ByteData(24);
    trailer.setUint64(0, footerAt, Endian.little);
    trailer.setUint64(8, footer.lengthInBytes, Endian.little);
    trailer.setUint32(16, _endMagic, Endian.little);
    _add(trailer.buffer.asUint8List());
    final bytes = _out.takeBytes();
    if (_emit == null && _wroteHeader) {
      bytes.setRange(_commitSlots, _commitSlots + _commitSlotBytes,
          commitSlot(bytes.length, 1));
    }
    return bytes;
  }

  /// The stored bytes of [series], and its text offsets from 0.
  static (Uint8List, Uint8List?) rawOf(Series<Object?> series) {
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
      case StringSeries() || BytesSeries():
        final text = packedOf(series);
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
    final whole = sumsWhole(column.kind);
    final count = foldSeries(Monoids.count, series, null) as int;
    out.setInt64(at, count, Endian.little);
    var valid = true;
    if (whole) {
      out.setInt64(at + 8, foldSeries(Monoids.wholeSum, series, null) as int,
          Endian.little);
    } else {
      final total = foldSeries(Monoids.decimalSum, series, null);
      final (sum, error) = switch (total) {
        DecimalTotal(:final sum, :final error) => (sum, error),
        final double sum => (sum, 0.0),
        _ => (0.0, 0.0),
      };
      if (!sum.isFinite || !error.isFinite) valid = false;
      out.setFloat64(at + 8, sum, Endian.little);
      out.setFloat64(at + 16, error, Endian.little);
    }
    final (low, high) = typedExtremes(series, null);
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
  final version = _versionOf(data);
  final headerLength = data.getUint32(8, Endian.little);
  final count = data.getUint32(12, Endian.little);
  final chunkSize = data.getUint32(16, Endian.little);
  if (headerLength > bytes.length) {
    throw const FormatException('The .vctr header is cut short');
  }
  final columns = <Column<Object?>>[];
  final tracked = <String>{};
  var at = version >= 2 ? _commitSlots + 2 * _commitSlotBytes : 32;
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

/// The version of the .vctr file whose header [data] starts with.
int _versionOf(ByteData data) {
  if (data.lengthInBytes < 32 ||
      data.getUint32(0, Endian.little) != _vctrMagic) {
    throw const FormatException('Not a .vctr file');
  }
  final version = data.getUint16(4, Endian.little);
  if (version > _vctrVersion) {
    throw FormatException('This .vctr file has version $version; this '
        'Vectored reads up to $_vctrVersion');
  }
  return version;
}

/// A commit slot naming the file whole up to [length], as commit
/// [sequence].
Uint8List commitSlot(int length, int sequence) {
  final slot = ByteData(_commitSlotBytes)
    ..setUint64(0, length, Endian.little)
    ..setUint32(8, sequence, Endian.little);
  final bytes = slot.buffer.asUint8List();
  slot.setUint32(12, _slotCrc(bytes), Endian.little);
  return bytes;
}

/// The CRC-32 of a commit slot's first 12 bytes.
int _slotCrc(Uint8List slot) =>
    _crcUpdate(0xFFFFFFFF, slot, 0, 12) ^ 0xFFFFFFFF;

/// The commits in the version 2 header [slots], the bytes of both
/// slots, newest first: how far the file is whole at each, and its
/// sequence. Empty before the first commit; slots that do not check out
/// are left out.
List<(int, int)> commitsOf(Uint8List slots) {
  final commits = <(int, int)>[];
  for (var i = 0; i < 2; i++) {
    final slot = Uint8List.sublistView(
        slots, i * _commitSlotBytes, (i + 1) * _commitSlotBytes);
    final data = ByteData.sublistView(slot);
    final sequence = data.getUint32(8, Endian.little);
    if (sequence == 0 || data.getUint32(12, Endian.little) != _slotCrc(slot)) {
      continue;
    }
    commits.add((data.getUint64(0, Endian.little), sequence));
  }
  commits.sort((a, b) => b.$2.compareTo(a.$2));
  return commits;
}

/// Where the committed part of the .vctr file in [data] ends, and where
/// its last footer starts, when its header has a commit that [data] holds
/// in full and that ends in a trailer; else `null`.
(int, int)? _committed(ByteData data, int headerLength) {
  if (_versionOf(data) < 2) return null;
  final slots = Uint8List.sublistView(
      data, _commitSlots, _commitSlots + 2 * _commitSlotBytes);
  for (final (end, _) in commitsOf(slots)) {
    // a commit past the end of the bytes is one a crash left unwritten
    if (end > data.lengthInBytes ||
        end < headerLength + 24 ||
        data.getUint32(end - 8, Endian.little) != _endMagic) {
      continue;
    }
    final footerAt = data.getUint64(end - 24, Endian.little);
    if (footerAt < headerLength || footerAt + 16 > end) continue;
    return (end, footerAt);
  }
  return null;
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
    ColumnKind.bytes => Column.bytes(name),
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

  /// Adds the chunks of the block at [at] to [frame], or only chunk
  /// [only], with its rows that [deleted] marks deleted; warms the totals
  /// of tracked columns from the summaries, then applies any window the
  /// frame keeps. Returns the new chunks; [arrived] counts their live
  /// rows as they came.
  List<FrameSegment> addBlock(DataFrame frame, int at,
      {int? only, Bitset? deleted}) {
    final length = blockLength(at);
    if (length == 0) throw const FormatException('A .vctr block is cut short');
    if (verify && _checked.add(at) && !intact(at, length)) {
      throw const FormatException('A .vctr block does not match its checksum');
    }
    final chunkCount = data.getUint32(at + 24, Endian.little);
    if (only != null && only >= chunkCount) {
      throw const FormatException('A .vctr manifest names a missing chunk');
    }
    final trackedColumns = [
      for (final column in columns)
        if (tracked.contains(column.name)) column,
    ];
    final entryBytes =
        8 + 16 * columns.length + _vctrSummaryBytes * trackedColumns.length;
    final added = <FrameSegment>[];
    arrived = 0;
    for (var k = only ?? 0; k < (only == null ? chunkCount : only + 1); k++) {
      var entry = at + 40 + k * entryBytes;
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
        series[column.name] = retag(
            column.kind,
            _seriesAt(column, values, valuesLength,
                offsetsAt == 0 ? 0 : at + offsetsAt, rows, nulls));
      }
      frame.flushPending();
      frame.addChunk(series);
      final chunk = frame.chunks.last;
      if (deleted != null && deleted.any) {
        if (deleted.length != rows) {
          throw const FormatException('A .vctr delete record does not fit '
              'its chunk');
        }
        // the rows arrive deleted: out of the spatial indexes they went in
        for (final spatial in frame.spatialIndexes) {
          for (var row = 0; row < rows; row++) {
            if (deleted[row]) spatial.onRowLeaving(chunk, row);
          }
        }
        frame.deleted[chunk.id] = deleted;
        frame.deletedCounter += deleted.count;
        frame.livePrefix = null;
      }
      final live = frame.deleted[chunk.id];
      final summarized = <Expr<Object?>>{};
      for (final column in trackedColumns) {
        if (_warm(frame, column, chunk, entry, live)) summarized.add(column);
        entry += _vctrSummaryBytes;
      }
      for (final MapEntry(key: source, value: tracking)
          in frame.tracking.entries) {
        if (!summarized.contains(source)) {
          tracking.addChunk(chunk, source, live);
        }
      }
      added.add(chunk);
      frame.noteArrived(chunk);
      arrived += chunk.length - (live?.count ?? 0);
    }
    for (final chunk in added) {
      frame.afterChunkArrived(chunk);
    }
    return added;
  }

  /// The live rows the last [addBlock] brought, before any window.
  int arrived = 0;

  // blocks already checked against their checksums
  final Set<int> _checked = {};

  /// The deleted rows recorded at [at].
  Bitset deletesAt(int at) {
    if (at + 16 > bytes.length ||
        data.getUint32(at, Endian.little) != _deletesMagic) {
      throw const FormatException('A .vctr manifest names a missing delete '
          'record');
    }
    final rows = data.getUint32(at + 4, Endian.little);
    final words = Uint32List((rows + 31) >> 5);
    words.setAll(0,
        bytes.buffer.asUint32List(bytes.offsetInBytes + at + 16, words.length));
    return Bitset.wrap(rows, words);
  }

  Bitset _bits(int at, int rows) => Bitset.wrap(rows,
      bytes.buffer.asUint32List(bytes.offsetInBytes + at, (rows + 31) >> 5));

  Series<Object?> _seriesAt(Column<Object?> column, int at, int length,
      int offsetsAt, int rows, Bitset? nulls) {
    final buffer = bytes.buffer;
    final base = bytes.offsetInBytes;
    final name = column.name;
    return switch (storageKind(column.kind)) {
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
      ColumnKind.bytes => BytesSeries.fromPacked(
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
  bool _warm(DataFrame frame, Column<Object?> column, FrameSegment chunk,
      int at, Bitset? deleted) {
    final tracking = frame.tracking[column];
    if (tracking == null ||
        !tracking.hasDefaults(column.kind) ||
        tracking.byMonoid.length != 4) {
      return false; // more than the totals the file keeps: count them
    }
    final trackers = tracking.trackers.toList();
    final first = frame.chunks.length == 1;
    final valid = data.getUint32(at + 40, Endian.little) == 1;
    if (!valid || (!first && trackers.any((tracker) => !tracker.warm))) {
      // a summary that cannot be trusted, here or before: count on demand
      for (final tracker in trackers) {
        tracker.warm = false;
      }
      return true;
    }
    if (deleted != null) {
      // the summary counts rows deleted since: count the live ones
      for (final tracker in trackers) {
        tracker.addChunk(chunk, column, deleted);
        tracker.warm = true;
      }
      return true;
    }
    final whole = sumsWhole(column.kind);
    final count = data.getInt64(at, Endian.little);
    for (final tracker in trackers) {
      switch (tracker) {
        case GroupTracker(:final monoid):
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
          if (unsafeState(tracker.state)) tracker.broken = true;
          tracker.warm = true;
        case ExtremeTracker():
          if (count > 0) {
            final num low = whole
                ? data.getInt64(at + 24, Endian.little)
                : data.getFloat64(at + 24, Endian.little);
            final num high = whole
                ? data.getInt64(at + 32, Endian.little)
                : data.getFloat64(at + 32, Endian.little);
            tracker.ranges?[chunk.id] = (low, high);
            if (tracker.minimum == null || low < tracker.minimum!) {
              tracker.minimum = low;
            }
            if (tracker.maximum == null || high > tracker.maximum!) {
              tracker.maximum = high;
            }
          }
          tracker.warm = true;
        default:
          tracker.warm = false;
      }
    }
    return true;
  }
}

/// [frame]'s live rows as .vctr bytes; see [VectoredFiles.toVectored].
Uint8List _writeVctr(DataFrame frame, int blockRows) {
  frame.flushPending();
  final tracked = {
    for (final MapEntry(key: source, value: tracking) in frame.tracking.entries)
      if (source is Column<Object?> &&
          source.kind.isNumeric &&
          tracking.hasDefaults(source.kind))
        source.name,
  };
  final writer = VctrWriter(frame.schema, tracked, frame.chunkSize);
  writer.addFrame(frame, blockRows);
  return writer.finish();
}

/// The live rows of [chunk], by column; `null` when none are live.
Map<String, Series<Object?>>? liveSeries(DataFrame frame, FrameSegment chunk) {
  final deleted = frame.deleted[chunk.id];
  if (deleted == null || !deleted.any) {
    return {
      for (final column in frame.schema) column.name: column.series(chunk),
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
    for (final column in frame.schema)
      column.name:
          Gatherer.of(column, [column.series(chunk)]).build(sourceOf, rowOf),
  };
}

/// Reads .vctr [bytes]; see [DataFrame.fromVectored].
DataFrame readVctr(Uint8List bytes,
    {required bool verify, WorkerPool? workers, String? path}) {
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
  final origin = path == null ? null : VctrOrigin(path, schema: frame.schema);
  for (final (block, k, deletes)
      in _manifestOf(data, headerLength, reader.intact)) {
    final added = reader.addBlock(frame, block,
        only: k, deleted: deletes == 0 ? null : reader.deletesAt(deletes));
    if (origin != null) {
      final chunk = added.single;
      final deleted = frame.deleted[chunk.id];
      origin.chunks[chunk.id] = (
        block,
        k,
        {...chunk.columns},
        deletes,
        deleted == null ? null : Uint32List.fromList(deleted.words),
      );
    }
  }
  frame.vctrOrigin = origin;
  return frame;
}

/// The chunks of the .vctr file in [data], whose header ends at
/// [headerLength]: the manifest in its footer, or, while a file is being
/// written and has none, the manifest of the last footer passed and the
/// blocks written after it. The last of those blocks counts only when it
/// matches its checksum, by [intact]: a crash can leave a block whose
/// length was written but not all of what it covers.
List<ChunkEntry> _manifestOf(
    ByteData data, int headerLength, bool Function(int at, int length) intact) {
  final end = data.lengthInBytes;
  if (end >= headerLength + 24 &&
      data.getUint32(end - 8, Endian.little) == _endMagic) {
    return _footerEntries(data, data.getUint64(end - 24, Endian.little));
  }
  var manifest = <ChunkEntry>[];
  var at = headerLength;
  // from the last commit on: what came before it is whole
  if (_committed(data, headerLength) case (final committed, final footerAt)) {
    manifest = _footerEntries(data, footerAt);
    at = committed;
  }
  while (at + 16 <= end) {
    final magic = data.getUint32(at, Endian.little);
    if (magic == _footerMagic) {
      final span = _footerSpan(data, at);
      if (at + span > end) break;
      manifest = _footerEntries(data, at);
      at += span;
    } else if (magic == _deletesMagic) {
      at += data.getUint64(at + 8, Endian.little);
    } else if (magic == _blockMagic && at + 40 <= end) {
      final length = data.getUint64(at + 8, Endian.little);
      if (at + length > end) break;
      final next = at + length + 4 > end
          ? 0
          : data.getUint32(at + length, Endian.little);
      if (next != _blockMagic &&
          next != _footerMagic &&
          next != _deletesMagic &&
          !intact(at, length)) {
        break;
      }
      if (data.getUint32(at + 36, Endian.little) & _savedBlock == 0) {
        final chunks = data.getUint32(at + 24, Endian.little);
        for (var k = 0; k < chunks; k++) {
          manifest.add((at, k, 0));
        }
      }
      at += length;
    } else {
      break;
    }
  }
  return manifest;
}

List<ChunkEntry> _footerEntries(ByteData data, int footerAt) {
  final count = data.getUint64(footerAt + 8, Endian.little);
  return [
    for (var i = 0; i < count; i++)
      (
        data.getUint64(footerAt + 16 + 24 * i, Endian.little),
        data.getUint32(footerAt + 24 + 24 * i, Endian.little),
        data.getUint64(footerAt + 32 + 24 * i, Endian.little),
      ),
  ];
}

/// Where one chunk lives in a .vctr file: its block and position there,
/// its series as stored, and the record of its deleted rows with the flags
/// that record holds.
typedef SavedChunk = (
  int block,
  int position,
  Map<String, Series<Object?>> series,
  int deletesAt,
  Uint32List? deletes,
);

/// Where the chunks of a table opened from a .vctr file came from, so
/// saving writes only what changed.
final class VctrOrigin {
  final String path;
  final Schema schema;

  // per chunk id: its block, its position there, and its series as read
  final Map<int, SavedChunk> chunks = {};

  VctrOrigin(this.path, {required this.schema});
}

/// Appends [frame]'s changes to the file it was opened from.
void _saveVctr(DataFrame frame) {
  final origin = frame.vctrOrigin;
  if (origin == null) {
    throw StateError('Only tables opened with VectoredFile.open save their '
        'changes; write others with toVectored');
  }
  if (!frame.schema.sameColumns(origin.schema)) {
    throw StateError('The columns changed since the file was opened; write '
        'a new file with toVectored');
  }
  frame.flushPending();
  final writer = VectoredWriter.append(origin.path);
  final inner = writer._writer;
  final manifest = <ChunkEntry>[];
  final saved = <int, SavedChunk>{};

  /// The record of [chunk]'s deleted rows: the one saved before when they
  /// have not changed, else a new one; 0 when there are none.
  (int, Uint32List?) deletesOf(FrameSegment chunk, SavedChunk? before) {
    final deleted = frame.deleted[chunk.id];
    if (deleted == null || !deleted.any) return (0, null);
    final words = deleted.words;
    final previous = before?.$5;
    if (before != null && before.$4 != 0 && previous != null) {
      var same = previous.length == words.length;
      for (var i = 0; same && i < words.length; i++) {
        same = previous[i] == words[i];
      }
      if (same) return (before.$4, previous);
    }
    return (inner.addDeletes(deleted), Uint32List.fromList(words));
  }

  // chunks changed since the file was read, written whole, deleted rows
  // and all, so each stays one with its chunk in memory
  var pending = <FrameSegment>[];
  void flush() {
    if (pending.isEmpty) return;
    final at = inner.addBlock([
      for (final chunk in pending)
        {for (final column in inner.schema) column.name: column.series(chunk)},
    ], saved: true);
    for (var k = 0; k < pending.length; k++) {
      final chunk = pending[k];
      final (deletesAt, deletes) = deletesOf(chunk, null);
      manifest.add((at, k, deletesAt));
      saved[chunk.id] = (at, k, {...chunk.columns}, deletesAt, deletes);
    }
    pending = [];
  }

  for (final chunk in frame.chunks) {
    final deleted = frame.deleted[chunk.id];
    if (deleted != null && deleted.count == chunk.length) continue;
    final known = origin.chunks[chunk.id];
    final same = known != null &&
        frame.schema.every((column) =>
            identical(chunk.columns[column.name], known.$3[column.name]));
    if (!same) {
      pending.add(chunk);
      continue;
    }
    flush();
    final (deletesAt, deletes) = deletesOf(chunk, known);
    manifest.add((known.$1, known.$2, deletesAt));
    saved[chunk.id] = (known.$1, known.$2, known.$3, deletesAt, deletes);
  }
  flush();
  inner.manifest = manifest;
  writer.close();
  origin.chunks
    ..clear()
    ..addAll(saved);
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

  /// Saves this table's changes to the .vctr file it was opened from with
  /// [VectoredFile.open], appending only what changed: edited and added
  /// chunks in new blocks, deleted rows of other chunks in small records,
  /// then a new footer. Saving again appends again; [VectoredFile.compact]
  /// rewrites a file without what saves left behind.
  void saveChanges() => _saveVctr(this);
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
      readVctr(mapFile(path), verify: verify, workers: workers, path: path);

  /// Rewrites the .vctr file at [path] holding only its table's live
  /// rows, without the old footers and replaced chunks that saving
  /// changes leaves behind. Nothing may have the file mapped meanwhile.
  static void compact(String path, {int blockRows = 65536}) {
    final reading = openFile(path);
    final Uint8List bytes;
    try {
      bytes = reading.read(0, reading.length);
    } finally {
      reading.close();
    }
    final compacted =
        readVctr(bytes, verify: true).toVectored(blockRows: blockRows);
    final temporary = '$path.compacting';
    final writing = openFile(temporary, create: true);
    try {
      writing.write(compacted);
      writing.flush();
    } finally {
      writing.close();
    }
    replaceFile(temporary, path);
  }

  /// A table following the .vctr file at [path] as a [VectoredWriter]
  /// adds to it, holding what is there now.
  static VectoredFollower follow(String path, {WorkerPool? workers}) =>
      VectoredFollower._(path, workers)..refresh();
}

/// Brings a table read block by block, by a [VectoredStream] or a
/// [VectoredFollower], up to each manifest the file gains.
///
/// Saved changes arrive as records a reader passes over: chunks written
/// again whole, and records of deleted rows. A manifest then names every
/// chunk of the table in order. Chunks it still names keep their place
/// and take its deleted rows; chunks written again turn into their new
/// version by edits, as an edit never changes a chunk's length; new
/// chunks at the end are added. Everything goes through the table's own
/// paths, so watches, indexes, rules and totals all hear of it. When the
/// manifest can't be matched that way, every row is deleted and its
/// chunks are added in order.
final class _ManifestSync {
  final List<Column<Object?>> columns;
  final Set<String> tracked;

  // where each chunk of the table came from: its block and position there
  final Map<int, (int, int)> _sourceOf = {};

  // saved blocks and delete records passed over, by where they start
  final Map<int, Uint8List> _kept = {};

  // the last manifest applied, by where it starts
  int _applied = -1;

  _ManifestSync(this.columns, this.tracked);

  /// Notes that the block at [offset] brought [chunks].
  void blockAdded(int offset, List<FrameSegment> chunks) {
    for (var k = 0; k < chunks.length; k++) {
      _sourceOf[chunks[k].id] = (offset, k);
    }
  }

  /// Keeps the saved record at [offset], which a manifest may name.
  void keep(int offset, Uint8List record) =>
      _kept[offset] = Uint8List.fromList(record);

  /// Applies the manifest of the footer at [offset], read from [footer];
  /// returns how many rows were added.
  int apply(DataFrame frame, int offset, ByteData footer) {
    if (offset == _applied) return 0;
    _applied = offset;
    final manifest = _footerEntries(footer, 0);
    final current = [
      for (final chunk in frame.chunks)
        if (_sourceOf[chunk.id] case final source?) (chunk, source),
    ];
    final at = {
      for (var i = 0; i < current.length; i++) current[i].$2: i,
    };
    final entries = [
      for (final entry in manifest)
        if (at.containsKey((entry.$1, entry.$2)) || _kept.containsKey(entry.$1))
          entry,
    ];
    // the chunks the manifest keeps, which must come in the same order
    final keptAt = <int>[];
    for (final entry in entries) {
      final i = at[(entry.$1, entry.$2)];
      if (i == null) continue;
      if (keptAt.isNotEmpty && i <= keptAt.last) {
        return _replaceAll(frame, current, entries);
      }
      keptAt.add(i);
    }
    // between kept chunks: old chunks gone, new ones in their place
    final plan = <void Function()>[];
    var added = 0;
    var old = 0;
    var next = 0;
    for (var gap = 0; gap <= keptAt.length; gap++) {
      final end = gap < keptAt.length ? keptAt[gap] : current.length;
      final goneChunks = current.sublist(old, end);
      final fresh = <ChunkEntry>[];
      while (next < entries.length &&
          at[(entries[next].$1, entries[next].$2)] == null) {
        fresh.add(entries[next++]);
      }
      final last = gap == keptAt.length;
      final pairs =
          goneChunks.length < fresh.length ? goneChunks.length : fresh.length;
      if (!last && fresh.isNotEmpty && goneChunks.length != fresh.length) {
        return _replaceAll(frame, current, entries);
      }
      for (var p = 0; p < pairs; p++) {
        final (chunk, _) = goneChunks[p];
        final series = _seriesOf(fresh[p]);
        if (series == null || series.$1.values.first.length != chunk.length) {
          return _replaceAll(frame, current, entries);
        }
        final entry = fresh[p];
        plan.add(() => _becomes(frame, chunk, series.$1, entry));
      }
      for (final (chunk, _) in goneChunks.skip(pairs)) {
        plan.add(() => _deleteAll(frame, chunk));
      }
      for (final entry in fresh.skip(pairs)) {
        plan.add(() => added += _add(frame, entry));
      }
      if (!last) {
        final (chunk, _) = current[end];
        final entry = entries[next++];
        plan.add(() => _setDeletes(frame, chunk, _deletesOf(entry)));
      }
      old = end + 1;
    }
    frame.withoutRuleChecks(() {
      for (final step in plan) {
        step();
      }
    });
    frame.settleChanges();
    _forgetUnnamed(entries);
    return added;
  }

  /// Deletes every row read from the file, then adds the manifest's
  /// chunks in order.
  int _replaceAll(DataFrame frame, List<(FrameSegment, (int, int))> current,
      List<ChunkEntry> entries) {
    var added = 0;
    frame.withoutRuleChecks(() {
      for (final (chunk, _) in current) {
        _deleteAll(frame, chunk);
      }
      for (final entry in entries) {
        added += _add(frame, entry);
      }
    });
    frame.settleChanges();
    _forgetUnnamed(entries);
    return added;
  }

  /// Lets go of saved records no longer needed: every chunk the manifest
  /// names is now in the table, and later manifests only name delete
  /// records this one names, or newer ones.
  void _forgetUnnamed(List<ChunkEntry> entries) {
    final named = {for (final (_, _, deletes) in entries) deletes};
    _kept.removeWhere((offset, _) => !named.contains(offset));
  }

  /// Chunk [entry]'s series and length, read from the block kept for it,
  /// or null when there is none.
  (Map<String, Series<Object?>>, int)? _seriesOf(ChunkEntry entry) {
    final block = _kept[entry.$1];
    if (block == null) return null;
    final scratch = DataFrame(columns, tracked: const []);
    _VctrReader(block, columns, tracked, verify: true)
        .addBlock(scratch, 0, only: entry.$2);
    final chunk = scratch.chunks.single;
    return ({...chunk.columns}, chunk.length);
  }

  Bitset? _deletesOf(ChunkEntry entry) {
    if (entry.$3 == 0) return null;
    final record = _kept[entry.$3];
    if (record == null) {
      throw const FormatException('A .vctr manifest names a missing delete '
          'record');
    }
    return _VctrReader(record, columns, tracked, verify: false).deletesAt(0);
  }

  /// Turns [chunk] into chunk [entry], whose [series] has as many rows,
  /// by editing the rows that differ.
  ///
  /// Only live rows are edited, so totals and watches stay right: a
  /// deleted row that differs comes back for its edit, then leaves again
  /// if the new version deletes it, so a later manifest that restores it
  /// finds its new values.
  void _becomes(DataFrame frame, FrameSegment chunk,
      Map<String, Series<Object?>> series, ChunkEntry entry) {
    final schema = frame.schema;
    final deletes = _deletesOf(entry);
    for (var row = 0; row < chunk.length; row++) {
      final edits = <int, Object?>{};
      for (var c = 0; c < schema.length; c++) {
        final column = schema.columns[c];
        final value = series[column.name]!.valueAt(row);
        if (!_same(column.valueAt(chunk, row), value)) edits[c] = value;
      }
      final want = deletes != null && deletes[row];
      var have = frame.deleted[chunk.id]?[row] ?? false;
      if (edits.isNotEmpty) {
        if (have) {
          frame.restoreStored(chunk, row);
          have = false;
        }
        frame.editStored(chunk, row, null, edits);
      }
      if (want && !have) {
        frame.deleteStored(chunk, row);
      } else if (!want && have) {
        frame.restoreStored(chunk, row);
      }
    }
    _sourceOf[chunk.id] = (entry.$1, entry.$2);
  }

  /// Deletes and restores rows of [chunk] until its deleted rows are
  /// [deletes].
  void _setDeletes(DataFrame frame, FrameSegment chunk, Bitset? deletes) {
    final deleted = frame.deleted[chunk.id];
    if (deleted == null && (deletes == null || !deletes.any)) return;
    for (var row = 0; row < chunk.length; row++) {
      final want = deletes != null && deletes[row];
      final have = deleted != null && deleted[row];
      if (want && !have) {
        frame.deleteStored(chunk, row);
      } else if (!want && have) {
        frame.restoreStored(chunk, row);
      }
    }
  }

  void _deleteAll(DataFrame frame, FrameSegment chunk) {
    _setDeletes(frame, chunk, Bitset.filled(chunk.length, true));
    _sourceOf.remove(chunk.id);
  }

  /// Adds chunk [entry] at the end; returns its live rows.
  int _add(DataFrame frame, ChunkEntry entry) {
    final block = _kept[entry.$1];
    if (block == null) return 0; // a chunk a window let go of
    final reader = _VctrReader(block, columns, tracked, verify: true);
    final chunks =
        reader.addBlock(frame, 0, only: entry.$2, deleted: _deletesOf(entry));
    for (final chunk in chunks) {
      _sourceOf[chunk.id] = (entry.$1, entry.$2);
    }
    return reader.arrived;
  }

  static bool _same(Object? a, Object? b) {
    if (a is double && b is double && a.isNaN && b.isNaN) return true;
    if (a is Uint8List && b is Uint8List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }
    return a == b;
  }
}

/// Builds a table from .vctr bytes as they arrive, from a socket, a
/// download or a file being written.
///
/// Each block joins [frame] once all of it has come, and matches its
/// checksum when [verify] is set (the default), so a reader never sees
/// half a block. Tables built on the frame, such as sorted indexes and
/// live groups, keep up as blocks arrive.
///
/// ```dart
/// final stream = VectoredStream();
/// await for (final bytes in socket) {
///   stream.add(bytes);
///   print(stream.frame.length);
/// }
/// ```
final class VectoredStream {
  /// Whether each block is checked against its checksum before it joins.
  final bool verify;
  final WorkerPool? _workers;
  Uint8List _pending = Uint8List(0);
  int _start = 0; // where unread bytes start in [_pending]
  int _length = 0; // where they end
  int _offset = 0; // where [_start] is in the file
  DataFrame? _frame;
  _VctrReader? _reader;
  _ManifestSync? _sync;
  bool _ended = false;

  VectoredStream({this.verify = true, WorkerPool? workers})
      : _workers = workers;

  /// Whether the schema has come, so [frame] exists.
  bool get hasFrame => _frame != null;

  /// The table so far.
  DataFrame get frame =>
      _frame ?? (throw StateError('The schema has not arrived yet'));

  /// Whether the footer has come: the writer finished.
  bool get isFinished => _ended;

  /// Takes the next [bytes]; returns how many rows joined [frame].
  int add(List<int> bytes) {
    _append(bytes);
    var added = 0;
    while (true) {
      final available = _length - _start;
      final view = Uint8List.sublistView(_pending, _start, _length);
      final reader = _reader;
      if (reader == null) {
        if (available < 12) return added;
        final headerLength =
            ByteData.sublistView(view).getUint32(8, Endian.little);
        if (available < headerLength) return added;
        final (columns, tracked, chunkSize, _) = _vctrHeader(view);
        _frame = DataFrame(columns,
            chunkSize: chunkSize < 1 ? 1024 : chunkSize,
            tracked: [
              for (final column in columns)
                if (tracked.contains(column.name)) column as Column<num?>,
            ],
            workers: _workers);
        _reader = _VctrReader(Uint8List(0), columns, tracked, verify: false);
        _sync = _ManifestSync(columns, tracked);
        _skip(headerLength);
        continue;
      }
      if (available < 16) return added;
      final data = ByteData.sublistView(view);
      final magic = data.getUint32(0, Endian.little);
      final sync = _sync!;
      if (magic == _footerMagic) {
        final span = _footerSpan(data, 0);
        if (available < span) return added;
        // a manifest: saved changes take effect
        added += sync.apply(frame, _offset, data);
        // the end, unless the file was appended to after it
        if (available == span) {
          _ended = true;
          return added;
        }
        _ended = false;
        _skip(span);
        continue;
      }
      if (magic == _deletesMagic) {
        final length = data.getUint64(8, Endian.little);
        if (available < length) return added;
        // saved deletes, which a later manifest names
        sync.keep(_offset, Uint8List.sublistView(view, 0, length));
        _skip(length);
        continue;
      }
      if (magic != _blockMagic) {
        throw const FormatException('A .vctr stream holds something that '
            'is not a block');
      }
      final length = data.getUint64(8, Endian.little);
      if (available < length) return added;
      if (available >= 40 &&
          data.getUint32(36, Endian.little) & _savedBlock != 0) {
        // saved changes, which a later manifest names
        sync.keep(_offset, Uint8List.sublistView(view, 0, length));
        _skip(length);
        continue;
      }
      // a block of its own, aligned so typed views can wrap it
      final block = Uint8List.fromList(Uint8List.sublistView(view, 0, length));
      final blockReader =
          _VctrReader(block, reader.columns, reader.tracked, verify: verify);
      sync.blockAdded(_offset, blockReader.addBlock(frame, 0));
      added += blockReader.arrived;
      _skip(length);
    }
  }

  void _skip(int bytes) {
    _start += bytes;
    _offset += bytes;
  }

  void _append(List<int> bytes) {
    final unread = _length - _start;
    if (_length + bytes.length > _pending.length) {
      var size = _pending.isEmpty ? 1 << 16 : _pending.length;
      while (size < unread + bytes.length) {
        size *= 2;
      }
      final grown = Uint8List(size)..setRange(0, unread, _pending, _start);
      _pending = grown;
      _length = unread;
      _start = 0;
    }
    _pending.setRange(_length, _length + bytes.length, bytes);
    _length += bytes.length;
  }
}

/// Writes a .vctr file a block at a time, for tables that grow.
///
/// Each [add] writes whole blocks and flushes them, so a
/// [VectoredFollower] or another process can read them straight away;
/// [close] writes the footer. A file left open, as after a crash, still
/// reads: readers walk its blocks, and [VectoredWriter.append] carries on
/// after the last whole block.
///
/// ```dart
/// final writer = VectoredWriter.create('ticks.vctr', [time, price]);
/// writer.add(batch);
/// writer.close();
/// ```
final class VectoredWriter {
  final FileAccess _file;
  final VctrWriter _writer;
  // version 1 files have no commit slots
  final bool _commits;
  bool _closed = false;

  VectoredWriter._(this._file, this._writer, this._commits);

  /// Starts a new file at [path] for tables of [columns], replacing any
  /// file there. Numeric columns are tracked unless [tracked] says which:
  /// their totals are written with every block.
  factory VectoredWriter.create(String path, List<Column<Object?>> columns,
      {Iterable<Column<num?>>? tracked, int chunkSize = 1024}) {
    validateChunkSize(chunkSize);
    final schema = Schema.internal(columns);
    final names = tracked == null
        ? {
            for (final column in columns)
              if (column.kind.isNumeric) column.name,
          }
        : {for (final column in tracked) column.name};
    final file = openFile(path, create: true);
    final writer = VctrWriter(schema, names, chunkSize, emit: file.write);
    file.flush();
    return VectoredWriter._(file, writer, true);
  }

  /// Carries on writing the file at [path], after its last whole block.
  /// Its footer stays, passed over by readers, and [close] writes a new
  /// one; any part of a block a crash left behind is cut off.
  factory VectoredWriter.append(String path) {
    final reading = openFile(path);
    (List<Column<Object?>>, Set<String>, int, int) header;
    var manifest = <ChunkEntry>[];
    var end = 0;
    var torn = false;
    var commits = false;
    try {
      final length = reading.length;
      final start = reading.read(0, length < 4096 ? length : 4096);
      final headerLength = start.length >= 12
          ? ByteData.sublistView(start).getUint32(8, Endian.little)
          : 0;
      header = _vctrHeader(
          headerLength <= start.length ? start : reading.read(0, headerLength));
      end = header.$4;
      commits = _versionOf(ByteData.sublistView(start)) >= 2;
      // from the last commit on: what came before it is whole
      final headerEnd = end;
      for (final (committed, _) in commits
          ? commitsOf(Uint8List.sublistView(
              start, _commitSlots, _commitSlots + 2 * _commitSlotBytes))
          : const <(int, int)>[]) {
        if (committed > length || committed < headerEnd + 24) continue;
        final trailer = ByteData.sublistView(reading.read(committed - 24, 24));
        final footerAt = trailer.getUint64(0, Endian.little);
        final footerLength = trailer.getUint64(8, Endian.little);
        if (trailer.getUint32(16, Endian.little) == _endMagic &&
            footerAt >= headerEnd &&
            footerAt + footerLength + 24 == committed) {
          manifest = _footerEntries(
              ByteData.sublistView(reading.read(footerAt, footerLength)), 0);
          end = committed;
          break;
        }
      }
      final tail = length >= end + 24
          ? ByteData.sublistView(reading.read(length - 24, 24))
          : null;
      if (tail != null && tail.getUint32(16, Endian.little) == _endMagic) {
        // finished: the footer holds the manifest, and stays where it is
        final footerAt = tail.getUint64(0, Endian.little);
        final footerLength = tail.getUint64(8, Endian.little);
        manifest = _footerEntries(
            ByteData.sublistView(reading.read(footerAt, footerLength)), 0);
        end = length;
      } else {
        // left open: walk what was written; the last block must match its
        // checksum
        while (end + 16 <= length) {
          final top = ByteData.sublistView(
              reading.read(end, end + 40 <= length ? 40 : 16));
          final magic = top.getUint32(0, Endian.little);
          if (magic == _footerMagic) {
            final span = _footerSpan(top, 0);
            if (end + span > length) break;
            manifest = _footerEntries(
                ByteData.sublistView(reading.read(end, span - 24)), 0);
            end += span;
            continue;
          }
          if (magic == _deletesMagic) {
            final size = top.getUint64(8, Endian.little);
            if (end + size > length) break;
            end += size;
            continue;
          }
          if (magic != _blockMagic || top.lengthInBytes < 40) break;
          final size = top.getUint64(8, Endian.little);
          if (end + size > length) break;
          final next = end + size;
          final following = next + 4 > length
              ? 0
              : ByteData.sublistView(reading.read(next, 4))
                  .getUint32(0, Endian.little);
          if (following != _blockMagic &&
              following != _footerMagic &&
              following != _deletesMagic) {
            final reader = _VctrReader(
                reading.read(end, size), header.$1, header.$2,
                verify: false);
            if (!reader.intact(0, size)) break;
          }
          if (top.getUint32(36, Endian.little) & _savedBlock == 0) {
            final chunks = top.getUint32(24, Endian.little);
            for (var k = 0; k < chunks; k++) {
              manifest.add((end, k, 0));
            }
          }
          end = next;
        }
        torn = end < length;
      }
    } finally {
      reading.close();
    }
    final (columns, tracked, chunkSize, _) = header;
    final file = openFile(path, write: true);
    if (torn) end = _passOver(file, end);
    final writer = VctrWriter(Schema.internal(columns), tracked, chunkSize,
        emit: file.write, length: end, manifest: manifest);
    return VectoredWriter._(file, writer, commits);
  }

  /// Marks the bytes a crash left half written, from [end] on, as a
  /// record readers pass over, and returns where writing carries on.
  ///
  /// Nothing is cut off: a file mapped into memory cannot shrink on some
  /// systems, and shrinking one mapped elsewhere can break its readers.
  /// The record is a deletes record no manifest names, padded to a whole
  /// record; the padding is flushed before the record's header, so a
  /// crash between them leaves bytes the next append passes over again.
  static int _passOver(FileAccess file, int end) {
    final length = file.length;
    final after = _aligned(length > end + 16 ? length : end + 16);
    if (after > length) file.write(Uint8List(after - length));
    file.flush();
    final header = ByteData(16)
      ..setUint32(0, _deletesMagic, Endian.little)
      ..setUint64(8, after - end, Endian.little);
    file.writeAt(end, header.buffer.asUint8List());
    file.flush();
    return after;
  }

  /// The columns this file holds.
  Schema get schema => _writer.schema;

  /// Writes [rows]' live rows, in blocks of about [blockRows] rows, and
  /// flushes them to the file. [rows] must have this file's columns.
  void add(DataFrame rows, {int blockRows = 65536}) {
    if (_closed) throw StateError('The writer is closed');
    RangeError.checkValueInInterval(blockRows, 1, 1 << 30, 'blockRows');
    if (!rows.schema.sameColumns(_writer.schema)) {
      throw ArgumentError('Rows must have the columns ${_writer.schema}, '
          'not ${rows.schema}');
    }
    _writer.addFrame(rows, blockRows);
    _file.flush();
  }

  /// Writes the footer and closes the file.
  void close() {
    if (_closed) return;
    _closed = true;
    // what the footer names reaches the disk before the footer does: a
    // disk may store writes out of order, and a footer stored first would
    // name blocks that are not there
    _file.flush();
    _writer.finish();
    _file.flush();
    if (_commits) _commit();
    _file.close();
  }

  /// Names the file whole up to its end, in the slot the last commit did
  /// not use, once everything before it is on disk.
  void _commit() {
    final slots = _file.read(_commitSlots, 2 * _commitSlotBytes);
    final commits = commitsOf(slots);
    final sequence = (commits.isEmpty ? 0 : commits.first.$2) + 1;
    _file.writeAt(_commitSlots + ((sequence - 1) & 1) * _commitSlotBytes,
        commitSlot(_file.length, sequence));
    _file.flush();
  }
}

/// A table that follows a .vctr file as a [VectoredWriter] adds to it.
///
/// [refresh] reads the blocks written since the last look. A block only
/// joins once all of it is written and matches its checksum, so the table
/// never holds half a block. Sorted indexes, live groups and tracked
/// totals built on [frame] keep up as it grows.
///
/// ```dart
/// final ticks = VectoredFile.follow('ticks.vctr');
/// final byPrice = ticks.frame.index(price);
/// ticks.watch().listen((rows) => print(byPrice.highest(5)));
/// ```
final class VectoredFollower {
  /// The file being followed.
  final String path;
  final WorkerPool? _workers;
  DataFrame? _frame;
  List<Column<Object?>> _columns = const [];
  Set<String> _tracked = const {};
  int _position = 0;
  int _failedAt = -1; // a block that did not match its checksum
  _ManifestSync? _sync;

  VectoredFollower._(this.path, this._workers);

  /// The table so far.
  DataFrame get frame =>
      _frame ?? (throw StateError('$path holds no schema yet'));

  /// Whether the schema has been read, so [frame] exists.
  bool get hasFrame => _frame != null;

  /// Reads the whole blocks written since the last look into [frame];
  /// returns how many rows joined.
  int refresh() {
    final file = openFile(path);
    try {
      final length = file.length;
      if (_frame == null) {
        if (length < 12) return 0;
        final headerLength =
            ByteData.sublistView(file.read(0, 12)).getUint32(8, Endian.little);
        if (length < headerLength) return 0;
        final (columns, tracked, chunkSize, _) =
            _vctrHeader(file.read(0, headerLength));
        _columns = columns;
        _tracked = tracked;
        _frame = DataFrame(columns,
            chunkSize: chunkSize < 1 ? 1024 : chunkSize,
            tracked: [
              for (final column in columns)
                if (tracked.contains(column.name)) column as Column<num?>,
            ],
            workers: _workers);
        _position = headerLength;
        _sync = _ManifestSync(columns, tracked);
      }
      final frame = _frame!;
      final sync = _sync!;
      var arrived = 0;
      while (_position + 40 <= length) {
        final top = ByteData.sublistView(file.read(_position, 40));
        final magic = top.getUint32(0, Endian.little);
        if (magic == _footerMagic) {
          final span = _footerSpan(top, 0);
          if (_position + span > length) break;
          // a manifest: saved changes take effect
          arrived += sync.apply(frame, _position,
              ByteData.sublistView(file.read(_position, span)));
          // finished, unless appended to after it
          if (_position + span == length) break;
          _position += span;
          continue;
        }
        if (magic == 0) break; // the file grew before its bytes came
        if (magic == _deletesMagic) {
          final size = top.getUint64(8, Endian.little);
          if (_position + size > length) break;
          // saved deletes, which a later manifest names
          sync.keep(_position, file.read(_position, size));
          _position += size;
          continue;
        }
        if (magic != _blockMagic) {
          throw FormatException('$path holds something that is not a block '
              'at byte $_position');
        }
        final size = top.getUint64(8, Endian.little);
        if (_position + size > length) break; // still being written
        if (top.getUint32(36, Endian.little) & _savedBlock != 0) {
          // saved changes, which a later manifest names
          sync.keep(_position, file.read(_position, size));
          _position += size;
          continue;
        }
        final block = file.read(_position, size);
        final reader = _VctrReader(block, _columns, _tracked, verify: false);
        if (!reader.intact(0, size)) {
          // still being written, unless it is still wrong once more follows
          if (_failedAt == _position && length > _position + size) {
            throw FormatException('A block of $path does not match its '
                'checksum at byte $_position');
          }
          _failedAt = _position;
          break;
        }
        sync.blockAdded(_position, reader.addBlock(frame, 0));
        arrived += reader.arrived;
        _position += size;
      }
      return arrived;
    } finally {
      file.close();
    }
  }

  /// Refreshes every [every] while listened to, giving how many rows
  /// joined each time any did.
  Stream<int> watch({Duration every = const Duration(seconds: 1)}) =>
      Stream.periodic(every, (_) => refresh()).where((rows) => rows > 0);
}
