// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';

import 'bitset.dart';
import 'int_tensor.dart';

/// text series; utf8 + int32 offsets
class TextSeries {
  final String name;
  final Uint8List _bytes;
  final Int32List _offsets;
  final List<Object>? index;

  TextSeries._(this.name, this._bytes, this._offsets, {this.index});

  /// Builds a text series from [strings] using a compact UTF-8 buffer.
  ///
  /// The optional [index] must match the number of rows in [strings].
  factory TextSeries.fromStrings(
    String name,
    List<String> strings, {
    List<Object>? index,
  }) {
    if (index != null && index.length != strings.length) {
      throw ArgumentError.value(index.length, 'index', 'Index length mismatch');
    }

    final int rowCount = strings.length;
    final offsets = Int32List(rowCount + 1);
    final builder = BytesBuilder(copy: false);

    int currentOffset = 0;
    for (int i = 0; i < rowCount; i++) {
      offsets[i] = currentOffset;
      final encoded = utf8.encode(strings[i]);
      builder.add(encoded);
      currentOffset += encoded.length;
    }
    offsets[rowCount] = currentOffset;

    return TextSeries._(name, builder.takeBytes(), offsets, index: index);
  }

  /// Packs raw binary [values] back to back, unchanged.
  factory TextSeries.fromByteLists(String name, List<Uint8List> values) {
    final offsets = Int32List(values.length + 1);
    var total = 0;
    for (var i = 0; i < values.length; i++) {
      offsets[i] = total;
      total += values[i].length;
    }
    offsets[values.length] = total;
    final bytes = Uint8List(total);
    for (var i = 0; i < values.length; i++) {
      bytes.setRange(offsets[i], offsets[i + 1], values[i]);
    }
    return TextSeries._(name, bytes, offsets);
  }

  /// Wraps already packed UTF-8 [bytes], with row `i` running from
  /// `offsets[i]` to `offsets[i + 1]`, without copying them.
  factory TextSeries.fromBytes(
          String name, Uint8List bytes, Int32List offsets) =>
      TextSeries._(name, bytes, offsets);

  int get length => _offsets.length - 1;

  /// The packed UTF-8 bytes of every row, back to back. Read only.
  Uint8List get bytes => _bytes;

  /// Where each row starts in [bytes]; row `i` ends at `offsets[i + 1]`.
  /// Read only.
  Int32List get offsets => _offsets;

  /// Returns the decoded row at index [i].
  String operator [](int i) {
    assert(i >= 0 && i < length, 'Index out of range: $i');
    return utf8.decode(
      Uint8List.sublistView(_bytes, _offsets[i], _offsets[i + 1]),
    );
  }

  /// Returns a copy of the raw bytes of row [i].
  Uint8List bytesAt(int i) => _bytes.sublist(_offsets[i], _offsets[i + 1]);

  /// Sets [out] for every row whose bytes equal [value].
  void markEqualBytes(List<int> value, Bitset out) {
    for (var row = 0; row < length; row++) {
      final start = _offsets[row];
      if (_offsets[row + 1] - start == value.length && _bytesAt(start, value)) {
        out.set(row);
      }
    }
  }

  /// Returns the byte length of the row at index [i].
  int byteLength(int i) => _offsets[i + 1] - _offsets[i];

  /// Returns a mask of rows that contain [pattern].
  IntTensor contains(String pattern) {
    final patternBytes = Uint8List.fromList(utf8.encode(pattern));
    final result = IntTensor.vector(length);
    _scanContains(patternBytes, (row) => result[row] = 1);
    return result;
  }

  /// Returns the row indices containing [pattern] without allocating a mask.
  List<int> containingIndices(String pattern) {
    final indices = <int>[];
    _scanContains(Uint8List.fromList(utf8.encode(pattern)), indices.add);
    return indices;
  }

  /// Sets [out] for every row that contains [pattern].
  void markContains(String pattern, Bitset out) =>
      _scanContains(Uint8List.fromList(utf8.encode(pattern)), out.set);

  /// Sets [out] for every row that starts with [prefix].
  void markStartsWith(String prefix, Bitset out) {
    final bytes = utf8.encode(prefix);
    for (var row = 0; row < length; row++) {
      final start = _offsets[row];
      if (_offsets[row + 1] - start >= bytes.length && _bytesAt(start, bytes)) {
        out.set(row);
      }
    }
  }

  /// Sets [out] for every row that ends with [suffix].
  void markEndsWith(String suffix, Bitset out) {
    final bytes = utf8.encode(suffix);
    for (var row = 0; row < length; row++) {
      final end = _offsets[row + 1];
      if (end - _offsets[row] >= bytes.length &&
          _bytesAt(end - bytes.length, bytes)) {
        out.set(row);
      }
    }
  }

  /// Sets [out] for every row equal to [value].
  void markEquals(String value, Bitset out) =>
      markEqualBytes(utf8.encode(value), out);

  bool _bytesAt(int position, List<int> bytes) {
    for (var i = 0; i < bytes.length; i++) {
      if (_bytes[position + i] != bytes[i]) return false;
    }
    return true;
  }

  void _scanContains(Uint8List patternBytes, void Function(int) onMatch) {
    final int m = patternBytes.length;
    // empty pattern matches all
    if (m == 0) {
      for (int i = 0; i < length; i++) {
        onMatch(i);
      }
      return;
    }

    if (m > _bytes.length) return;

    // fast path; m==1
    // linear scan; no table
    if (m == 1) {
      final int target = patternBytes[0];
      for (int row = 0; row < length; row++) {
        final int start = _offsets[row];
        final int end = _offsets[row + 1];
        for (int i = start; i < end; i++) {
          if (_bytes[i] == target) {
            onMatch(row);
            break;
          }
        }
      }
      return;
    }

    // prefix table; linear-time fallback
    final prefix = Int32List(m);
    for (int i = 1, matched = 0; i < m; i++) {
      while (matched > 0 && patternBytes[i] != patternBytes[matched]) {
        matched = prefix[matched - 1];
      }
      if (patternBytes[i] == patternBytes[matched]) {
        matched++;
      }
      prefix[i] = matched;
    }

    final int lastByte = patternBytes[m - 1];
    final shift = Int32List(256)..fillRange(0, 256, m);
    for (int i = 0; i < m - 1; i++) {
      shift[patternBytes[i]] = m - 1 - i;
    }

    // bounded bmh; kmp fallback caps repetitive-input work
    for (int row = 0; row < length; row++) {
      final int rowStart = _offsets[row];
      final int rowEnd = _offsets[row + 1];
      final int rowLen = rowEnd - rowStart;
      if (rowLen < m) continue;

      final int workBudget = rowLen * 2;
      var work = 0;
      var textIdx = rowStart + m - 1;
      var fallback = false;

      while (textIdx < rowEnd) {
        work++;
        final int tailByte = _bytes[textIdx];
        if (work > workBudget) {
          fallback = true;
          break;
        }

        if (tailByte == lastByte) {
          work++;
          if (work > workBudget) {
            fallback = true;
            break;
          }
          if (_bytes[textIdx - m + 1] == patternBytes[0]) {
            var patIdx = m - 2;
            var curTextIdx = textIdx - 1;
            while (patIdx > 0) {
              work++;
              if (work > workBudget) {
                fallback = true;
                break;
              }
              if (_bytes[curTextIdx] != patternBytes[patIdx]) break;
              patIdx--;
              curTextIdx--;
            }

            if (fallback) break;
            if (patIdx == 0) {
              onMatch(row);
              break;
            }
          }
        }

        textIdx += shift[tailByte];
      }

      if (fallback) {
        var matched = 0;
        for (int i = rowStart; i < rowEnd; i++) {
          while (matched > 0 && _bytes[i] != patternBytes[matched]) {
            matched = prefix[matched - 1];
          }
          if (_bytes[i] == patternBytes[matched]) {
            matched++;
          }
          if (matched == m) {
            onMatch(row);
            break;
          }
        }
      }
    }
  }

  /// Returns a mask of rows where [pattern] matches any substring.
  ///
  /// Pass a precompiled [RegExp] to reuse its compiled form across searches.
  IntTensor match(RegExp pattern) {
    final result = IntTensor.vector(length);
    for (int row = 0; row < length; row++) {
      if (pattern.hasMatch(this[row])) {
        result[row] = 1;
      }
    }
    return result;
  }

  /// Joins the given rows of several series into one, copying raw bytes.
  ///
  /// Each piece is a source series and the rows to take from it, in order.
  static TextSeries gather(String name, List<(TextSeries, List<int>)> pieces) {
    var rowCount = 0;
    var byteCount = 0;
    for (final (source, rows) in pieces) {
      rowCount += rows.length;
      for (final row in rows) {
        byteCount += source.byteLength(row);
      }
    }

    final bytes = Uint8List(byteCount);
    final offsets = Int32List(rowCount + 1);
    var outRow = 0;
    var outByte = 0;
    for (final (source, rows) in pieces) {
      for (final row in rows) {
        final start = source._offsets[row];
        final end = source._offsets[row + 1];
        offsets[outRow++] = outByte;
        bytes.setRange(outByte, outByte + end - start, source._bytes, start);
        outByte += end - start;
      }
    }
    offsets[rowCount] = outByte;
    return TextSeries._(name, bytes, offsets);
  }

  /// Builds a series whose row `i` is row `rowOf[i]` of
  /// `sources[sourceOf[i]]`, copying raw bytes in any order.
  // indexes come from a row plan built over these same sources
  @pragma('vm:unsafe:no-bounds-checks')
  static TextSeries gatherRows(String name, List<TextSeries> sources,
      Int32List sourceOf, Int32List rowOf) {
    final count = sourceOf.length;
    var byteCount = 0;
    for (var i = 0; i < count; i++) {
      final source = sourceOf[i];
      if (source < 0) continue;
      final offsets = sources[source]._offsets;
      byteCount += offsets[rowOf[i] + 1] - offsets[rowOf[i]];
    }
    final bytes = Uint8List(byteCount);
    final out = Int32List(count + 1);
    var at = 0;
    var i = 0;
    while (i < count) {
      final sourceIndex = sourceOf[i];
      // a negative source is a row with no value: empty text
      if (sourceIndex < 0) {
        out[i++] = at;
        continue;
      }
      final source = sources[sourceIndex];
      final from = source._bytes;
      final offsets = source._offsets;
      do {
        final start = offsets[rowOf[i]];
        final end = offsets[rowOf[i] + 1];
        out[i++] = at;
        // short text copies faster byte by byte than through setRange
        if (end - start <= 16) {
          for (var b = start; b < end; b++) {
            bytes[at++] = from[b];
          }
        } else {
          bytes.setRange(at, at + end - start, from, start);
          at += end - start;
        }
      } while (i < count && sourceOf[i] == sourceIndex);
    }
    out[count] = at;
    return TextSeries._(name, bytes, out);
  }

  /// Returns a new series containing the rows at [indices].
  TextSeries take(List<int> indices) {
    final offsets = Int32List(indices.length + 1);
    final builder = BytesBuilder(copy: false);
    var byteOffset = 0;
    for (var outputRow = 0; outputRow < indices.length; outputRow++) {
      final row = indices[outputRow];
      final start = _offsets[row];
      final end = _offsets[row + 1];
      offsets[outputRow] = byteOffset;
      builder.add(Uint8List.sublistView(_bytes, start, end));
      byteOffset += end - start;
    }
    offsets[indices.length] = byteOffset;
    return TextSeries._(name, builder.takeBytes(), offsets);
  }

  /// Returns matching row indices for [pattern] without allocating a mask.
  List<int> matchingIndices(RegExp pattern) {
    final indices = <int>[];
    for (var row = 0; row < length; row++) {
      if (pattern.hasMatch(this[row])) indices.add(row);
    }
    return indices;
  }
}
