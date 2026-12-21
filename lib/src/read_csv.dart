// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';
import 'io/read_tuning.dart';
import 'parallel/native.dart' as native;
import 'parallel/pool.dart';
import 'expr.dart';
import 'read_support.dart';
import 'schema.dart';
import 'time.dart';
import 'data_frame.dart';

// Reading CSV straight from bytes into typed columns.
//
// Fields follow RFC 4180: separated by one ASCII character, records ended
// by `\n` or `\r\n`, and a field in double quotes may hold separators,
// line breaks and doubled quotes. Each record is scanned once into field
// bounds, then only the fields a column wants are parsed, from the bytes
// directly; no string is made for a number.

const int _quoteByte = 0x22;
const int _newlineByte = 0x0A;
const int _returnByte = 0x0D;

// field flags
const int _quotedField = 1;
const int _escapedField = 2; // holds doubled quotes

/// Reads CSV [bytes] into a frame of [columns]; see [DataFrame.fromCsv].
@pragma('vm:unsafe:no-bounds-checks')
DataFrame readCsv(
  Uint8List bytes,
  List<Column<Object?>> columns, {
  required String separator,
  required bool header,
  required Set<String> missing,
  required int chunkSize,
  Iterable<Column<num?>>? tracked,
  WorkerPool? workers,
}) {
  if (columns.isEmpty) throw ArgumentError('Read at least one column');
  refuseBytes(columns, 'CSV');
  final separatorUnits = separator.codeUnits;
  if (separatorUnits.length != 1 ||
      separatorUnits.single > 0x7F ||
      const [_quoteByte, _newlineByte, _returnByte]
          .contains(separatorUnits.single)) {
    throw ArgumentError.value(separator, 'separator',
        'Use one ASCII character other than a quote or line break');
  }
  final sep = separatorUnits.single;
  // bytes that end an unquoted field
  final stops = Uint8List(256)
    ..[sep] = 1
    ..[_newlineByte] = 1
    ..[_returnByte] = 1;

  final sinks = [for (final column in columns) ColumnSink.of(column)];
  final parser = _CsvValues(sinks, [for (final m in missing) utf8.encode(m)]);
  final length = bytes.length;
  var pos = 0;
  if (length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
    pos = 3; // a UTF-8 byte order mark
  }

  var record = 0;

  // which column, if any, each field position fills
  List<int> targets;
  if (header) {
    if (pos >= length) throw const FormatException('The CSV has no header');
    record++;
    final names = <String>[];
    while (true) {
      final (start, end, flag, next, last) =
          _csvField(bytes, pos, sep, stops, record);
      names.add(parser.text(bytes, start, end, flag));
      pos = next;
      if (last) break;
    }
    final position = <String, int>{};
    for (var i = 0; i < names.length; i++) {
      position.putIfAbsent(names[i], () => i);
    }
    targets = List.filled(names.length, -1);
    for (var c = 0; c < columns.length; c++) {
      final at = position[columns[c].name];
      if (at == null) {
        throw FormatException('The CSV header has no column '
            '"${columns[c].name}"; it has ${names.join(', ')}');
      }
      targets[at] = c;
    }
  } else {
    targets = [for (var c = 0; c < columns.length; c++) c];
  }
  final needed = targets.lastIndexWhere((c) => c >= 0) + 1;
  final wanted = Int32List.fromList(targets.sublist(0, needed));

  final input =
      workers == null || workers.isClosed || length - pos < poolReadThreshold
          ? null
          : _readCsvPooled(
              bytes,
              pos,
              sep,
              stops,
              columns,
              [for (final m in missing) utf8.encode(m)],
              wanted,
              needed,
              workers);
  if (input != null) {
    return frameOfParts(input,
        chunkSize: chunkSize, tracked: tracked, workers: workers);
  }
  _parseCsvRecords(
      bytes, pos, length, sep, stops, parser, wanted, needed, record);
  return frameOfSinks(sinks,
      chunkSize: chunkSize, tracked: tracked, workers: workers);
}

/// Parses the records that start in `bytes[from, to)` into [parser]'s
/// sinks, counting them on from [firstRecord]; returns where parsing
/// stopped, the start of the first record at or past [to], and the last
/// record's number.
@pragma('vm:unsafe:no-bounds-checks')
(int, int) _parseCsvRecords(
    Uint8List bytes,
    int from,
    int to,
    int sep,
    Uint8List stops,
    _CsvValues parser,
    Int32List wanted,
    int needed,
    int firstRecord) {
  final length = bytes.length;
  var record = firstRecord;
  var at = from;
  while (at < to) {
    record++;
    var field = 0;
    while (true) {
      var flag = 0;
      int start;
      int end;
      if (bytes[at] == _quoteByte) {
        flag = _quotedField;
        start = ++at;
        while (true) {
          if (at >= length) {
            throw FormatException(
                'Record $record has a quote that never closes');
          }
          if (bytes[at] == _quoteByte) {
            if (at + 1 < length && bytes[at + 1] == _quoteByte) {
              flag |= _escapedField;
              at += 2;
              continue;
            }
            break;
          }
          at++;
        }
        end = at++;
        // anything between the closing quote and the separator is dropped
        while (at < length && stops[bytes[at]] == 0) {
          at++;
        }
      } else {
        start = at;
        while (at < length && stops[bytes[at]] == 0) {
          at++;
        }
        end = at;
      }
      final more = at < length && bytes[at] == sep;
      if (field < needed) {
        if (field == 0 && !more && start == end && flag == 0) {
          field = -1; // a blank line
        } else {
          final c = wanted[field];
          if (c >= 0) parser.store(c, bytes, start, end, flag, record);
        }
      }
      field++;
      if (more) {
        at++;
        if (at < length) continue;
        // a separator ending the file leaves one more empty field
        if (field < needed) {
          final c = wanted[field];
          if (c >= 0) parser.store(c, bytes, at, at, 0, record);
        }
        field++;
      }
      if (at < length && bytes[at] == _returnByte) at++;
      if (at < length && bytes[at] == _newlineByte) at++;
      break;
    }
    if (field > 0 && field < needed) {
      throw FormatException(
          'Record $record has $field fields; $needed are needed');
    }
  }
  return (at, record);
}

/// Where the first record at or past [at] starts, when [inQuotes] says
/// whether [at] is inside a quoted field.
@pragma('vm:unsafe:no-bounds-checks')
int _csvRecordStart(Uint8List bytes, int at, bool inQuotes) {
  var quoted = inQuotes;
  final length = bytes.length;
  for (; at < length; at++) {
    final byte = bytes[at];
    if (byte == _quoteByte) {
      quoted = !quoted;
    } else if (byte == _newlineByte && !quoted) {
      return at + 1;
    }
  }
  return length;
}

/// [bytes] parsed on [pool], from [start] on: one list of sinks per
/// worker, in order; `null` to parse on one core instead, when a worker
/// fails or the split falls between records wrongly, as stray quotes in
/// unquoted fields can make it.
List<List<ColumnSink>>? _readCsvPooled(
    Uint8List bytes,
    int start,
    int sep,
    Uint8List stops,
    List<Column<Object?>> columns,
    List<Uint8List> missing,
    Int32List wanted,
    int needed,
    WorkerPool pool) {
  final length = bytes.length;
  // the workers read the bytes where they are
  final shared = native.addressOf(bytes) == null
      ? (native.ownedUint8(length, zeroed: false)..setAll(0, bytes))
      : bytes;
  final address = native.addressOf(shared)!;
  final parts = pool.size;
  final bounds = [
    for (var i = 0; i <= parts; i++) start + (length - start) * i ~/ parts,
  ];

  // quotes in each slice tell whether a slice starts inside quotes
  final quotes = native.ownedInt64(parts);
  final quotesAt = native.addressOf(quotes)!;
  try {
    pool.runAndWait([
      for (var i = 0; i < parts; i++)
        () {
          final view = native.viewUint8(address, length);
          var count = 0;
          for (var at = bounds[i]; at < bounds[i + 1]; at++) {
            if (view[at] == _quoteByte) count++;
          }
          native.viewInt64(quotesAt, parts)[i] = count;
        },
    ], keepAlive: [
      shared,
      quotes
    ]);
  } on StateError {
    return null;
  }
  final inQuotes = <bool>[];
  var seen = 0;
  for (var i = 0; i <= parts; i++) {
    inQuotes.add(seen.isOdd);
    if (i < parts) seen += quotes[i];
  }

  // each worker parses the records starting in its slice
  final slots = 2 + columns.length * exportSlots;
  final table = native.ownedInt64(parts * slots);
  final tableAt = native.addressOf(table)!;
  try {
    pool.runAndWait([
      for (var i = 0; i < parts; i++)
        () {
          final view = native.viewUint8(address, length);
          final from = i == 0
              ? bounds[0]
              : _csvRecordStart(view, bounds[i], inQuotes[i]);
          final to = i == parts - 1
              ? length
              : _csvRecordStart(view, bounds[i + 1], inQuotes[i + 1]);
          final sinks = [for (final column in columns) ColumnSink.of(column)];
          final parser = _CsvValues(sinks, missing);
          final (stop, records) = _parseCsvRecords(
              view, from, to, sep, stops, parser, wanted, needed, 0);
          final out = native.viewInt64(tableAt, parts * slots);
          out[i * slots] = from;
          out[i * slots + 1] = stop;
          for (var c = 0; c < sinks.length; c++) {
            exportSink(sinks[c], out, i * slots + 2 + c * exportSlots);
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
  // every slice must start where the one before stopped
  for (var i = 1; i < parts; i++) {
    if (table[i * slots] != table[(i - 1) * slots + 1]) return null;
  }
  return result;
}

/// Reads the field at [at]: its bytes `[start, end)`, its flags, where
/// the next field starts, and whether it ended its record.
@pragma('vm:unsafe:no-bounds-checks')
(int, int, int, int, bool) _csvField(
    Uint8List bytes, int at, int sep, Uint8List stops, int record) {
  final length = bytes.length;
  var flag = 0;
  int start;
  int end;
  if (at < length && bytes[at] == _quoteByte) {
    flag = _quotedField;
    start = ++at;
    while (true) {
      if (at >= length) {
        throw FormatException('Record $record has a quote that never closes');
      }
      if (bytes[at] == _quoteByte) {
        if (at + 1 < length && bytes[at + 1] == _quoteByte) {
          flag |= _escapedField;
          at += 2;
          continue;
        }
        break;
      }
      at++;
    }
    end = at++;
    while (at < length && stops[bytes[at]] == 0) {
      at++;
    }
  } else {
    start = at;
    while (at < length && stops[bytes[at]] == 0) {
      at++;
    }
    end = at;
  }
  if (at < length && bytes[at] == sep) return (start, end, flag, at + 1, false);
  if (at < length && bytes[at] == _returnByte) at++;
  if (at < length && bytes[at] == _newlineByte) at++;
  return (start, end, flag, at, true);
}

/// Parses field bytes into the columns' sinks.
final class _CsvValues {
  final List<ColumnSink> sinks;
  final List<ColumnKind> kinds;
  final List<Uint8List> missing;
  Uint8List _scratch = Uint8List(256);

  _CsvValues(this.sinks, this.missing)
      : kinds = [for (final sink in sinks) sink.column.kind];

  /// Copies field `bytes[start, end)` into the scratch buffer with
  /// doubled quotes made single; returns its length there.
  int _unescape(Uint8List bytes, int start, int end) {
    if (_scratch.length < end - start) _scratch = Uint8List(end - start);
    var out = 0;
    for (var i = start; i < end; i++) {
      final byte = bytes[i];
      _scratch[out++] = byte;
      if (byte == _quoteByte) i++; // the second of a doubled quote
    }
    return out;
  }

  String text(Uint8List bytes, int start, int end, int flag) {
    if (flag & _escapedField == 0) {
      return utf8.decode(Uint8List.sublistView(bytes, start, end));
    }
    final width = _unescape(bytes, start, end);
    return utf8.decode(Uint8List.sublistView(_scratch, 0, width));
  }

  /// Whether `bytes[start, end)` is one of the missing markers.
  bool _isMissing(Uint8List bytes, int start, int end) {
    final width = end - start;
    outer:
    for (final marker in missing) {
      if (marker.length != width) continue;
      for (var i = 0; i < width; i++) {
        if (bytes[start + i] != marker[i]) continue outer;
      }
      return true;
    }
    return false;
  }

  /// Stores field `bytes[start, end)` in column [c]. Quoted fields are
  /// never missing, so `""` stays an empty text.
  void store(int c, Uint8List bytes, int start, int end, int flag, int record) {
    final sink = sinks[c];
    final kind = kinds[c];
    try {
      if (flag == 0 &&
          _isMissing(bytes, start, end) &&
          (sink.column.isNullable || kind != ColumnKind.strings)) {
        sink.addNull();
        return;
      }
      var source = bytes;
      if (flag & _escapedField != 0) {
        end = _unescape(bytes, start, end);
        start = 0;
        source = _scratch;
      }
      switch (kind) {
        case ColumnKind.strings:
          (sink as TextSink).addBytes(source, start, end);
        case ColumnKind.ints:
          (sink as IntSink).add(parseWhole(source, start, end));
        case ColumnKind.longs || ColumnKind.durations:
          (sink as LongSink).add(parseWhole(source, start, end));
        case ColumnKind.doubles:
          (sink as DoubleSink).add(parseDecimal(source, start, end));
        case ColumnKind.floats:
          (sink as FloatSink).add(parseDecimal(source, start, end));
        case ColumnKind.bools:
          (sink as FlagSink).add(_parseFlag(source, start, end));
        case ColumnKind.dates:
          (sink as IntSink).add(parseDate(source, start, end));
        case ColumnKind.dateTimes:
          (sink as LongSink).add(parseDateTime(source, start, end));
        case ColumnKind.bytes:
          throw StateError('CSV columns are never bytes');
      }
    } on FormatException catch (error) {
      throw FormatException(
          'Record $record, column ${sink.column.name}: ${error.message}');
    }
  }
}

// parsing values from bytes; each throws a FormatException showing the
// text. Spaces and tabs around a value are ignored.

String shown(Uint8List bytes, int start, int end) =>
    '"${utf8.decode(bytes.sublist(start, end), allowMalformed: true)}"';

@pragma('vm:prefer-inline')
bool _isBlank(int byte) => byte == 0x20 || byte == 0x09;

/// A whole number, optionally signed.
@pragma('vm:unsafe:no-bounds-checks')
int parseWhole(Uint8List bytes, int start, int end) {
  var from = start;
  var to = end;
  while (from < to && _isBlank(bytes[from])) {
    from++;
  }
  while (to > from && _isBlank(bytes[to - 1])) {
    to--;
  }
  var at = from;
  var negative = false;
  if (at < to && (bytes[at] == 0x2D || bytes[at] == 0x2B)) {
    negative = bytes[at] == 0x2D;
    at++;
  }
  if (at < to && to - at <= 18) {
    var value = 0;
    for (; at < to; at++) {
      final digit = bytes[at] - 0x30;
      if (digit < 0 || digit > 9) break;
      value = value * 10 + digit;
    }
    if (at == to) return negative ? -value : value;
  } else if (at < to) {
    // too long to sum safely: let the platform check the range
    final value = int.tryParse(String.fromCharCodes(bytes, from, to));
    if (value != null) return value;
  }
  throw FormatException('${shown(bytes, start, end)} is not a whole number');
}

const _exactPowers = [
  1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, //
  1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
];

/// A decimal number, correctly rounded: an exact fast path for short
/// numbers, Eisel–Lemire for up to 18 significant digits, and
/// [double.parse] for the rest, and for `NaN` or `inf`.
@pragma('vm:unsafe:no-bounds-checks')
double parseDecimal(Uint8List bytes, int start, int end) {
  var from = start;
  var to = end;
  while (from < to && _isBlank(bytes[from])) {
    from++;
  }
  while (to > from && _isBlank(bytes[to - 1])) {
    to--;
  }
  var at = from;
  var negative = false;
  if (at < to && (bytes[at] == 0x2D || bytes[at] == 0x2B)) {
    negative = bytes[at] == 0x2D;
    at++;
  }
  var mantissa = 0;
  var digits = 0;
  var scale = 0; // the power of ten to apply
  var any = false;
  var exact = true;
  for (; at < to; at++) {
    final digit = bytes[at] - 0x30;
    if (digit < 0 || digit > 9) break;
    any = true;
    if (digits < 18) {
      mantissa = mantissa * 10 + digit;
      if (mantissa != 0) digits++;
    } else {
      scale++;
      if (digit != 0) exact = false;
    }
  }
  if (at < to && bytes[at] == 0x2E) {
    for (at++; at < to; at++) {
      final digit = bytes[at] - 0x30;
      if (digit < 0 || digit > 9) break;
      any = true;
      if (digits < 18) {
        mantissa = mantissa * 10 + digit;
        if (mantissa != 0) digits++;
        scale--;
      } else if (digit != 0) {
        exact = false;
      }
    }
  }
  if (any && at < to && (bytes[at] | 0x20) == 0x65) {
    at++;
    var exponentNegative = false;
    if (at < to && (bytes[at] == 0x2D || bytes[at] == 0x2B)) {
      exponentNegative = bytes[at] == 0x2D;
      at++;
    }
    var exponent = 0;
    final exponentStart = at;
    for (; at < to; at++) {
      final digit = bytes[at] - 0x30;
      if (digit < 0 || digit > 9) break;
      if (exponent < 100000) exponent = exponent * 10 + digit;
    }
    if (at == exponentStart) any = false;
    scale += exponentNegative ? -exponent : exponent;
  }
  if (any && at == to && exact) {
    if (mantissa < (1 << 53)) {
      if (scale == 0) {
        return negative ? -mantissa.toDouble() : mantissa.toDouble();
      }
      if (scale > 0 && scale <= 22) {
        final value = mantissa * _exactPowers[scale];
        return negative ? -value : value;
      }
      if (scale < 0 && scale >= -22) {
        final value = mantissa / _exactPowers[-scale];
        return negative ? -value : value;
      }
    }
    final value = _eiselLemire(mantissa, scale, negative);
    if (value != null) return value;
  }
  final text = String.fromCharCodes(bytes, from, to);
  final value = double.tryParse(text) ??
      switch (text.toLowerCase()) {
        'nan' || '+nan' || '-nan' => double.nan,
        'inf' || '+inf' || 'infinity' || '+infinity' => double.infinity,
        '-inf' || '-infinity' => double.negativeInfinity,
        _ => null,
      };
  if (value == null) {
    throw FormatException('${shown(bytes, start, end)} is not a number');
  }
  return value;
}

/// `true` or `false` in any case, or `1` or `0`.
@pragma('vm:unsafe:no-bounds-checks')
bool _parseFlag(Uint8List bytes, int start, int end) {
  var from = start;
  var to = end;
  while (from < to && _isBlank(bytes[from])) {
    from++;
  }
  while (to > from && _isBlank(bytes[to - 1])) {
    to--;
  }
  final width = to - from;
  if (width == 1) {
    if (bytes[from] == 0x31) return true;
    if (bytes[from] == 0x30) return false;
  } else if (width == 4 &&
      bytes[from] | 0x20 == 0x74 &&
      bytes[from + 1] | 0x20 == 0x72 &&
      bytes[from + 2] | 0x20 == 0x75 &&
      bytes[from + 3] | 0x20 == 0x65) {
    return true;
  } else if (width == 5 &&
      bytes[from] | 0x20 == 0x66 &&
      bytes[from + 1] | 0x20 == 0x61 &&
      bytes[from + 2] | 0x20 == 0x6C &&
      bytes[from + 3] | 0x20 == 0x73 &&
      bytes[from + 4] | 0x20 == 0x65) {
    return false;
  }
  throw FormatException('${shown(bytes, start, end)} is not true or false');
}

/// [digits] decimal digits at [at], or -1 when they are not all digits.
@pragma('vm:unsafe:no-bounds-checks')
@pragma('vm:prefer-inline')
int _digitsAt(Uint8List bytes, int at, int end, int digits) {
  if (at + digits > end) return -1;
  var value = 0;
  for (var i = 0; i < digits; i++) {
    final digit = bytes[at + i] - 0x30;
    if (digit < 0 || digit > 9) return -1;
    value = value * 10 + digit;
  }
  return value;
}

const int _notADate = -(1 << 62);

/// The days since 1970 of the ISO 8601 date at `bytes[at, at + 10)`, or
/// [_notADate].
@pragma('vm:unsafe:no-bounds-checks')
int _dateAt(Uint8List bytes, int at, int end) {
  if (at + 10 > end) return _notADate;
  final year = _digitsAt(bytes, at, end, 4);
  final month = _digitsAt(bytes, at + 5, end, 2);
  final day = _digitsAt(bytes, at + 8, end, 2);
  if (year < 0 ||
      bytes[at + 4] != 0x2D ||
      bytes[at + 7] != 0x2D ||
      month < 1 ||
      month > 12 ||
      day < 1 ||
      day > daysInMonth(year, month)) {
    return _notADate;
  }
  // dates often come in order: reuse the start of the last month seen
  final yearMonth = year * 16 + month;
  if (yearMonth != _lastYearMonth) {
    _lastYearMonth = yearMonth;
    _lastMonthStart = daysFromCivil(year, month, 1);
  }
  return _lastMonthStart + day - 1;
}

int _lastYearMonth = -1;
int _lastMonthStart = 0;

/// An ISO 8601 date, `2024-03-01`, as days since 1970.
int parseDate(Uint8List bytes, int start, int end) {
  var from = start;
  var to = end;
  while (from < to && _isBlank(bytes[from])) {
    from++;
  }
  while (to > from && _isBlank(bytes[to - 1])) {
    to--;
  }
  final days = to - from == 10 ? _dateAt(bytes, from, to) : _notADate;
  if (days == _notADate) {
    throw FormatException(
        '${shown(bytes, start, end)} is not a date like 2024-03-01');
  }
  return days;
}

/// An ISO 8601 date and time as microseconds since 1970 UTC. A time
/// without an offset is taken as UTC; a date alone is its midnight.
@pragma('vm:unsafe:no-bounds-checks')
int parseDateTime(Uint8List bytes, int start, int end) {
  var from = start;
  var to = end;
  while (from < to && _isBlank(bytes[from])) {
    from++;
  }
  while (to > from && _isBlank(bytes[to - 1])) {
    to--;
  }
  Never fail() => throw FormatException(
      '${shown(bytes, start, end)} is not a date and time like '
      '2024-03-01T12:30:00Z');
  final days = _dateAt(bytes, from, to);
  if (days == _notADate) fail();
  var micros = days * Duration.microsecondsPerDay;
  var at = from + 10;
  if (at == to) return micros;
  if (bytes[at] != 0x54 && bytes[at] != 0x20 && bytes[at] != 0x74) fail();
  final hour = _digitsAt(bytes, at + 1, to, 2);
  final minute = _digitsAt(bytes, at + 4, to, 2);
  if (hour < 0 || hour > 23 || minute < 0 || minute > 59) fail();
  if (bytes[at + 3] != 0x3A) fail();
  micros += hour * Duration.microsecondsPerHour +
      minute * Duration.microsecondsPerMinute;
  at += 6;
  if (at < to && bytes[at] == 0x3A) {
    final second = _digitsAt(bytes, at + 1, to, 2);
    if (second < 0 || second > 59) fail();
    micros += second * Duration.microsecondsPerSecond;
    at += 3;
    if (at < to && (bytes[at] == 0x2E || bytes[at] == 0x2C)) {
      at++;
      var scale = 100000;
      final fractionStart = at;
      for (; at < to; at++) {
        final digit = bytes[at] - 0x30;
        if (digit < 0 || digit > 9) break;
        micros += digit * scale; // digits past microseconds are dropped
        scale ~/= 10;
      }
      if (at == fractionStart) fail();
    }
  }
  if (at == to) return micros;
  final sign = bytes[at];
  if ((sign | 0x20) == 0x7A && at + 1 == to) return micros;
  if (sign != 0x2B && sign != 0x2D) fail();
  final offsetHours = _digitsAt(bytes, at + 1, to, 2);
  if (offsetHours < 0) fail();
  var offsetMinutes = 0;
  at += 3;
  if (at < to) {
    if (bytes[at] == 0x3A) at++;
    offsetMinutes = _digitsAt(bytes, at, to, 2);
    if (offsetMinutes < 0 || at + 2 != to) fail();
  }
  final offset = offsetHours * Duration.microsecondsPerHour +
      offsetMinutes * Duration.microsecondsPerMinute;
  return sign == 0x2B ? micros - offset : micros + offset;
}

// Eisel–Lemire: a decimal mantissa times a power of ten, correctly
// rounded, from a 128-bit approximation of the power; `null` in the rare
// cases it cannot decide. As in Go's strconv.

const int _lemireMinExponent = -348;
const int _lemireMaxExponent = 347;

/// Per power of ten from -348 to 347: its 128-bit mantissa, rounded down,
/// as high then low 64 bits, made once on first use.
final Int64List _lemirePowers = () {
  final count = _lemireMaxExponent - _lemireMinExponent + 1;
  final out = Int64List(count * 2);
  final mask = (BigInt.one << 64) - BigInt.one;
  final ten = BigInt.from(10);
  for (var e = _lemireMinExponent; e <= _lemireMaxExponent; e++) {
    BigInt value;
    if (e >= 0) {
      value = ten.pow(e);
      final bits = value.bitLength;
      value = bits > 128 ? value >> (bits - 128) : value << (128 - bits);
    } else {
      final divisor = ten.pow(-e);
      var shift = 127 + divisor.bitLength;
      value = (BigInt.one << shift) ~/ divisor;
      while (value.bitLength > 128) {
        shift--;
        value = (BigInt.one << shift) ~/ divisor;
      }
      while (value.bitLength < 128) {
        shift++;
        value = (BigInt.one << shift) ~/ divisor;
      }
    }
    final i = (e - _lemireMinExponent) * 2;
    out[i] = (value >> 64).toSigned(64).toInt();
    out[i + 1] = (value & mask).toSigned(64).toInt();
  }
  return out;
}();

final _bitsOfDouble = ByteData(8);

/// Whether unsigned [a] is below unsigned [b].
@pragma('vm:prefer-inline')
bool _below(int a, int b) =>
    (a ^ 0x8000000000000000) < (b ^ 0x8000000000000000);

/// The high 64 bits of the unsigned 128-bit product of [a] and [b]; the
/// low 64 bits are `a * b`.
@pragma('vm:prefer-inline')
int _multiplyHigh(int a, int b) {
  const low32 = 0xFFFFFFFF;
  final a0 = a & low32;
  final a1 = a >>> 32;
  final b0 = b & low32;
  final b1 = b >>> 32;
  final p00 = a0 * b0;
  final p01 = a0 * b1;
  final p10 = a1 * b0;
  final middle = (p00 >>> 32) + (p01 & low32) + (p10 & low32);
  return a1 * b1 + (p01 >>> 32) + (p10 >>> 32) + (middle >>> 32);
}

double? _eiselLemire(int mantissa, int exponent, bool negative) {
  if (mantissa == 0) return negative ? -0.0 : 0.0;
  if (exponent < _lemireMinExponent || exponent > _lemireMaxExponent) {
    return null;
  }
  final zeros = 64 - mantissa.bitLength;
  final man = mantissa << zeros;
  var exponent2 = ((217706 * exponent) >> 16) + 64 + 1023 - zeros;
  final row = (exponent - _lemireMinExponent) * 2;
  final powerHigh = _lemirePowers[row];
  var high = _multiplyHigh(man, powerHigh);
  var low = man * powerHigh;
  if (high & 0x1FF == 0x1FF && _below(low + man, man)) {
    final powerLow = _lemirePowers[row + 1];
    final yHigh = _multiplyHigh(man, powerLow);
    final yLow = man * powerLow;
    var mergedHigh = high;
    final mergedLow = low + yHigh;
    if (_below(mergedLow, low)) mergedHigh++;
    if (mergedHigh & 0x1FF == 0x1FF &&
        mergedLow + 1 == 0 &&
        _below(yLow + man, man)) {
      return null;
    }
    high = mergedHigh;
    low = mergedLow;
  }
  final top = high >>> 63;
  var result = high >>> (top + 9);
  exponent2 -= 1 ^ top;
  if (low == 0 && high & 0x1FF == 0 && result & 3 == 1) return null;
  result += result & 1;
  result >>>= 1;
  if (result >>> 53 > 0) {
    result >>>= 1;
    exponent2 += 1;
  }
  if (exponent2 < 1 || exponent2 >= 0x7FF) return null;
  var bits = (exponent2 << 52) | (result & 0x000FFFFFFFFFFFFF);
  if (negative) bits |= 0x8000000000000000;
  _bitsOfDouble.setInt64(0, bits);
  return _bitsOfDouble.getFloat64(0);
}
