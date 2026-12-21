// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';
import 'bitset.dart';
import 'double_tensor.dart';
import 'float_tensor.dart';
import 'int_tensor.dart';
import 'long_tensor.dart';
import 'series.dart';
import 'text_series.dart';
import 'condition.dart';
import 'expr.dart';
import 'schema.dart';
import 'time.dart';
import 'data_frame.dart';

/// One column or expression to sort by, with its direction and where nulls
/// go.
///
/// Build one from a column handle or an expression:
///
/// ```dart
/// frame.sort([price.desc, name.asc]);
/// frame.sort([email.asc.nullsFirst]);
/// frame.sort([(price * qty).desc]);
/// ```
final class SortKey {
  /// The column or expression to sort by.
  final Expr<Object?> source;

  /// Whether larger values come first.
  final bool descending;

  /// Whether rows without a value come before the others.
  final bool placesNullsFirst;

  /// Meant for use inside Vectored; it may change between versions.
  const SortKey.internal(this.source, this.descending, this.placesNullsFirst);

  /// The same key, with rows that hold no value placed first.
  SortKey get nullsFirst => SortKey.internal(source, descending, true);

  @override
  String toString() => '$source ${descending ? 'desc' : 'asc'}'
      '${placesNullsFirst ? ' nulls first' : ''}';
}

// order-preserving 64-bit keys

const int _signBit = 1 << 63;

/// Turns a value into a 64-bit int whose signed order matches the value
/// order, so every column type sorts with the same integer code.
///
/// Whole numbers map to themselves. Decimals use their IEEE bits with the
/// magnitude bits flipped for negatives; `-0.0` sorts with `0.0` and NaN
/// sorts after infinity. Text uses its first 8 UTF-8 bytes, big-endian,
/// and needs a full byte comparison when two prefixes tie.
final class KeyCodec {
  static final ByteData _scratch = ByteData(8);

  static int ofDouble(double value) {
    if (value == 0) value = 0.0;
    // positive quiet NaN; double.nan may carry the sign bit
    if (value.isNaN) return _nanKey;
    _scratch.setFloat64(0, value);
    final bits = _scratch.getInt64(0);
    return bits >= 0 ? bits : bits ^ 0x7FFFFFFFFFFFFFFF;
  }

  static int ofBytes(Uint8List bytes, int start, int end) {
    var key = 0;
    for (var i = 0; i < 8; i++) {
      key = (key << 8) | (start + i < end ? bytes[start + i] : 0);
    }
    // unsigned byte order to signed int order
    return key ^ _signBit;
  }

  /// Returns the key of [value] stored in a column of [kind].
  static int of(ColumnKind kind, Object value) => switch (kind) {
        ColumnKind.ints || ColumnKind.longs => value as int,
        ColumnKind.floats => ofDouble(toFloat32(value as double)),
        ColumnKind.doubles => ofDouble(value as double),
        ColumnKind.bools => (value as bool) ? 1 : 0,
        ColumnKind.dateTimes ||
        ColumnKind.dates ||
        ColumnKind.durations =>
          encodeTime(kind, value),
        ColumnKind.strings => () {
            final bytes = utf8.encode(value as String);
            return ofBytes(bytes, 0, bytes.length);
          }(),
        ColumnKind.bytes => () {
            final bytes = value as Uint8List;
            return ofBytes(bytes, 0, bytes.length);
          }(),
      };
}

/// Compares two UTF-8 byte ranges in byte order, shorter first on a tie.
int compareBytes(
    Uint8List a, int aStart, int aEnd, Uint8List b, int bStart, int bEnd) {
  final aLength = aEnd - aStart;
  final bLength = bEnd - bStart;
  final shared = aLength < bLength ? aLength : bLength;
  for (var i = 0; i < shared; i++) {
    final difference = a[aStart + i] - b[bStart + i];
    if (difference != 0) return difference;
  }
  return aLength - bLength;
}

/// The live rows of a frame, numbered 0 to [length] - 1.
final class RowSet {
  final List<FrameSegment> chunks;
  final Int32List chunkOf;
  final Int32List rowOf;

  // rows of chunk c are numbered up to chunkEnds[c], exclusive
  final Int32List chunkEnds;

  RowSet._(this.chunks, this.chunkOf, this.rowOf, this.chunkEnds);

  factory RowSet.live(DataFrame frame) {
    frame.flushPending();
    final chunks = frame.chunks;
    final total = frame.length;
    final chunkOf = Int32List(total);
    final rowOf = Int32List(total);
    final chunkEnds = Int32List(chunks.length);
    var at = 0;
    for (var c = 0; c < chunks.length; c++) {
      final chunk = chunks[c];
      final deleted = frame.deleted[chunk.id];
      for (var row = 0; row < chunk.length; row++) {
        if (deleted != null && deleted[row]) continue;
        chunkOf[at] = c;
        rowOf[at] = row;
        at++;
      }
      chunkEnds[c] = at;
    }
    return RowSet._(List.of(chunks), chunkOf, rowOf, chunkEnds);
  }

  int get length => chunkOf.length;
}

/// Returns the order-preserving key of every row of [series], ignoring
/// nulls. Text keys cover bytes `depth` to `depth + 7` of each row.
///
/// One typed loop per storage type; decimals are read as raw bits through
/// an integer view of the same buffer.
Int64List chunkKeysOf(Series<Object?> series, {int depth = 0}) {
  final keys = Int64List(series.length);
  switch (series) {
    case IntSeries(:final tensor):
      final data = tensor.buffer;
      final offset = tensor.offset;
      for (var i = 0; i < keys.length; i++) {
        keys[i] = data[offset + i];
      }
    case LongSeries(:final tensor):
      final data = tensor.buffer;
      final offset = tensor.offset;
      for (var i = 0; i < keys.length; i++) {
        keys[i] = data[offset + i];
      }
    case DoubleSeries(:final tensor):
      final data = tensor.buffer;
      final offset = tensor.offset;
      final bits =
          data.buffer.asInt64List(data.offsetInBytes + offset * 8, keys.length);
      for (var i = 0; i < keys.length; i++) {
        final value = data[offset + i];
        if (value == 0) continue; // 0.0 and -0.0 share key 0
        if (value.isNaN) {
          keys[i] = _nanKey;
          continue;
        }
        final b = bits[i];
        keys[i] = b >= 0 ? b : b ^ 0x7FFFFFFFFFFFFFFF;
      }
    case FloatSeries(:final tensor):
      final data = tensor.buffer;
      final offset = tensor.offset;
      for (var i = 0; i < keys.length; i++) {
        keys[i] = KeyCodec.ofDouble(data[offset + i]);
      }
    case BoolSeries(:final values):
      for (var i = 0; i < keys.length; i++) {
        if (values[i]) keys[i] = 1;
      }
    case StringSeries() || BytesSeries():
      final text = packedOf(series);
      final bytes = text.bytes;
      final offsets = text.offsets;
      for (var i = 0; i < keys.length; i++) {
        keys[i] = KeyCodec.ofBytes(bytes, offsets[i] + depth, offsets[i + 1]);
      }
    case ObjectSeries():
      throw StateError('Cannot sort object columns');
  }
  return keys;
}

const int _nanKey = 0x7FF8000000000000;

/// One sort key's normalized values over a [RowSet].
final class SortColumn {
  final SortKey key;
  final Int64List keys;
  final Bitset? nulls;

  // text tie-breaks
  final List<TextSeries>? _texts;
  final RowSet _rows;

  SortColumn._(this.key, this.keys, this.nulls, this._texts, this._rows);

  factory SortColumn.of(SortKey key, RowSet rows) {
    final keys = Int64List(rows.length);
    Bitset? nulls;
    final isText = key.source.resultKind.isPacked;
    final texts = isText ? <TextSeries>[] : null;
    var at = 0;
    for (var c = 0; c < rows.chunks.length; c++) {
      final series = key.source.series(rows.chunks[c]);
      if (texts != null) texts.add(packedOf(series));
      final end = rows.chunkEnds[c];
      if (at == end) continue;
      final chunkKeys = chunkKeysOf(series);
      final seriesNulls = series.nulls;
      for (; at < end; at++) {
        final row = rows.rowOf[at];
        if (seriesNulls != null && seriesNulls[row]) {
          (nulls ??= Bitset(rows.length)).set(at);
          continue;
        }
        // ~x reverses signed order
        keys[at] = key.descending ? ~chunkKeys[row] : chunkKeys[row];
      }
    }
    return SortColumn._(key, keys, nulls, texts, rows);
  }

  bool get isText => _texts != null;

  /// Orders rows [a] and [b] by this key alone.
  int compare(int a, int b) {
    final nulls = this.nulls;
    if (nulls != null) {
      final aNull = nulls[a];
      final bNull = nulls[b];
      if (aNull || bNull) {
        if (aNull && bNull) return 0;
        return aNull == key.placesNullsFirst ? -1 : 1;
      }
    }
    final keyA = keys[a];
    final keyB = keys[b];
    if (keyA != keyB) return keyA < keyB ? -1 : 1;
    final texts = _texts;
    if (texts == null) return 0;
    final order = _compareText(a, b);
    return key.descending ? -order : order;
  }

  /// Sorts [order] by this text key; see [TextRefiner.sort].
  Int32List sortText(Int32List order) {
    final nulls = this.nulls;
    var sorted = TextRefiner(_texts!, _rows.chunkOf, _rows.rowOf,
            descending: key.descending)
        .sort(order, keys, nulls);
    if (nulls != null) {
      sorted = _partitionNulls(sorted, nulls, key.placesNullsFirst);
    }
    return sorted;
  }

  late final TextRefiner _ascendingText =
      TextRefiner(_texts!, _rows.chunkOf, _rows.rowOf, descending: false);

  int _compareText(int a, int b) => _ascendingText.compare(a, b);
}

/// Runs this short are settled with comparisons, not radix passes.
const int _smallRun = 16;

/// Sorts entries by text with a byte-wise MSD radix sort.
///
/// Entry `i` is row `rowOf[i]` of `texts[textOf[i]]`. Plain arrays only, so
/// the same code serves frame sorts and index builds.
final class TextRefiner {
  final List<TextSeries> texts;
  final Int32List textOf;
  final Int32List rowOf;
  final bool descending;

  TextRefiner(this.texts, this.textOf, this.rowOf, {required this.descending});

  /// Orders entries [a] and [b] by their full bytes.
  int compare(int a, int b) {
    final textA = texts[textOf[a]];
    final textB = texts[textOf[b]];
    final rowA = rowOf[a];
    final rowB = rowOf[b];
    final order = compareBytes(
      textA.bytes,
      textA.offsets[rowA],
      textA.offsets[rowA + 1],
      textB.bytes,
      textB.offsets[rowB],
      textB.offsets[rowB + 1],
    );
    return descending ? -order : order;
  }

  /// Sorts [order] by text, stably.
  ///
  /// The first pass radix-sorts by [prefixes] (bytes 0 to 7, already
  /// reversed when descending); each run that still ties is re-sorted by
  /// the next 8 bytes, until runs are settled. Entries in [skip] are left
  /// unrefined. Only ties deeper than 64 bytes fall back to comparisons.
  Int32List sort(Int32List order, Int64List prefixes, Bitset? skip) {
    final sorted = radixSort(order, prefixes);
    var start = 0;
    while (start < sorted.length) {
      final first = sorted[start];
      final skipped = skip != null && skip[first];
      var end = start + 1;
      while (end < sorted.length &&
          prefixes[sorted[end]] == prefixes[first] &&
          (skip != null && skip[sorted[end]]) == skipped) {
        end++;
      }
      if (!skipped && end - start > 1) _refine(sorted, start, end, 8);
      start = end;
    }
    return sorted;
  }

  /// Re-sorts `order[start, end)`, whose entries tie on bytes before
  /// [depth].
  void _refine(Int32List order, int start, int end, int depth) {
    if (depth > 64) {
      // deep ties are rare; finish them with comparisons
      _byComparison(order, start, end);
      return;
    }
    final count = end - start;
    if (count <= _smallRun) {
      _insertionSort(order, start, end);
      return;
    }
    final runKeys = Int64List(count);
    final local = Int32List(count);
    // each entry's bytes from this slice on: more than 8 needs the next
    // slice; at most 8 settles it here but for its length
    final rest = Int32List(count);
    var anyLonger = false;
    var sameRest = true;
    for (var i = 0; i < count; i++) {
      final entry = order[start + i];
      final text = texts[textOf[entry]];
      final row = rowOf[entry];
      final from = text.offsets[row] + depth;
      final to = text.offsets[row + 1];
      final left = rest[i] = to - from;
      if (left > 0) anyLonger = true;
      if (left != rest[0]) sameRest = false;
      final next = KeyCodec.ofBytes(text.bytes, from, to);
      runKeys[i] = descending ? ~next : next;
      local[i] = i;
    }
    if (!anyLonger) {
      // every entry ended before this slice, equal as far as each goes
      if (!sameRest) _byComparison(order, start, end);
      return;
    }
    final settled = radixSort(local, runKeys);
    final entries =
        Int32List.fromList(Int32List.sublistView(order, start, end));
    for (var i = 0; i < count; i++) {
      order[start + i] = entries[settled[i]];
    }
    var runStart = 0;
    while (runStart < count) {
      final first = rest[settled[runStart]];
      var runEnd = runStart + 1;
      var runMore = first > 8;
      var runSame = true;
      while (runEnd < count &&
          runKeys[settled[runEnd]] == runKeys[settled[runStart]]) {
        final left = rest[settled[runEnd]];
        if (left > 8) runMore = true;
        if (left != first) runSame = false;
        runEnd++;
      }
      if (runEnd - runStart > 1) {
        if (runMore) {
          _refine(order, start + runStart, start + runEnd, depth + 8);
        } else if (!runSame) {
          // equal bytes as far as each goes: slices pad with zero bytes,
          // so only longer entries ending in zero bytes differ
          _byComparison(order, start + runStart, start + runEnd);
        }
      }
      runStart = runEnd;
    }
  }

  /// Sorts `order[start, end)` stably by full comparison.
  void _byComparison(Int32List order, int start, int end) {
    final run = _mergeSort(Int32List.sublistView(order, start, end), compare);
    order.setRange(start, end, run);
  }

  /// Sorts `order[start, end)` by full bytes, stably, for runs too short
  /// to repay a radix pass.
  void _insertionSort(Int32List order, int start, int end) {
    for (var i = start + 1; i < end; i++) {
      final entry = order[i];
      var j = i - 1;
      while (j >= start && compare(order[j], entry) > 0) {
        order[j + 1] = order[j];
        j--;
      }
      order[j + 1] = entry;
    }
  }
}

/// Returns the row order that sorts [rows] by [keys], stably.
///
/// Keys are applied least significant first. Number and flag keys use an
/// LSD radix sort on their 64-bit keys; text keys use an MSD radix sort
/// over 8-byte slices. Both are stable, so earlier keys win and equal rows
/// keep their original order.
Int32List sortedOrder(List<SortColumn> keys, int length) {
  var order = Int32List(length);
  for (var i = 0; i < length; i++) {
    order[i] = i;
  }
  for (final key in keys.reversed) {
    if (key.isText) {
      order = key.sortText(order);
    } else {
      order = radixSort(order, key.keys);
      final nulls = key.nulls;
      if (nulls != null) {
        order = _partitionNulls(order, nulls, key.key.placesNullsFirst);
      }
    }
  }
  return order;
}

/// Returns the [count] rows with the smallest [keys], smallest first, ties
/// in row order. A bounded max-heap on raw keys; no comparator calls.
Int32List topByKeys(Int64List keys, int count) {
  final length = keys.length;
  if (count >= length) {
    final all = Int32List(length);
    for (var i = 0; i < length; i++) {
      all[i] = i;
    }
    return radixSort(all, keys);
  }
  if (count <= 0) return Int32List(0);

  // a row ranks after another on a larger key, or an equal key and later row
  final heap = Int32List(count);
  final heapKeys = Int64List(count);
  var size = 0;
  bool after(int keyA, int rowA, int keyB, int rowB) =>
      keyA > keyB || (keyA == keyB && rowA > rowB);

  for (var row = 0; row < length; row++) {
    final key = keys[row];
    if (size == count) {
      if (!after(heapKeys[0], heap[0], key, row)) continue;
      // replace the worst and sift down
      var at = 0;
      while (true) {
        final left = 2 * at + 1;
        if (left >= size) break;
        final right = left + 1;
        var worst = left;
        if (right < size &&
            after(heapKeys[right], heap[right], heapKeys[left], heap[left])) {
          worst = right;
        }
        if (!after(heapKeys[worst], heap[worst], key, row)) break;
        heap[at] = heap[worst];
        heapKeys[at] = heapKeys[worst];
        at = worst;
      }
      heap[at] = row;
      heapKeys[at] = key;
    } else {
      var at = size++;
      while (at > 0) {
        final parent = (at - 1) >> 1;
        if (!after(key, row, heapKeys[parent], heap[parent])) break;
        heap[at] = heap[parent];
        heapKeys[at] = heapKeys[parent];
        at = parent;
      }
      heap[at] = row;
      heapKeys[at] = key;
    }
  }
  // heap rows are distinct and ascending row order breaks ties, so a
  // stable radix sort of the row-ordered survivors gives the final order
  final rows = Int32List.fromList(heap)..sort();
  return radixSort(rows, keys);
}

/// Stable LSD radix sort of [order] by `keys[order[i]]`, one byte per pass.
///
/// Keys are first shifted down by their minimum, which keeps their order
/// (even when the subtraction wraps) and leaves only the bytes that
/// actually vary. A column of codes from 0 to 4999 needs two passes, not
/// eight.
Int32List radixSort(Int32List order, Int64List keys) {
  final length = order.length;
  if (length < 2) return order;

  var sourceKeys = Int64List(length);
  final first = keys[order[0]];
  var low = first;
  var high = low;
  // the bits where any key differs from the first
  var differ = 0;
  for (var i = 0; i < length; i++) {
    final key = keys[order[i]];
    sourceKeys[i] = key;
    differ |= key ^ first;
    if (key < low) low = key;
    if (key > high) high = key;
  }
  if (differ == 0) return order;

  // high - low wraps negative only when the spread needs all 64 bits
  final spread = high - low;
  final top = spread > 0 ? (spread.bitLength + 7) >> 3 : 8;
  // bytes below the lowest differing bit are equal in every key, and stay
  // zero once the minimum is taken away: text slices padded with zeros
  // skip those passes
  final bottom = ((differ & -differ).bitLength - 1) >> 3;
  for (var i = 0; i < length; i++) {
    sourceKeys[i] -= low;
  }

  var source = order;
  var target = Int32List(length);
  var targetKeys = Int64List(length);
  final counts = Int32List(256);
  for (var pass = bottom; pass < top; pass++) {
    final shift = pass * 8;
    counts.fillRange(0, 256, 0);
    for (var i = 0; i < length; i++) {
      counts[(sourceKeys[i] >> shift) & 0xFF]++;
    }
    var position = 0;
    for (var b = 0; b < 256; b++) {
      final count = counts[b];
      counts[b] = position;
      position += count;
    }
    for (var i = 0; i < length; i++) {
      final key = sourceKeys[i];
      final at = counts[(key >> shift) & 0xFF]++;
      target[at] = source[i];
      targetKeys[at] = key;
    }
    final rows = source;
    source = target;
    target = rows;
    final swapKeys = sourceKeys;
    sourceKeys = targetKeys;
    targetKeys = swapKeys;
  }
  return source;
}

/// Moves rows flagged in [nulls] to the front or back, keeping order.
Int32List _partitionNulls(Int32List order, Bitset nulls, bool first) {
  final out = Int32List(order.length);
  var at = 0;
  for (final pass in first ? const [true, false] : const [false, true]) {
    for (final row in order) {
      if (nulls[row] == pass) out[at++] = row;
    }
  }
  return out;
}

/// Stable bottom-up merge sort of [order] with [compare].
Int32List _mergeSort(Int32List order, int Function(int a, int b) compare) {
  final length = order.length;
  var source = Int32List.fromList(order);
  var target = Int32List(length);

  // insertion sort small runs, then merge them
  const run = 32;
  for (var start = 0; start < length; start += run) {
    final end = start + run < length ? start + run : length;
    for (var i = start + 1; i < end; i++) {
      final value = source[i];
      var j = i - 1;
      while (j >= start && compare(source[j], value) > 0) {
        source[j + 1] = source[j];
        j--;
      }
      source[j + 1] = value;
    }
  }
  for (var width = run; width < length; width *= 2) {
    for (var start = 0; start < length; start += 2 * width) {
      final middle = start + width < length ? start + width : length;
      final end = start + 2 * width < length ? start + 2 * width : length;
      var left = start;
      var right = middle;
      var at = start;
      while (left < middle && right < end) {
        target[at++] = compare(source[right], source[left]) < 0
            ? source[right++]
            : source[left++];
      }
      while (left < middle) {
        target[at++] = source[left++];
      }
      while (right < end) {
        target[at++] = source[right++];
      }
    }
    final swap = source;
    source = target;
    target = swap;
  }
  return source;
}

/// Returns the [count] first rows under [compare], in order, using a
/// bounded heap instead of a full sort.
Int32List topRows(int length, int count, int Function(int a, int b) compare) {
  if (count <= 0) return Int32List(0);
  if (count >= length) {
    final all = Int32List(length);
    for (var i = 0; i < length; i++) {
      all[i] = i;
    }
    return _mergeSort(all, compare);
  }

  // max-heap of the best rows so far; ties keep the earlier row
  int order(int a, int b) {
    final result = compare(a, b);
    return result != 0 ? result : a - b;
  }

  final heap = Int32List(count);
  var size = 0;

  void siftUp(int at) {
    while (at > 0) {
      final parent = (at - 1) >> 1;
      if (order(heap[at], heap[parent]) <= 0) return;
      final swap = heap[at];
      heap[at] = heap[parent];
      heap[parent] = swap;
      at = parent;
    }
  }

  void siftDown(int at) {
    while (true) {
      final left = 2 * at + 1;
      if (left >= size) return;
      final right = left + 1;
      var largest = left;
      if (right < size && order(heap[right], heap[left]) > 0) largest = right;
      if (order(heap[largest], heap[at]) <= 0) return;
      final swap = heap[at];
      heap[at] = heap[largest];
      heap[largest] = swap;
      at = largest;
    }
  }

  for (var row = 0; row < length; row++) {
    if (size < count) {
      heap[size++] = row;
      siftUp(size - 1);
    } else if (order(row, heap[0]) < 0) {
      heap[0] = row;
      siftDown(0);
    }
  }
  return _mergeSort(heap, order);
}

/// Copies rows of one column from many source chunks in any order.
///
/// The typed source arrays are collected once, so each output chunk is a
/// single loop of direct loads.
sealed class Gatherer {
  final String name;
  final List<Bitset?> _nulls;
  final bool _anyNulls;

  Gatherer(this.name, List<Series<Object?>> sources)
      : _nulls = [for (final source in sources) source.nulls],
        _anyNulls = sources.any((source) => source.nulls != null);

  factory Gatherer.of(Column<Object?> column, List<Series<Object?>> sources) =>
      column.kind.isTemporal
          ? _TaggedGatherer(column, sources)
          : Gatherer._stored(column, sources);

  factory Gatherer._stored(
          Column<Object?> column, List<Series<Object?>> sources) =>
      switch (storageKind(column.kind)) {
        ColumnKind.dateTimes ||
        ColumnKind.dates ||
        ColumnKind.durations =>
          throw StateError('Not a storage kind'),
        ColumnKind.ints => _IntGatherer(column.name, sources),
        ColumnKind.longs => _LongGatherer(column.name, sources),
        ColumnKind.floats => _FloatGatherer(column.name, sources),
        ColumnKind.doubles => _DoubleGatherer(column.name, sources),
        ColumnKind.strings => _TextGatherer(column.name, sources),
        ColumnKind.bytes => _TextGatherer(column.name, sources, binary: true),
        ColumnKind.bools => _FlagGatherer(column.name, sources),
      };

  /// Returns a series whose row `i` is row `rowOf[i]` of source
  /// `sourceOf[i]`; a negative source gives a row with no value.
  Series<Object?> build(Int32List sourceOf, Int32List rowOf);

  Bitset? _gatherNulls(Int32List sourceOf, Int32List rowOf) {
    Bitset? out;
    for (var i = 0; i < sourceOf.length; i++) {
      final source = sourceOf[i];
      if (source < 0) {
        (out ??= Bitset(sourceOf.length)).set(i);
        continue;
      }
      if (!_anyNulls) continue;
      final nulls = _nulls[source];
      if (nulls != null && nulls[rowOf[i]]) {
        (out ??= Bitset(sourceOf.length)).set(i);
      }
    }
    return out;
  }
}

/// Gathers temporal values in their stored form, typed back afterwards.
final class _TaggedGatherer extends Gatherer {
  final ColumnKind kind;
  final Gatherer _inner;

  _TaggedGatherer(Column<Object?> column, List<Series<Object?>> sources)
      : kind = column.kind,
        _inner = Gatherer._stored(column, sources),
        super(column.name, sources);

  @override
  Series<Object?> build(Int32List sourceOf, Int32List rowOf) =>
      retag(kind, _inner.build(sourceOf, rowOf));
}

final class _IntGatherer extends Gatherer {
  final List<Int32List> _data;
  final Int32List _offsets;

  _IntGatherer(super.name, super.sources)
      : _data = [for (final s in sources) (s as IntSeries).tensor.buffer],
        _offsets = Int32List.fromList(
            [for (final s in sources) (s as IntSeries).tensor.offset]);

  // indexes come from a row plan built over these same sources
  @override
  @pragma('vm:unsafe:no-bounds-checks')
  Series<Object?> build(Int32List sourceOf, Int32List rowOf) {
    final count = sourceOf.length;
    final out = Int32List(count);
    var i = 0;
    while (i < count) {
      final source = sourceOf[i];
      if (source < 0) {
        i++;
        continue;
      }
      // copy a run of rows from one source with its array hoisted
      final data = _data[source];
      final offset = _offsets[source];
      do {
        out[i] = data[offset + rowOf[i]];
        i++;
      } while (i < count && sourceOf[i] == source);
    }
    return IntSeries(name, IntTensor.wrap(out),
        nulls: _gatherNulls(sourceOf, rowOf));
  }
}

final class _LongGatherer extends Gatherer {
  final List<Int64List> _data;
  final Int32List _offsets;

  _LongGatherer(super.name, super.sources)
      : _data = [for (final s in sources) (s as LongSeries).tensor.buffer],
        _offsets = Int32List.fromList(
            [for (final s in sources) (s as LongSeries).tensor.offset]);

  // indexes come from a row plan built over these same sources
  @override
  @pragma('vm:unsafe:no-bounds-checks')
  Series<Object?> build(Int32List sourceOf, Int32List rowOf) {
    final count = sourceOf.length;
    final out = Int64List(count);
    var i = 0;
    while (i < count) {
      final source = sourceOf[i];
      if (source < 0) {
        i++;
        continue;
      }
      // copy a run of rows from one source with its array hoisted
      final data = _data[source];
      final offset = _offsets[source];
      do {
        out[i] = data[offset + rowOf[i]];
        i++;
      } while (i < count && sourceOf[i] == source);
    }
    return LongSeries(name, LongTensor.wrap(out),
        nulls: _gatherNulls(sourceOf, rowOf));
  }
}

final class _FloatGatherer extends Gatherer {
  final List<Float32List> _data;
  final Int32List _offsets;

  _FloatGatherer(super.name, super.sources)
      : _data = [for (final s in sources) (s as FloatSeries).tensor.buffer],
        _offsets = Int32List.fromList(
            [for (final s in sources) (s as FloatSeries).tensor.offset]);

  // indexes come from a row plan built over these same sources
  @override
  @pragma('vm:unsafe:no-bounds-checks')
  Series<Object?> build(Int32List sourceOf, Int32List rowOf) {
    final count = sourceOf.length;
    final out = Float32List(count);
    var i = 0;
    while (i < count) {
      final source = sourceOf[i];
      if (source < 0) {
        i++;
        continue;
      }
      // copy a run of rows from one source with its array hoisted
      final data = _data[source];
      final offset = _offsets[source];
      do {
        out[i] = data[offset + rowOf[i]];
        i++;
      } while (i < count && sourceOf[i] == source);
    }
    return FloatSeries(name, FloatTensor.wrap(out),
        nulls: _gatherNulls(sourceOf, rowOf));
  }
}

final class _DoubleGatherer extends Gatherer {
  final List<Float64List> _data;
  final Int32List _offsets;

  _DoubleGatherer(super.name, super.sources)
      : _data = [for (final s in sources) (s as DoubleSeries).tensor.buffer],
        _offsets = Int32List.fromList(
            [for (final s in sources) (s as DoubleSeries).tensor.offset]);

  // indexes come from a row plan built over these same sources
  @override
  @pragma('vm:unsafe:no-bounds-checks')
  Series<Object?> build(Int32List sourceOf, Int32List rowOf) {
    final count = sourceOf.length;
    final out = Float64List(count);
    var i = 0;
    while (i < count) {
      final source = sourceOf[i];
      if (source < 0) {
        i++;
        continue;
      }
      // copy a run of rows from one source with its array hoisted
      final data = _data[source];
      final offset = _offsets[source];
      do {
        out[i] = data[offset + rowOf[i]];
        i++;
      } while (i < count && sourceOf[i] == source);
    }
    return DoubleSeries(name, DoubleTensor.wrap(out),
        nulls: _gatherNulls(sourceOf, rowOf));
  }
}

final class _TextGatherer extends Gatherer {
  final List<TextSeries> _texts;
  final bool binary;

  _TextGatherer(super.name, super.sources, {this.binary = false})
      : _texts = [for (final s in sources) packedOf(s)];

  @override
  Series<Object?> build(Int32List sourceOf, Int32List rowOf) {
    final packed = TextSeries.gatherRows(name, _texts, sourceOf, rowOf);
    final nulls = _gatherNulls(sourceOf, rowOf);
    return binary
        ? BytesSeries.fromPacked(name, packed, nulls: nulls)
        : StringSeries.fromText(name, packed, nulls: nulls);
  }
}

final class _FlagGatherer extends Gatherer {
  final List<Bitset> _flags;

  _FlagGatherer(super.name, super.sources)
      : _flags = [for (final s in sources) (s as BoolSeries).values];

  @override
  Series<Object?> build(Int32List sourceOf, Int32List rowOf) {
    final out = Bitset(sourceOf.length);
    for (var i = 0; i < sourceOf.length; i++) {
      if (sourceOf[i] >= 0 && _flags[sourceOf[i]][rowOf[i]]) out.set(i);
    }
    return BoolSeries(name, out, nulls: _gatherNulls(sourceOf, rowOf));
  }
}
