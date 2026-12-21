// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';
import 'io/read_tuning.dart';
import 'parallel/native.dart' as native;
import 'parallel/pool.dart';
import 'expr.dart';
import 'read_csv.dart';
import 'read_support.dart';
import 'schema.dart';
import 'data_frame.dart';

// Reading JSON records straight from bytes into typed columns: a top-level
// array of objects, or objects one after another as in JSON Lines. Each
// object is one row; its keys name columns. Values go into the columns'
// sinks as they are parsed, with no Dart object per value.

/// Reads JSON [bytes] into a frame of [columns]; see [DataFrame.fromJson].
DataFrame readJson(
  Uint8List bytes,
  List<Column<Object?>> columns, {
  required int chunkSize,
  Iterable<Column<num?>>? tracked,
  WorkerPool? workers,
}) {
  if (columns.isEmpty) throw ArgumentError('Read at least one column');
  refuseBytes(columns, 'JSON');
  if (workers != null &&
      !workers.isClosed &&
      bytes.length >= poolReadThreshold) {
    final parts = _readJsonPooled(bytes, columns, workers);
    if (parts != null) {
      return frameOfParts(parts,
          chunkSize: chunkSize, tracked: tracked, workers: workers);
    }
  }
  final reader = _JsonReader(bytes, columns);
  reader.readAll();
  return frameOfSinks(reader.sinks,
      chunkSize: chunkSize, tracked: tracked, workers: workers);
}

/// Where the first record boundary at or past [at] is: a `}` then a line
/// break then a `{`, with only spaces between. JSON strings hold no raw
/// line breaks, and records inside a value are parted by commas, so this
/// is only ever between top-level records. The length of [bytes] when
/// there is none.
@pragma('vm:unsafe:no-bounds-checks')
int _jsonRecordStart(Uint8List bytes, int at) {
  final length = bytes.length;
  bool blank(int byte) =>
      byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A;
  for (; at < length; at++) {
    if (bytes[at] != 0x0A) continue;
    var before = at - 1;
    while (before >= 0 && blank(bytes[before])) {
      before--;
    }
    if (before < 0 || bytes[before] != 0x7D) continue;
    var after = at + 1;
    while (after < length && blank(bytes[after])) {
      after++;
    }
    if (after < length && bytes[after] == 0x7B) return after;
  }
  return length;
}

/// Records one after another in [bytes], read on [pool]: one list of
/// sinks per worker, in order; `null` to read on one core instead, for a
/// top-level array or when a worker fails.
List<List<ColumnSink>>? _readJsonPooled(
    Uint8List bytes, List<Column<Object?>> columns, WorkerPool pool) {
  var first = bytes.length >= 3 && bytes[0] == 0xEF ? 3 : 0;
  while (first < bytes.length && bytes[first] <= 0x20) {
    first++;
  }
  if (first < bytes.length && bytes[first] == 0x5B) return null; // an array
  final length = bytes.length;
  final shared = native.addressOf(bytes) == null
      ? (native.ownedUint8(length, zeroed: false)..setAll(0, bytes))
      : bytes;
  final address = native.addressOf(shared)!;
  final parts = pool.size;
  final slots = 2 + columns.length * exportSlots;
  final table = native.ownedInt64(parts * slots);
  final tableAt = native.addressOf(table)!;
  try {
    pool.runAndWait([
      for (var i = 0; i < parts; i++)
        () {
          final view = native.viewUint8(address, length);
          final from = i == 0 ? 0 : _jsonRecordStart(view, length * i ~/ parts);
          final to = i == parts - 1
              ? length
              : _jsonRecordStart(view, length * (i + 1) ~/ parts);
          // the first starts where the reader does, past any byte order mark
          final reader = _JsonReader(view, columns);
          if (i > 0) reader.pos = from;
          reader.readRange(to);
          final out = native.viewInt64(tableAt, parts * slots);
          out[i * slots] = from;
          out[i * slots + 1] = reader.pos;
          for (var c = 0; c < columns.length; c++) {
            exportSink(reader.sinks[c], out, i * slots + 2 + c * exportSlots);
          }
        },
    ], keepAlive: [
      shared,
      table
    ]);
  } on StateError {
    return null; // one core says what went wrong, and where
  }
  final result = [
    for (var i = 0; i < parts; i++)
      [
        for (var c = 0; c < columns.length; c++)
          adoptSink(columns[c], table, i * slots + 2 + c * exportSlots),
      ],
  ];
  return result;
}

final class _JsonReader {
  final Uint8List bytes;
  final List<ColumnSink> sinks;
  final List<ColumnKind> kinds;
  final List<Uint8List> names;
  final Uint8List _seen;
  int pos = 0;
  int record = 0;
  int _guess = 0; // the column the next key most likely names
  Uint8List _scratch = Uint8List(64);

  _JsonReader(this.bytes, List<Column<Object?>> columns)
      : sinks = [for (final column in columns) ColumnSink.of(column)],
        kinds = [for (final column in columns) column.kind],
        names = [for (final column in columns) utf8.encode(column.name)],
        _seen = Uint8List(columns.length) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      pos = 3;
    }
  }

  Never _fail(String message) {
    throw FormatException(
        record == 0 ? message : 'Record $record: $message', bytes, pos);
  }

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void _skipSpace() {
    final bytes = this.bytes;
    var at = pos;
    while (at < bytes.length) {
      final byte = bytes[at];
      if (byte != 0x20 && byte != 0x0A && byte != 0x0D && byte != 0x09) break;
      at++;
    }
    pos = at;
  }

  void _expect(int byte, String what) {
    _skipSpace();
    if (pos >= bytes.length || bytes[pos] != byte) {
      _fail('Expected $what${pos >= bytes.length ? ' before the end' : ''}');
    }
    pos++;
  }

  void readAll() {
    _skipSpace();
    if (pos < bytes.length && bytes[pos] == 0x5B) {
      // [ {...}, {...} ]
      pos++;
      _skipSpace();
      if (pos < bytes.length && bytes[pos] == 0x5D) {
        pos++;
      } else {
        while (true) {
          _object();
          _skipSpace();
          if (pos < bytes.length && bytes[pos] == 0x2C) {
            pos++;
            continue;
          }
          _expect(0x5D, '"," or "]" after a record');
          break;
        }
      }
      _skipSpace();
      if (pos < bytes.length) _fail('Unexpected text after the array');
      return;
    }
    // {...} {...}, one per line or not
    readRange(bytes.length);
  }

  /// Reads the records one after another that start before [end].
  void readRange(int end) {
    while (true) {
      _skipSpace();
      if (pos >= end || pos >= bytes.length) return;
      _object();
    }
  }

  void _object() {
    _skipSpace();
    if (pos >= bytes.length || bytes[pos] != 0x7B) {
      _fail('Expected a record object "{"');
    }
    pos++;
    record++;
    _seen.fillRange(0, _seen.length, 0);
    _skipSpace();
    if (pos < bytes.length && bytes[pos] == 0x7D) {
      pos++;
    } else {
      while (true) {
        _skipSpace();
        if (pos >= bytes.length || bytes[pos] != 0x22) _fail('Expected a key');
        final c = _key();
        _expect(0x3A, '":" after a key');
        if (c >= 0) {
          if (_seen[c] != 0) _fail('Key "${sinks[c].column.name}" repeats');
          _seen[c] = 1;
          _value(c);
        } else {
          _skipValue();
        }
        _skipSpace();
        if (pos < bytes.length && bytes[pos] == 0x2C) {
          pos++;
          continue;
        }
        _expect(0x7D, '"," or "}" in a record');
        break;
      }
    }
    for (var c = 0; c < sinks.length; c++) {
      if (_seen[c] != 0) continue;
      if (!sinks[c].column.isNullable) {
        _fail('No key "${sinks[c].column.name}", and its column does not '
            'allow missing values');
      }
      sinks[c].addNull();
    }
  }

  /// Reads a key and returns the column it names, or -1.
  @pragma('vm:unsafe:no-bounds-checks')
  int _key() {
    final start = ++pos;
    var escaped = false;
    while (true) {
      if (pos >= bytes.length) _fail('A key never ends');
      final byte = bytes[pos];
      if (byte == 0x22) break;
      if (byte == 0x5C) {
        escaped = true;
        pos++;
      }
      pos++;
    }
    final end = pos++;
    var source = bytes;
    var from = start;
    var to = end;
    if (escaped) {
      to = _unescape(start, end);
      from = 0;
      source = _scratch;
    }
    final count = names.length;
    for (var i = 0; i < count; i++) {
      var c = _guess + i;
      if (c >= count) c -= count;
      final name = names[c];
      if (name.length != to - from) continue;
      var same = true;
      for (var j = 0; j < name.length; j++) {
        if (name[j] != source[from + j]) {
          same = false;
          break;
        }
      }
      if (same) {
        _guess = c + 1 == count ? 0 : c + 1;
        return c;
      }
    }
    return -1;
  }

  /// Copies the string body `bytes[start, end)` into the scratch buffer
  /// with escapes resolved; returns its length there.
  @pragma('vm:unsafe:no-bounds-checks')
  int _unescape(int start, int end) {
    if (_scratch.length < end - start) _scratch = Uint8List(end - start);
    final out = _scratch;
    var at = 0;
    for (var i = start; i < end; i++) {
      final byte = bytes[i];
      if (byte != 0x5C) {
        out[at++] = byte;
        continue;
      }
      i++;
      final code = i < end ? bytes[i] : 0;
      switch (code) {
        case 0x22 || 0x5C || 0x2F:
          out[at++] = code;
        case 0x62:
          out[at++] = 0x08;
        case 0x66:
          out[at++] = 0x0C;
        case 0x6E:
          out[at++] = 0x0A;
        case 0x72:
          out[at++] = 0x0D;
        case 0x74:
          out[at++] = 0x09;
        case 0x75:
          var unit = _hex(i + 1, end);
          i += 4;
          if (unit >= 0xD800 &&
              unit < 0xDC00 &&
              i + 2 < end &&
              bytes[i + 1] == 0x5C &&
              bytes[i + 2] == 0x75) {
            final low = _hex(i + 3, end);
            if (low >= 0xDC00 && low < 0xE000) {
              unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
              i += 6;
            }
          }
          // a \uXXXX escape takes at most 6 bytes, so it fits in place
          at = _writeUtf8(out, at, unit);
        default:
          _fail('Unknown escape "\\${String.fromCharCode(code)}"');
      }
    }
    return at;
  }

  int _hex(int at, int end) {
    if (at + 4 > end) _fail('A \\u escape needs four hex digits');
    var value = 0;
    for (var i = at; i < at + 4; i++) {
      final byte = bytes[i] | 0x20;
      final digit = byte >= 0x30 && byte <= 0x39
          ? byte - 0x30
          : byte >= 0x61 && byte <= 0x66
              ? byte - 0x57
              : -1;
      if (digit < 0) _fail('A \\u escape needs four hex digits');
      value = value * 16 + digit;
    }
    return value;
  }

  static int _writeUtf8(Uint8List out, int at, int code) {
    if (code < 0x80) {
      out[at++] = code;
    } else if (code < 0x800) {
      out[at++] = 0xC0 | (code >> 6);
      out[at++] = 0x80 | (code & 0x3F);
    } else if (code < 0x10000) {
      out[at++] = 0xE0 | (code >> 12);
      out[at++] = 0x80 | ((code >> 6) & 0x3F);
      out[at++] = 0x80 | (code & 0x3F);
    } else {
      out[at++] = 0xF0 | (code >> 18);
      out[at++] = 0x80 | ((code >> 12) & 0x3F);
      out[at++] = 0x80 | ((code >> 6) & 0x3F);
      out[at++] = 0x80 | (code & 0x3F);
    }
    return at;
  }

  /// Reads a value into column [c].
  @pragma('vm:unsafe:no-bounds-checks')
  void _value(int c) {
    _skipSpace();
    if (pos >= bytes.length) _fail('Expected a value before the end');
    final sink = sinks[c];
    final kind = kinds[c];
    final byte = bytes[pos];
    try {
      if (byte == 0x22) {
        // a string: text, or a date or time written as text
        final start = ++pos;
        var escaped = false;
        while (true) {
          if (pos >= bytes.length) _fail('A string never ends');
          final b = bytes[pos];
          if (b == 0x22) break;
          if (b == 0x5C) {
            escaped = true;
            pos++;
          }
          pos++;
        }
        final end = pos++;
        var source = bytes;
        var from = start;
        var to = end;
        if (escaped) {
          to = _unescape(start, end);
          from = 0;
          source = _scratch;
        }
        switch (kind) {
          case ColumnKind.strings:
            (sink as TextSink).addBytes(source, from, to);
          case ColumnKind.dates:
            (sink as IntSink).add(parseDate(source, from, to));
          case ColumnKind.dateTimes:
            (sink as LongSink).add(parseDateTime(source, from, to));
          default:
            throw FormatException('Expected ${_kindName(kind)}, found the text '
                '${shown(source, from, to)}');
        }
        return;
      }
      if (byte == 0x2D || (byte >= 0x30 && byte <= 0x39)) {
        final start = pos;
        var whole = true;
        while (pos < bytes.length) {
          final b = bytes[pos];
          if (b >= 0x30 && b <= 0x39 || b == 0x2D || b == 0x2B) {
            pos++;
          } else if (b == 0x2E || b == 0x65 || b == 0x45) {
            whole = false;
            pos++;
          } else {
            break;
          }
        }
        switch (kind) {
          case ColumnKind.ints || ColumnKind.longs || ColumnKind.durations:
            if (!whole) {
              throw FormatException(
                  '${shown(bytes, start, pos)} is not a whole number');
            }
            final value = parseWhole(bytes, start, pos);
            if (sink is IntSink) {
              sink.add(value);
            } else {
              (sink as LongSink).add(value);
            }
          case ColumnKind.doubles:
            (sink as DoubleSink).add(parseDecimal(bytes, start, pos));
          case ColumnKind.floats:
            (sink as FloatSink).add(parseDecimal(bytes, start, pos));
          default:
            throw FormatException('Expected ${_kindName(kind)}, found the '
                'number ${shown(bytes, start, pos)}');
        }
        return;
      }
      if (_word('true') || _word('false')) {
        if (kind != ColumnKind.bools) {
          throw FormatException('Expected ${_kindName(kind)}, found '
              '${byte == 0x74 ? 'true' : 'false'}');
        }
        (sink as FlagSink).add(byte == 0x74);
        return;
      }
      if (_word('null')) {
        sink.addNull();
        return;
      }
      if (byte == 0x7B || byte == 0x5B) {
        throw FormatException('Expected ${_kindName(kind)}, found a nested '
            '${byte == 0x7B ? 'object' : 'array'}');
      }
      _fail('Unexpected "${String.fromCharCode(byte)}"');
    } on FormatException catch (error) {
      if (error.source == bytes) rethrow;
      _fail('Column ${sink.column.name}: ${error.message}');
    }
  }

  /// Steps over [word] if it comes next.
  bool _word(String word) {
    if (pos + word.length > bytes.length) return false;
    for (var i = 0; i < word.length; i++) {
      if (bytes[pos + i] != word.codeUnitAt(i)) return false;
    }
    pos += word.length;
    return true;
  }

  /// Steps over a value of any kind, nested ones included.
  void _skipValue() {
    _skipSpace();
    if (pos >= bytes.length) _fail('Expected a value before the end');
    final byte = bytes[pos];
    if (byte == 0x22) {
      _skipString();
      return;
    }
    if (byte == 0x7B || byte == 0x5B) {
      var depth = 0;
      while (true) {
        if (pos >= bytes.length) _fail('A nested value never ends');
        final b = bytes[pos];
        if (b == 0x22) {
          _skipString();
          continue;
        }
        pos++;
        if (b == 0x7B || b == 0x5B) {
          depth++;
        } else if (b == 0x7D || b == 0x5D) {
          if (--depth == 0) return;
        }
      }
    }
    while (pos < bytes.length) {
      final b = bytes[pos];
      if (b == 0x2C ||
          b == 0x7D ||
          b == 0x5D ||
          b == 0x20 ||
          b == 0x0A ||
          b == 0x0D ||
          b == 0x09) {
        return;
      }
      pos++;
    }
  }

  void _skipString() {
    pos++;
    while (true) {
      if (pos >= bytes.length) _fail('A string never ends');
      final b = bytes[pos++];
      if (b == 0x22) return;
      if (b == 0x5C) pos++;
    }
  }
}

String _kindName(ColumnKind kind) => switch (kind) {
      ColumnKind.ints || ColumnKind.longs => 'a whole number',
      ColumnKind.floats || ColumnKind.doubles => 'a number',
      ColumnKind.strings => 'text',
      ColumnKind.bools => 'true or false',
      ColumnKind.bytes => 'raw bytes',
      ColumnKind.dates => 'a date as text',
      ColumnKind.dateTimes => 'a date and time as text',
      ColumnKind.durations => 'whole microseconds',
    };
