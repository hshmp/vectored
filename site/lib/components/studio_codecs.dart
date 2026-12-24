import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vectored/vectored.dart';

class DecodedDataset {
  final String name;
  final String format;
  final int byteLength;
  final int decodeUs;
  final DataFrame frame;
  final String loaderDartCode;
  final String? note;

  const DecodedDataset({
    required this.name,
    required this.format,
    required this.byteLength,
    required this.decodeUs,
    required this.frame,
    required this.loaderDartCode,
    this.note,
  });
}

const _unsupportedBinaryExts = {
  '.xlsx',
  '.xls',
  '.ods',
  '.pdf',
  '.png',
  '.jpg',
  '.jpeg',
  '.gif',
  '.webp',
  '.bmp',
  '.ico',
  '.svg',
  '.zip',
  '.gz',
  '.tar',
  '.7z',
  '.rar',
  '.mp4',
  '.mov',
  '.mp3',
  '.wav',
  '.exe',
  '.dll',
  '.so',
  '.dylib',
  '.wasm',
  '.sqlite',
  '.db',
  '.docx',
  '.pptx',
};

/// Auto-detects format by magic bytes / extension, infers schema for CSV/JSON,
/// and decodes directly through `package:vectored`.
DecodedDataset decodeFileToFrame(String filename, Uint8List bytes) {
  if (bytes.isEmpty) {
    throw const FormatException('File is empty (0 bytes).');
  }
  if (bytes.length > 64 * 1024 * 1024) {
    final mb = (bytes.length / (1024 * 1024)).toStringAsFixed(1);
    throw FormatException(
      'File is $mb MB. The browser WebAssembly studio supports files up to 64 MB.',
    );
  }

  final lower = filename.toLowerCase();
  final sw = Stopwatch()..start();

  // Check binary magic bytes first so misnamed files still decode cleanly.
  if (_hasMagic(bytes, const [0x50, 0x41, 0x52, 0x31]) ||
      lower.endsWith('.parquet')) {
    final frame = DataFrame.fromParquet(bytes);
    sw.stop();
    return DecodedDataset(
      name: filename,
      format: 'Parquet',
      byteLength: bytes.length,
      decodeUs: sw.elapsedMicroseconds,
      frame: frame,
      loaderDartCode: 'final table = DataFrame.fromParquet(bytes);',
    );
  }

  if (_hasMagic(bytes, const [0x41, 0x52, 0x52, 0x4F, 0x57, 0x31]) ||
      _hasMagic(bytes, const [0xFF, 0xFF, 0xFF, 0xFF]) ||
      lower.endsWith('.arrow') ||
      lower.endsWith('.feather') ||
      lower.endsWith('.ipc')) {
    final frame = DataFrame.fromArrow(bytes);
    sw.stop();
    return DecodedDataset(
      name: filename,
      format: 'Arrow',
      byteLength: bytes.length,
      decodeUs: sw.elapsedMicroseconds,
      frame: frame,
      loaderDartCode: 'final table = DataFrame.fromArrow(bytes);',
    );
  }

  if (_hasMagic(bytes, const [0x56, 0x43, 0x54, 0x52]) ||
      lower.endsWith('.vctr')) {
    final frame = DataFrame.fromVectored(bytes);
    sw.stop();
    return DecodedDataset(
      name: filename,
      format: 'Vectored (.vctr)',
      byteLength: bytes.length,
      decodeUs: sw.elapsedMicroseconds,
      frame: frame,
      loaderDartCode: 'final table = DataFrame.fromVectored(bytes);',
    );
  }

  // Reject known non-tabular binary extensions or binary payloads before
  // attempting text CSV/JSON decoding.
  for (final ext in _unsupportedBinaryExts) {
    if (lower.endsWith(ext)) {
      throw FormatException(
        'Unsupported file format ($ext). Drop a Parquet, Arrow, .vctr, CSV, TSV, JSON, or NDJSON file.',
      );
    }
  }
  if (_looksBinary(bytes)) {
    throw const FormatException(
      'Unrecognized binary file. Supported formats: Parquet, Arrow/Feather, .vctr, CSV, TSV, JSON, and NDJSON.',
    );
  }

  if (lower.endsWith('.json') ||
      lower.endsWith('.jsonl') ||
      lower.endsWith('.ndjson') ||
      _looksLikeJson(bytes)) {
    final (columns, skippedNested) = _inferJsonColumns(bytes);
    final frame = _readJsonWithFallback(bytes, columns);
    sw.stop();
    return DecodedDataset(
      name: filename,
      format: lower.endsWith('.jsonl') || lower.endsWith('.ndjson')
          ? 'NDJSON'
          : 'JSON',
      byteLength: bytes.length,
      decodeUs: sw.elapsedMicroseconds,
      frame: frame,
      loaderDartCode: _formatSchemaLoader('fromJson', frame.schema),
      note: skippedNested > 0
          ? 'Skipped $skippedNested nested object/array ${skippedNested == 1 ? 'field' : 'fields'}'
          : null,
    );
  }

  // Default: CSV / TSV with separator auto-detection + schema inference.
  final separator = lower.endsWith('.tsv') ? '\t' : _detectCsvSeparator(bytes);
  final (columns, skippedHeaders) = _inferCsvColumns(bytes, separator);
  final frame = _readCsvWithFallback(bytes, columns, separator);
  sw.stop();
  return DecodedDataset(
    name: filename,
    format: separator == '\t' ? 'TSV' : 'CSV',
    byteLength: bytes.length,
    decodeUs: sw.elapsedMicroseconds,
    frame: frame,
    loaderDartCode: _formatSchemaLoader(
      'fromCsv',
      frame.schema,
      extraArg: separator == ','
          ? null
          : "separator: '${separator == '\t' ? r'\t' : separator}'",
    ),
    note: skippedHeaders > 0
        ? 'Skipped $skippedHeaders blank or duplicate header ${skippedHeaders == 1 ? 'column' : 'columns'}'
        : null,
  );
}

bool _hasMagic(Uint8List bytes, List<int> magic) {
  if (bytes.length < magic.length) return false;
  for (var i = 0; i < magic.length; i++) {
    if (bytes[i] != magic[i]) return false;
  }
  return true;
}

bool _looksBinary(Uint8List bytes) {
  final sampleLen = math.min(bytes.length, 4096);
  var suspicious = 0;
  for (var i = 0; i < sampleLen; i++) {
    final b = bytes[i];
    if (b == 0x00) return true; // NUL byte in text file
    if (b < 0x09 || (b > 0x0D && b < 0x20)) suspicious++;
  }
  return suspicious > sampleLen * 0.05;
}

bool _looksLikeJson(Uint8List bytes) {
  var i = bytes.length >= 3 &&
          bytes[0] == 0xEF &&
          bytes[1] == 0xBB &&
          bytes[2] == 0xBF
      ? 3
      : 0;
  while (i < bytes.length && bytes[i] <= 0x20) {
    i++;
  }
  if (i >= bytes.length) return false;
  return bytes[i] == 0x5B || bytes[i] == 0x7B; // '[' or '{'
}

String _detectCsvSeparator(Uint8List bytes) {
  final sampleLen = math.min(bytes.length, 4096);
  final sample = utf8.decode(bytes.sublist(0, sampleLen), allowMalformed: true);
  final firstLine = sample.split(RegExp(r'\r?\n')).firstWhere(
        (l) => l.trim().isNotEmpty,
        orElse: () => '',
      );
  var commas = 0;
  var tabs = 0;
  var semis = 0;
  var inQuote = false;
  for (var i = 0; i < firstLine.length; i++) {
    final c = firstLine[i];
    if (c == '"') {
      inQuote = !inQuote;
    } else if (!inQuote) {
      if (c == ',') commas++;
      if (c == '\t') tabs++;
      if (c == ';') semis++;
    }
  }
  if (tabs > commas && tabs >= semis) return '\t';
  if (semis > commas && semis > tabs) return ';';
  return ',';
}

List<List<String>> _parseSampleCsvLines(
  Uint8List bytes,
  String separator, {
  int maxRows = 250,
}) {
  final sampleLen = math.min(bytes.length, 262144);
  var text = utf8.decode(bytes.sublist(0, sampleLen), allowMalformed: true);
  if (text.startsWith('\uFEFF')) text = text.substring(1);

  final rows = <List<String>>[];
  final row = <String>[];
  final field = StringBuffer();
  var inQuote = false;
  final sepUnit = separator.codeUnitAt(0);

  for (var i = 0; i < text.length; i++) {
    final cu = text.codeUnitAt(i);
    if (inQuote) {
      if (cu == 0x22) {
        if (i + 1 < text.length && text.codeUnitAt(i + 1) == 0x22) {
          field.write('"');
          i++;
        } else {
          inQuote = false;
        }
      } else {
        field.writeCharCode(cu);
      }
    } else {
      if (cu == 0x22 && field.isEmpty) {
        inQuote = true;
      } else if (cu == sepUnit) {
        row.add(field.toString());
        field.clear();
      } else if (cu == 0x0A || cu == 0x0D) {
        if (cu == 0x0D && i + 1 < text.length && text.codeUnitAt(i + 1) == 0x0A) {
          i++;
        }
        row.add(field.toString());
        field.clear();
        if (row.any((v) => v.isNotEmpty)) {
          rows.add(List<String>.from(row));
          if (rows.length > maxRows) break;
        }
        row.clear();
      } else {
        field.writeCharCode(cu);
      }
    }
  }
  if ((field.isNotEmpty || row.isNotEmpty) && rows.length <= maxRows) {
    row.add(field.toString());
    if (row.any((v) => v.isNotEmpty)) rows.add(row);
  }
  return rows;
}

(List<Column<Object?>>, int) _inferCsvColumns(Uint8List bytes, String separator) {
  final rows = _parseSampleCsvLines(bytes, separator);
  if (rows.isEmpty) {
    throw const FormatException('CSV file appears empty.');
  }
  final header = rows.first;
  final seen = <String>{};
  final keptIndices = <(int, String)>[];
  var skipped = 0;

  // Match exact raw header names that DataFrame.fromCsv looks up; skip blank
  // or duplicate headers cleanly so fromCsv never rejects the schema.
  for (var i = 0; i < header.length; i++) {
    final raw = header[i];
    if (raw.trim().isEmpty || !seen.add(raw)) {
      skipped++;
      continue;
    }
    keptIndices.add((i, raw));
  }

  if (keptIndices.isEmpty) {
    throw const FormatException('CSV header has no valid column names.');
  }

  final cols = <Column<Object?>>[];
  for (final (colIdx, colName) in keptIndices) {
    var hasNull = false;
    var nonEmpty = 0;
    var allBool = true;
    var allInt = true;
    var needsLong = false;
    var allDouble = true;

    for (var r = 1; r < rows.length; r++) {
      final val = colIdx < rows[r].length ? rows[r][colIdx].trim() : '';
      final lower = val.toLowerCase();
      if (val.isEmpty ||
          lower == 'null' ||
          lower == 'na' ||
          lower == 'n/a' ||
          lower == 'nan') {
        hasNull = true;
        continue;
      }
      nonEmpty++;
      if (lower != 'true' && lower != 'false') allBool = false;
      final parsedInt = int.tryParse(val);
      if (parsedInt == null) {
        allInt = false;
      } else if (parsedInt < -2147483648 || parsedInt > 2147483647) {
        needsLong = true;
      }
      if (double.tryParse(val) == null) allDouble = false;
    }

    Column<Object?> col;
    if (nonEmpty == 0) {
      col = Column.strings(colName).nullable;
    } else if (allBool) {
      col = hasNull ? Column.bools(colName).nullable : Column.bools(colName);
    } else if (allInt) {
      if (needsLong) {
        col = hasNull ? Column.longs(colName).nullable : Column.longs(colName);
      } else {
        col = hasNull ? Column.ints(colName).nullable : Column.ints(colName);
      }
    } else if (allDouble) {
      col = hasNull
          ? Column.doubles(colName).nullable
          : Column.doubles(colName);
    } else {
      col = hasNull
          ? Column.strings(colName).nullable
          : Column.strings(colName);
    }
    cols.add(col);
  }
  return (cols, skipped);
}

const _csvMissingTokens = {'', 'null', 'NULL', 'NA', 'N/A', 'NaN'};

DataFrame _readCsvWithFallback(
  Uint8List bytes,
  List<Column<Object?>> initialColumns,
  String separator,
) {
  var cols = List<Column<Object?>>.from(initialColumns);
  final maxAttempts = cols.length * 2 + 2;

  for (var attempt = 0; attempt < maxAttempts; attempt++) {
    try {
      return DataFrame.fromCsv(
        bytes,
        cols,
        separator: separator,
        missing: _csvMissingTokens,
      );
    } on FormatException catch (e) {
      // Try to widen ONLY the single failing column named in FormatException
      // (e.g. `... column "price" ...` or `... "price" ...`), keeping every
      // other column at its inferred numeric/bool type.
      final widenedIndex = _findFailingColumnIndex(e.message, cols);
      if (widenedIndex != null) {
        final cur = cols[widenedIndex];
        final next = _widenColumn(cur);
        if (next != null) {
          cols[widenedIndex] = next;
          continue;
        }
      }
      // Broad fallback if the exception didn't name a widenable column.
      var changed = false;
      for (var i = 0; i < cols.length; i++) {
        final next = _widenColumn(cols[i]);
        if (next != null) {
          cols[i] = next;
          changed = true;
        }
      }
      if (!changed) rethrow;
    }
  }
  return DataFrame.fromCsv(
    bytes,
    [for (final c in cols) Column.strings(c.name).nullable],
    separator: separator,
    missing: _csvMissingTokens,
  );
}

int? _findFailingColumnIndex(String message, List<Column<Object?>> cols) {
  for (var i = 0; i < cols.length; i++) {
    final name = cols[i].name;
    if (message.contains('"$name"') || message.contains("'$name'")) {
      return i;
    }
  }
  return null;
}

Column<Object?>? _widenColumn(Column<Object?> col) {
  if (!col.isNullable) {
    return switch (col.kind) {
      ColumnKind.ints => Column.ints(col.name).nullable,
      ColumnKind.longs => Column.longs(col.name).nullable,
      ColumnKind.floats => Column.floats(col.name).nullable,
      ColumnKind.doubles => Column.doubles(col.name).nullable,
      ColumnKind.bools => Column.bools(col.name).nullable,
      ColumnKind.strings => Column.strings(col.name).nullable,
      _ => Column.strings(col.name).nullable,
    };
  }
  return switch (col.kind) {
    ColumnKind.ints => Column.longs(col.name).nullable,
    ColumnKind.longs => Column.doubles(col.name).nullable,
    ColumnKind.floats => Column.doubles(col.name).nullable,
    ColumnKind.doubles || ColumnKind.bools => Column.strings(col.name).nullable,
    ColumnKind.strings => null,
    _ => Column.strings(col.name).nullable,
  };
}

(List<Column<Object?>>, int) _inferJsonColumns(Uint8List bytes) {
  final sampleLen = math.min(bytes.length, 524288);
  var text = utf8.decode(bytes.sublist(0, sampleLen), allowMalformed: true).trim();
  if (text.startsWith('\uFEFF')) text = text.substring(1).trim();

  final records = <Map<String, Object?>>[];
  if (text.startsWith('[')) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      if (decoded is List) {
        if (decoded.isEmpty) {
          throw const FormatException('JSON array is empty (0 records).');
        }
        for (var i = 0; i < math.min(decoded.length, 250); i++) {
          if (decoded[i] is Map<String, Object?>) {
            records.add(decoded[i] as Map<String, Object?>);
          } else if (decoded[i] is Map) {
            records.add(Map<String, Object?>.from(decoded[i] as Map));
          }
        }
      }
    } on FormatException {
      rethrow;
    } catch (_) {}
  } else {
    for (final line in text.split(RegExp(r'\r?\n'))) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          records.add(Map<String, Object?>.from(decoded));
          if (records.length >= 250) break;
        }
      } catch (_) {}
    }
  }

  if (records.isEmpty) {
    throw const FormatException(
      'JSON must be an array of flat objects ([{...}]) or JSON Lines ({...}).',
    );
  }

  final keyOrder = <String>[];
  final keySet = <String>{};
  for (final rec in records) {
    for (final k in rec.keys) {
      if (keySet.add(k)) keyOrder.add(k);
    }
  }

  final cols = <Column<Object?>>[];
  var skippedNested = 0;

  for (final key in keyOrder) {
    var hasNull = false;
    var hasNested = false;
    var nonEmpty = 0;
    var allBool = true;
    var allInt = true;
    var needsLong = false;
    var allNum = true;

    for (final rec in records) {
      final val = rec[key];
      if (val == null) {
        hasNull = true;
        continue;
      }
      if (val is Map || val is List) {
        hasNested = true;
        break;
      }
      nonEmpty++;
      if (val is! bool) allBool = false;
      if (val is int) {
        if (val < -2147483648 || val > 2147483647) needsLong = true;
      } else {
        allInt = false;
      }
      if (val is! num) allNum = false;
    }

    if (hasNested) {
      skippedNested++;
      continue;
    }

    if (nonEmpty == 0) {
      cols.add(Column.strings(key).nullable);
    } else if (allBool) {
      cols.add(hasNull ? Column.bools(key).nullable : Column.bools(key));
    } else if (allInt) {
      cols.add(needsLong
          ? (hasNull ? Column.longs(key).nullable : Column.longs(key))
          : (hasNull ? Column.ints(key).nullable : Column.ints(key)));
    } else if (allNum) {
      cols.add(hasNull ? Column.doubles(key).nullable : Column.doubles(key));
    } else {
      cols.add(hasNull ? Column.strings(key).nullable : Column.strings(key));
    }
  }

  if (cols.isEmpty) {
    throw const FormatException(
      'All fields in this JSON file are nested objects or arrays. Flatten top-level records to load them as columns.',
    );
  }
  return (cols, skippedNested);
}

DataFrame _readJsonWithFallback(
  Uint8List bytes,
  List<Column<Object?>> initialColumns,
) {
  var cols = List<Column<Object?>>.from(initialColumns);
  final maxAttempts = cols.length * 2 + 2;

  for (var attempt = 0; attempt < maxAttempts; attempt++) {
    try {
      return DataFrame.fromJson(bytes, cols);
    } on FormatException catch (e) {
      final idx = _findFailingColumnIndex(e.message, cols);
      if (idx != null) {
        final next = _widenColumn(cols[idx]);
        if (next != null) {
          cols[idx] = next;
          continue;
        }
        // If even string widening failed (e.g. a late row holds a nested
        // object/array for this key), drop that non-scalar column cleanly.
        if (cols.length > 1) {
          cols.removeAt(idx);
          continue;
        }
      }
      var changed = false;
      for (var i = 0; i < cols.length; i++) {
        final next = _widenColumn(cols[i]);
        if (next != null) {
          cols[i] = next;
          changed = true;
        }
      }
      if (!changed) rethrow;
    }
  }
  return DataFrame.fromJson(
    bytes,
    [for (final c in cols) Column.strings(c.name).nullable],
  );
}

String _formatSchemaLoader(
  String factoryName,
  Schema schema, {
  String? extraArg,
}) {
  final buf = StringBuffer('final table = DataFrame.$factoryName(\n  bytes,\n  [\n');
  for (final col in schema) {
    final ctor = switch (col.kind) {
      ColumnKind.ints => 'ints',
      ColumnKind.longs => 'longs',
      ColumnKind.floats => 'floats',
      ColumnKind.doubles => 'doubles',
      ColumnKind.strings => 'strings',
      ColumnKind.bools => 'bools',
      ColumnKind.dateTimes => 'dateTimes',
      ColumnKind.dates => 'dates',
      ColumnKind.durations => 'durations',
      ColumnKind.bytes => 'bytes',
    };
    final nullable = col.resultNullable ? '.nullable' : '';
    buf.writeln("    Column.$ctor('${col.name}')$nullable,");
  }
  buf.write('  ],');
  if (extraArg != null) buf.write('\n  $extraArg,');
  buf.write('\n);');
  return buf.toString();
}

/// Serializes any [DataFrame] into RFC 4180 CSV bytes.
Uint8List encodeFrameToCsv(DataFrame frame) {
  final cols = frame.schema.columns;
  final buf = StringBuffer();
  for (var c = 0; c < cols.length; c++) {
    if (c > 0) buf.write(',');
    buf.write(_csvEscape(cols[c].name));
  }
  buf.write('\n');

  final len = frame.length;
  for (var r = 0; r < len; r++) {
    for (var c = 0; c < cols.length; c++) {
      if (c > 0) buf.write(',');
      final val = frame.get(cols[c], r);
      if (val != null) {
        buf.write(_csvEscape(_formatExportValue(val)));
      }
    }
    buf.write('\n');
  }
  return Uint8List.fromList(utf8.encode(buf.toString()));
}

String _csvEscape(String value) {
  if (value.contains(',') ||
      value.contains('"') ||
      value.contains('\n') ||
      value.contains('\r')) {
    return '"${value.replaceAll('"', '""')}"';
  }
  return value;
}

/// Serializes any [DataFrame] into a JSON array of row objects.
Uint8List encodeFrameToJson(DataFrame frame) {
  final cols = frame.schema.columns;
  final rows = <Map<String, Object?>>[];
  final len = frame.length;
  for (var r = 0; r < len; r++) {
    final map = <String, Object?>{};
    for (final col in cols) {
      final val = frame.get(col, r);
      map[col.name] = switch (val) {
        null => null,
        num _ || bool _ || String _ => val,
        Uint8List b => base64Encode(b),
        DateTime dt => dt.toUtc().toIso8601String(),
        Duration d => d.inMicroseconds,
        _ => val.toString(),
      };
    }
    rows.add(map);
  }
  return Uint8List.fromList(utf8.encode(const JsonEncoder.withIndent('  ').convert(rows)));
}

String _formatExportValue(Object val) {
  if (val is Uint8List) return base64Encode(val);
  if (val is DateTime) return val.toUtc().toIso8601String();
  if (val is Duration) return '${val.inMicroseconds}us';
  return val.toString();
}

/// Formats a byte length cleanly (e.g. `1.42 MB`, `84.5 KB`).
String formatByteSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}
