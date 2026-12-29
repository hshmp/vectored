// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'data_frame.dart';
import 'read_csv.dart';
import 'read_json.dart';

/// Adding rows to a table as their bytes arrive: from a file being read,
/// a socket or an HTTP response.
///
/// Each piece the source delivers is one batch: its complete records are
/// parsed straight into typed columns and added as one change, so watches
/// hear of each batch once and undo takes back a batch at a time. Totals,
/// indexes, live groups and windows follow every batch. A record split
/// between pieces waits for the rest of its bytes.
///
/// A source that delivers many tiny pieces, such as one line at a time,
/// makes small chunks; [DataFrame.compact] packs them later.
extension FrameIngest on DataFrame {
  /// Adds the CSV records [source] delivers, returning how many rows were
  /// added once it ends.
  ///
  /// Records are read as by [DataFrame.fromCsv] into this table's columns:
  /// with a [header] each column is found by name, without one the
  /// columns take the first fields in order.
  ///
  /// ```dart
  /// final added = await trades.addCsv(File('trades.csv').openRead());
  /// ```
  ///
  /// A bad record fails its batch, which adds nothing, and the returned
  /// future completes with the [FormatException]; rows of earlier batches
  /// stay.
  Future<int> addCsv(
    Stream<List<int>> source, {
    String separator = ',',
    bool header = true,
    Set<String> missing = const {''},
  }) {
    final columns = schema.columns;
    Uint8List? headerLine;
    final splitter = _CsvRecords();
    return _ingest(source, splitter.completeLength, (bytes) {
      var records = bytes;
      if (header) {
        final named = headerLine;
        if (named == null) {
          // the first complete record names the fields, for every batch
          final end = splitter.firstRecordEnd(bytes);
          headerLine = Uint8List.fromList(Uint8List.sublistView(bytes, 0, end));
          if (_blank(Uint8List.sublistView(bytes, end))) return null;
        } else {
          records = Uint8List(named.length + bytes.length)
            ..setAll(0, named)
            ..setAll(named.length, bytes);
        }
      } else if (_blank(records)) {
        return null;
      }
      return readCsv(records, columns,
          separator: separator,
          header: header,
          missing: missing,
          chunkSize: chunkSize,
          tracked: const []);
    });
  }

  /// Adds the JSON Lines records [source] delivers, one object per line,
  /// returning how many rows were added once it ends.
  ///
  /// Records are read as by [DataFrame.fromJson] into this table's
  /// columns.
  ///
  /// ```dart
  /// final added = await events.addJsonLines(socket);
  /// ```
  ///
  /// A bad record fails its batch, which adds nothing, and the returned
  /// future completes with the [FormatException]; rows of earlier batches
  /// stay.
  Future<int> addJsonLines(Stream<List<int>> source) {
    final columns = schema.columns;
    return _ingest(source, _lastLineEnd, (bytes) {
      if (_blank(bytes)) return null;
      return readJson(bytes, columns, chunkSize: chunkSize, tracked: const []);
    });
  }

  /// Feeds [source] through [parse] a batch of complete records at a time;
  /// [complete] says how many leading bytes of the buffer are whole
  /// records.
  Future<int> _ingest(
      Stream<List<int>> source,
      int Function(Uint8List buffer, int scanned) complete,
      DataFrame? Function(Uint8List records) parse) async {
    checkWritable();
    var buffer = Uint8List(0);
    var added = 0;

    void addBatch(Uint8List records) {
      final batch = parse(records);
      if (batch == null || batch.length == 0) return;
      appendFrame(batch);
      added += batch.length;
    }

    await for (final piece in source) {
      if (piece.isEmpty) continue;
      final scanned = buffer.length;
      buffer = Uint8List(buffer.length + piece.length)
        ..setAll(0, buffer)
        ..setAll(scanned, piece);
      final end = complete(buffer, scanned);
      if (end == 0) continue;
      final records = Uint8List.sublistView(buffer, 0, end);
      buffer = Uint8List.fromList(Uint8List.sublistView(buffer, end));
      addBatch(records);
    }
    // the last record may have no line break after it
    if (buffer.isNotEmpty) addBatch(buffer);
    return added;
  }
}

/// Whether [bytes] hold only spaces and line breaks.
bool _blank(Uint8List bytes) {
  for (final byte in bytes) {
    if (byte != 0x20 && byte != 0x09 && byte != 0x0D && byte != 0x0A) {
      return false;
    }
  }
  return true;
}

/// How many leading bytes of [buffer] end in a line break; JSON strings
/// hold no raw line breaks, so each one ends a record.
int _lastLineEnd(Uint8List buffer, int scanned) {
  for (var at = buffer.length - 1; at >= scanned; at--) {
    if (buffer[at] == 0x0A) return at + 1;
  }
  return 0;
}

/// Finds where CSV records end across pieces: a line break outside
/// quotes. A doubled quote inside a quoted field flips twice, so counting
/// quotes is enough.
final class _CsvRecords {
  // whether the buffer's end is inside quotes; the buffer always starts
  // at a record, so this carries over as bytes are added
  bool _quoted = false;

  /// How many leading bytes of [buffer] are complete records; bytes before
  /// [scanned] were seen by the last call.
  int completeLength(Uint8List buffer, int scanned) {
    var end = 0;
    for (var at = scanned; at < buffer.length; at++) {
      final byte = buffer[at];
      if (byte == 0x22) {
        _quoted = !_quoted;
      } else if (byte == 0x0A && !_quoted) {
        end = at + 1;
      }
    }
    return end;
  }

  /// Where the first record of complete [records] ends.
  int firstRecordEnd(Uint8List records) {
    var quoted = false;
    for (var at = 0; at < records.length; at++) {
      final byte = records[at];
      if (byte == 0x22) {
        quoted = !quoted;
      } else if (byte == 0x0A && !quoted) {
        return at + 1;
      }
    }
    return records.length;
  }
}
