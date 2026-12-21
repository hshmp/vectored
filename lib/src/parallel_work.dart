// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';
import 'bitset.dart';
import 'double_tensor.dart';
import 'float_tensor.dart';
import 'int_tensor.dart';
import 'long_tensor.dart';
import 'parallel/native.dart' as native;
import 'parallel/pool.dart';
import 'series.dart';
import 'text_series.dart';
import 'condition.dart';
import 'expr.dart';
import 'parallel_group.dart';
import 'schema.dart';
import 'data_frame.dart';

// Multi-core work for tables given a [WorkerPool].
//
// Workers read a table's chunks in place, through native memory: the first
// parallel operation on a chunk moves the columns it needs there, swapping
// the chunk's data the way an edit does, so its old copy is freed. Chunks
// never change in place, so workers read them without locks. Each worker
// gets a run of whole chunks and writes its answers into native memory,
// and the caller waits on the pool's latch.

/// Rows below which a table stays on one core: handing work out costs
/// more than it saves.
const int parallelRows = 1 << 16;

/// Where one column of a chunk lives in native memory, so a worker can
/// read it without a copy; plain numbers, so it can be sent.
final class ColumnView {
  final String name;
  final ColumnKind kind;
  final int length;

  // values, or flags for yes/no columns, or UTF-8 bytes for text
  final int data;

  // text only: how many bytes, and where row offsets start
  final int byteLength;
  final int offsets;

  // missing-value flags, or 0 when every row has a value
  final int nulls;

  const ColumnView(this.name, this.kind, this.length, this.data,
      {this.byteLength = 0, this.offsets = 0, this.nulls = 0});

  /// This column as an ordinary series over the native memory.
  Series<Object?> toSeries() {
    final words = (length + 31) >> 5;
    final missing = nulls == 0
        ? null
        : Bitset.wrap(length, native.viewUint32(nulls, words));
    final Series<Object?> stored = switch (storageKind(kind)) {
      ColumnKind.ints => IntSeries(
          name, IntTensor.wrap(native.viewInt32(data, length)),
          nulls: missing),
      ColumnKind.longs => LongSeries(
          name, LongTensor.wrap(native.viewInt64(data, length)),
          nulls: missing),
      ColumnKind.floats => FloatSeries(
          name, FloatTensor.wrap(native.viewFloat32(data, length)),
          nulls: missing),
      ColumnKind.doubles => DoubleSeries(
          name, DoubleTensor.wrap(native.viewFloat64(data, length)),
          nulls: missing),
      ColumnKind.bools => BoolSeries(
          name, Bitset.wrap(length, native.viewUint32(data, words)),
          nulls: missing),
      // text marks where its bytes and offsets are, for kernels
      ColumnKind.strings || ColumnKind.bytes => StringSeries.fromText(
          name,
          TextSeries.fromBytes(
              name,
              Scratch.marked(native.viewUint8(data, byteLength), data),
              Scratch.marked(native.viewInt32(offsets, length + 1), offsets)),
          nulls: missing),
      _ => throw StateError('No native form for ${kind.label}'),
    };
    return retag(kind, stored);
  }
}

/// A chunk as a worker sees it: some of its columns, in native memory.
final class ChunkView {
  final int length;
  final List<ColumnView> columns;

  const ChunkView(this.length, this.columns);

  FrameSegment toSegment() => FrameSegment(
      SeriesChunk(
          {for (final column in columns) column.name: column.toSeries()}),
      -1);
}

/// [series] with its values in native memory, and where they are; the
/// same series when they are there already, or `null` when its kind has
/// no native form.
(Series<Object?>, ColumnView)? _toNative(
    Series<Object?> series, ColumnKind kind) {
  final name = series.name;
  final length = series.length;
  Bitset? missing = series.nulls;
  var nulls = 0;
  if (missing != null) {
    var address = native.addressOf(missing.words);
    if (address == null) {
      final words = native.ownedUint32(missing.words.length)
        ..setAll(0, missing.words);
      missing = Bitset.wrap(length, words);
      address = native.addressOf(words)!;
    }
    nulls = address;
  }

  (Series<Object?>, ColumnView) numbers<L extends TypedData>(
      L buffer,
      int offset,
      L Function(int) own,
      Series<Object?> Function(L, Bitset?) wrap) {
    var address = native.addressOf(buffer);
    var values = buffer;
    if (address == null || offset != 0 || (buffer as List).length != length) {
      values = own(length);
      (values as List).setRange(0, length, buffer as List, offset);
      address = native.addressOf(values)!;
    } else if (identical(missing, series.nulls)) {
      return (series, ColumnView(name, kind, length, address, nulls: nulls));
    }
    return (
      retag(kind, wrap(values, missing)),
      ColumnView(name, kind, length, address, nulls: nulls),
    );
  }

  switch (untag(series)) {
    case IntSeries(:final tensor):
      return numbers<Int32List>(tensor.buffer, tensor.offset, native.ownedInt32,
          (v, m) => IntSeries(name, IntTensor.wrap(v), nulls: m));
    case LongSeries(:final tensor):
      return numbers<Int64List>(tensor.buffer, tensor.offset, native.ownedInt64,
          (v, m) => LongSeries(name, LongTensor.wrap(v), nulls: m));
    case FloatSeries(:final tensor):
      return numbers<Float32List>(
          tensor.buffer,
          tensor.offset,
          native.ownedFloat32,
          (v, m) => FloatSeries(name, FloatTensor.wrap(v), nulls: m));
    case DoubleSeries(:final tensor):
      return numbers<Float64List>(
          tensor.buffer,
          tensor.offset,
          native.ownedFloat64,
          (v, m) => DoubleSeries(name, DoubleTensor.wrap(v), nulls: m));
    case BoolSeries(:final values):
      var address = native.addressOf(values.words);
      var flags = values;
      if (address == null) {
        flags = Bitset.wrap(length,
            native.ownedUint32(values.words.length)..setAll(0, values.words));
        address = native.addressOf(flags.words)!;
      }
      return (
        BoolSeries(name, flags, nulls: missing),
        ColumnView(name, kind, length, address, nulls: nulls),
      );
    case StringSeries() || BytesSeries():
      final text = packedOf(series);
      var bytes = text.bytes;
      var offsets = text.offsets;
      var bytesAt = native.addressOf(bytes);
      var offsetsAt = native.addressOf(offsets);
      if (bytesAt == null || offsetsAt == null) {
        bytes = native.ownedUint8(bytes.length)..setAll(0, bytes);
        offsets = native.ownedInt32(offsets.length)..setAll(0, offsets);
        bytesAt = native.addressOf(bytes)!;
        offsetsAt = native.addressOf(offsets)!;
      }
      return (
        retag(
            kind,
            StringSeries.fromText(
                name, TextSeries.fromBytes(name, bytes, offsets),
                nulls: missing)),
        ColumnView(name, kind, length, bytesAt,
            byteLength: bytes.length, offsets: offsetsAt, nulls: nulls),
      );
    default:
      return null;
  }
}

// describing a table to workers

/// Fields per column of each chunk in a [Sources] table: length, values,
/// byte length, offsets and missing-value flags, as in [ColumnView].
const int fields = 5;

/// Where some columns of every chunk live in native memory, as one table
/// of numbers there, so a job carries a single address instead of an
/// object per chunk; sendable.
final class Sources {
  final int address;
  final int length;
  final List<String> names;
  final List<ColumnKind> kinds;

  const Sources(this.address, this.length, this.names, this.kinds);

  /// The field table, in a worker.
  Int64List view() => native.viewInt64(address, length);

  /// Chunk [chunk]'s columns, read from [table].
  ChunkView chunk(Int64List table, int chunk) {
    final base = chunk * names.length * fields;
    return ChunkView(table[base], [
      for (var c = 0; c < names.length; c++)
        ColumnView(
          names[c],
          kinds[c],
          table[base + c * fields],
          table[base + c * fields + 1],
          byteLength: table[base + c * fields + 2],
          offsets: table[base + c * fields + 3],
          nulls: table[base + c * fields + 4],
        ),
    ]);
  }
}

/// Evaluates [condition] on chunks [from] to [to] of [sources] in a
/// worker, writing each chunk's selected rows as flag words into [out],
/// starting at [starts].
void Function() _maskJob(Condition condition, Sources sources, int from, int to,
        int out, int outLength, Int32List starts) =>
    () {
      final table = sources.view();
      final words = native.viewUint32(out, outLength);
      for (var i = from; i < to; i++) {
        final chunk = sources.chunk(table, i).toSegment();
        words.setAll(starts[i], condition.evaluate(chunk).words);
      }
    };

extension FramePools on DataFrame {
  /// The pool to use for this table now, or `null` to stay on one core.
  WorkerPool? get activePool {
    final pool = workers;
    if (pool == null || pool.isClosed || !native.nativeAvailable) return null;
    if (storedRows < parallelRows || chunks.length < 2) return null;
    return pool;
  }

  /// Every chunk's [columns] in native memory, moving them there on first
  /// use, and the field table that says where; `null` when one of them
  /// can't move. Pass the table to [WorkerPool.runAndWait] as keepAlive.
  (Sources, Int64List)? nativeSources(List<Column<Object?>> columns) {
    final table = native.ownedInt64(chunks.length * columns.length * fields,
        zeroed: false);
    var at = 0;
    for (final chunk in chunks) {
      final data = chunk.columns;
      Map<String, Series<Object?>>? moved;
      for (final column in columns) {
        // a column listed twice reads the copy it already moved, so the
        // chunk keeps every copy the table describes
        final current = (moved ?? data)[column.name]!;
        final converted = _toNative(current, column.kind);
        if (converted == null) return null;
        final (series, view) = converted;
        if (!identical(series, current)) {
          (moved ??= {...data})[column.name] = series;
        }
        table[at++] = view.length;
        table[at++] = view.data;
        table[at++] = view.byteLength;
        table[at++] = view.offsets;
        table[at++] = view.nulls;
      }
      // like an edit: this table switches to the native copy
      if (moved != null) chunk.data = SeriesChunk(moved);
    }
    final sources = Sources(native.addressOf(table)!, table.length,
        [for (final c in columns) c.name], [for (final c in columns) c.kind]);
    return (sources, table);
  }

  /// Runs of whole chunks, [perWorker] per worker so uneven chunks even
  /// out.
  List<(int, int)> batches(WorkerPool pool, {int perWorker = 4}) {
    final count = chunks.length;
    final wanted = pool.size * perWorker;
    final parts = count < wanted ? count : wanted;
    return [
      for (var p = 0; p < parts; p++)
        (p * count ~/ parts, (p + 1) * count ~/ parts),
    ];
  }

  /// The rows [condition] selects in each chunk, before deletes; on the
  /// pool when this table has one and it pays.
  List<Bitset> selections(Condition condition) {
    final pool = activePool;
    final sendable = pool == null ? null : condition.forWorkers;
    if (pool != null && sendable != null) {
      final names = {for (final c in condition.columns) c.name};
      final columns = [
        for (final column in schema)
          if (names.contains(column.name)) column,
      ];
      if (nativeSources(columns) case (final sources, final table)) {
        // the condition holds any native memory its stand-in reads
        return _parallelSelections(pool, sendable, sources, table, condition);
      }
    }
    // chunks whose tracked ranges rule every row out are never read
    return [
      for (final chunk in chunks)
        condition.matchesNone(this, chunk)
            ? Bitset(chunk.length)
            : condition.evaluate(chunk),
    ];
  }

  List<Bitset> _parallelSelections(WorkerPool pool, Condition condition,
      Sources sources, Int64List table, Condition owner) {
    final starts = Int32List(chunks.length + 1);
    for (var i = 0; i < chunks.length; i++) {
      starts[i + 1] = starts[i] + ((chunks[i].length + 31) >> 5);
    }
    final out = native.ownedUint32(starts[chunks.length], zeroed: false);
    final address = native.addressOf(out)!;
    pool.runAndWait([
      for (final (from, to) in batches(pool))
        _maskJob(condition, sources, from, to, address, out.length, starts),
    ], keepAlive: [
      table,
      out,
      owner
    ]);
    // each chunk's flags view the shared words instead of copying them
    return [
      for (var i = 0; i < chunks.length; i++)
        Bitset.wrap(chunks[i].length,
            Uint32List.sublistView(out, starts[i], starts[i + 1])),
    ];
  }
}

// copying rows on the workers
//
// The caller counts the rows each chunk keeps, then gives every column
// one native buffer for the whole result, each chunk's rows at their
// place in it. Workers copy rows straight from the source chunks to
// there, allocating nothing, and each new chunk views its part of those
// buffers.

/// How a column is copied: by value width, as flag bits, or as text.
enum _Copy { four, eight, bits, text }

_Copy _copyOf(ColumnKind kind) => switch (storageKind(kind)) {
      ColumnKind.ints || ColumnKind.floats => _Copy.four,
      ColumnKind.longs || ColumnKind.doubles => _Copy.eight,
      ColumnKind.bools => _Copy.bits,
      _ => _Copy.text,
    };

/// Everything a copy job needs, as numbers; sendable.
///
/// [plan] is a native table of per-chunk positions, in parts `chunks + 1`
/// long: each chunk's first output row, first kept-row flag word, first
/// output flag word, then per text column its byte count and first
/// output byte.
final class _CopyPlan {
  final Sources sources;
  final int chunks;
  final int plan;
  final int planLength;
  final int kept;
  final int keptLength;
  final List<_Copy> copies;

  // per column: values or bytes, text offsets, missing-value flags
  final List<int> targets;

  const _CopyPlan(this.sources, this.chunks, this.plan, this.planLength,
      this.kept, this.keptLength, this.copies, this.targets);

  static int size(int chunks, int texts) => (3 + 2 * texts) * (chunks + 1);

  int get rowsAt => 0;
  int get keptAt => chunks + 1;
  int get wordsAt => 2 * (chunks + 1);

  /// Where text column [t]'s byte counts, and its first bytes, start.
  int countsAt(int t) => (3 + 2 * t) * (chunks + 1);
  int bytesAt(int t) => (4 + 2 * t) * (chunks + 1);
}

/// Chunk [i]'s kept rows, decoded from [words] into [rows]; returns [rows],
/// or a bigger list when it was too small.
Int32List _keptRows(
    Int64List plan, _CopyPlan job, Uint32List words, int i, Int32List rows) {
  final count = plan[job.rowsAt + i + 1] - plan[job.rowsAt + i];
  if (rows.length < count) rows = Int32List(count);
  final first = plan[job.keptAt + i];
  final last = plan[job.keptAt + i + 1];
  var j = 0;
  for (var w = first; w < last; w++) {
    var word = words[w];
    final base = (w - first) << 5;
    while (word != 0) {
      final lowest = word & -word;
      rows[j++] = base + lowest.bitLength - 1;
      word ^= lowest;
    }
  }
  return rows;
}

/// Counts the bytes each chunk's kept text takes, per text column.
void Function() _textBytesJob(_CopyPlan job, int from, int to) => () {
      final plan = native.viewInt64(job.plan, job.planLength);
      final words = native.viewUint32(job.kept, job.keptLength);
      final table = job.sources.view();
      final columns = job.copies.length;
      var rows = Int32List(0);
      for (var i = from; i < to; i++) {
        final count = plan[job.rowsAt + i + 1] - plan[job.rowsAt + i];
        if (count == 0) continue;
        rows = _keptRows(plan, job, words, i, rows);
        var t = 0;
        for (var c = 0; c < columns; c++) {
          if (job.copies[c] != _Copy.text) continue;
          final offsets = table[(i * columns + c) * fields + 3];
          plan[job.countsAt(t++) + i] = native.textBytes(offsets, rows, count);
        }
      }
    };

/// Copies the kept rows of chunks [from] to [to] into their places.
void Function() _copyJob(_CopyPlan job, int from, int to) => () {
      final plan = native.viewInt64(job.plan, job.planLength);
      final words = native.viewUint32(job.kept, job.keptLength);
      final table = job.sources.view();
      final columns = job.copies.length;
      final targets = job.targets;
      var rows = Int32List(0);
      for (var i = from; i < to; i++) {
        final count = plan[job.rowsAt + i + 1] - plan[job.rowsAt + i];
        if (count == 0) continue;
        rows = _keptRows(plan, job, words, i, rows);
        final row = plan[job.rowsAt + i];
        final word = plan[job.wordsAt + i];
        var t = 0;
        for (var c = 0; c < columns; c++) {
          final at = (i * columns + c) * fields;
          final data = table[at + 1];
          final target = targets[c * 3];
          switch (job.copies[c]) {
            case _Copy.four:
              native.gather32(data, target + row * 4, rows, count);
            case _Copy.eight:
              native.gather64(data, target + row * 8, rows, count);
            case _Copy.bits:
              native.gatherBits(data, target + word * 4, rows, count);
            case _Copy.text:
              native.gatherText(
                  data,
                  table[at + 3],
                  table[at + 2],
                  rows,
                  count,
                  target + plan[job.bytesAt(t++) + i],
                  targets[c * 3 + 1] + (row + i) * 4);
          }
          final nulls = table[at + 4];
          if (nulls != 0) {
            native.gatherBits(
                nulls, targets[c * 3 + 2] + word * 4, rows, count);
          }
        }
      }
    };

/// A view of [length] values of native [list] from [start], that
/// [native.addressOf] finds, so later pooled work reads it in place.
L slice<L extends TypedData>(L list, int start, int length) {
  final end = start + length;
  final TypedData view = switch (list) {
    Int32List() => Int32List.sublistView(list, start, end),
    Int64List() => Int64List.sublistView(list, start, end),
    Float32List() => Float32List.sublistView(list, start, end),
    Float64List() => Float64List.sublistView(list, start, end),
    Uint32List() => Uint32List.sublistView(list, start, end),
    Uint8List() => Uint8List.sublistView(list, start, end),
    _ => throw StateError('No native slice for ${list.runtimeType}'),
  };
  native.markAddress(
      view, native.addressOf(list)! + start * list.elementSizeInBytes);
  return view as L;
}

extension FrameParallelCopies on DataFrame {
  /// The [live] rows of each chunk as a new table, copied on the pool;
  /// `null` to copy them on one core instead.
  DataFrame? parallelFilter(List<Bitset> live) {
    final pool = activePool;
    if (pool == null) return null;
    final chunks = this.chunks.length;
    final firstRows = Int64List(chunks + 1);
    for (var i = 0; i < chunks; i++) {
      firstRows[i + 1] = firstRows[i] + live[i].count;
    }
    final total = firstRows[chunks];
    // a few surviving rows copy faster here than handing them out
    if (total < parallelRows) return null;
    final columns = schema.columns;
    final found = nativeSources(columns);
    if (found == null) return null;
    final (sources, table) = found;
    final copies = [for (final column in columns) _copyOf(column.kind)];
    final texts = copies.where((copy) => copy == _Copy.text).length;

    // per-chunk positions, and the kept rows' flags, in native memory
    final plan = native.ownedInt64(_CopyPlan.size(chunks, texts));
    final layout =
        _CopyPlan(sources, chunks, 0, 0, 0, 0, copies, const <int>[]);
    for (var i = 0; i < chunks; i++) {
      final count = firstRows[i + 1] - firstRows[i];
      plan[layout.rowsAt + i + 1] = firstRows[i + 1];
      plan[layout.keptAt + i + 1] =
          plan[layout.keptAt + i] + live[i].words.length;
      plan[layout.wordsAt + i + 1] =
          plan[layout.wordsAt + i] + ((count + 31) >> 5);
    }
    final kept =
        native.ownedUint32(plan[layout.keptAt + chunks], zeroed: false);
    for (var i = 0; i < chunks; i++) {
      kept.setAll(plan[layout.keptAt + i], live[i].words);
    }
    final outputWords = plan[layout.wordsAt + chunks];
    final batches = this.batches(pool);
    final targets = List<int>.filled(columns.length * 3, 0);
    final job = _CopyPlan(sources, chunks, native.addressOf(plan)!, plan.length,
        native.addressOf(kept)!, kept.length, copies, targets);

    // text needs its byte counts before it has a place to go
    if (texts > 0) {
      pool.runAndWait([
        for (final (from, to) in batches) _textBytesJob(job, from, to),
      ], keepAlive: [
        table,
        plan,
        kept
      ]);
      for (var t = 0; t < texts; t++) {
        final counts = job.countsAt(t);
        final bytes = job.bytesAt(t);
        for (var i = 0; i < chunks; i++) {
          plan[bytes + i + 1] = plan[bytes + i] + plan[counts + i];
        }
      }
    }

    // one buffer per column for every chunk's rows
    final buffers = <TypedData?>[];
    var text = 0;
    for (var c = 0; c < columns.length; c++) {
      final storage = storageKind(columns[c].kind);
      var anyNulls = false;
      for (var i = 0; i < chunks && !anyNulls; i++) {
        anyNulls = table[(i * columns.length + c) * fields + 4] != 0;
      }
      final TypedData values;
      TypedData? offsets;
      switch (copies[c]) {
        case _Copy.four:
          values = storage == ColumnKind.floats
              ? native.ownedFloat32(total, zeroed: false)
              : native.ownedInt32(total, zeroed: false);
        case _Copy.eight:
          values = storage == ColumnKind.doubles
              ? native.ownedFloat64(total, zeroed: false)
              : native.ownedInt64(total, zeroed: false);
        case _Copy.bits:
          values = native.ownedUint32(outputWords, zeroed: false);
        case _Copy.text:
          values = native.ownedUint8(plan[job.bytesAt(text++) + chunks],
              zeroed: false);
          offsets = native.ownedInt32(total + chunks, zeroed: false);
      }
      final nulls =
          anyNulls ? native.ownedUint32(outputWords, zeroed: false) : null;
      targets[c * 3] = native.addressOf(values)!;
      if (offsets != null) targets[c * 3 + 1] = native.addressOf(offsets)!;
      if (nulls != null) targets[c * 3 + 2] = native.addressOf(nulls)!;
      buffers
        ..add(values)
        ..add(offsets)
        ..add(nulls);
    }
    pool.runAndWait([
      for (final (from, to) in batches) _copyJob(job, from, to),
    ], keepAlive: [
      table,
      plan,
      kept,
      buffers
    ]);

    // each new chunk views its part of the buffers
    final output = <FrameSegment>[];
    for (var i = 0; i < chunks; i++) {
      final row = firstRows[i];
      final count = firstRows[i + 1] - row;
      if (count == 0) continue;
      final word = plan[job.wordsAt + i];
      final words = (count + 31) >> 5;
      final series = <String, Series<Object?>>{};
      var text = 0;
      for (var c = 0; c < columns.length; c++) {
        final column = columns[c];
        final name = column.name;
        // like take: flags only where the source chunk had them
        final missing = table[(i * columns.length + c) * fields + 4] == 0
            ? null
            : Bitset.wrap(
                count, slice(buffers[c * 3 + 2]! as Uint32List, word, words));
        final Series<Object?> stored;
        switch (buffers[c * 3]!) {
          case final Int32List values:
            stored = IntSeries(name, IntTensor.wrap(slice(values, row, count)),
                nulls: missing);
          case final Float32List values:
            stored = FloatSeries(
                name, FloatTensor.wrap(slice(values, row, count)),
                nulls: missing);
          case final Int64List values:
            stored = LongSeries(
                name, LongTensor.wrap(slice(values, row, count)),
                nulls: missing);
          case final Float64List values:
            stored = DoubleSeries(
                name, DoubleTensor.wrap(slice(values, row, count)),
                nulls: missing);
          case final Uint32List values:
            stored = BoolSeries(
                name, Bitset.wrap(count, slice(values, word, words)),
                nulls: missing);
          case final Uint8List values:
            final bytes = job.bytesAt(text++);
            final start = plan[bytes + i];
            stored = StringSeries.fromText(
                name,
                TextSeries.fromBytes(
                    name,
                    slice(values, start, plan[bytes + i + 1] - start),
                    slice(
                        buffers[c * 3 + 1]! as Int32List, row + i, count + 1)),
                nulls: missing);
          default:
            throw StateError('No native form for ${column.kind.label}');
        }
        series[name] = retag(column.kind, stored);
      }
      output.add(FrameSegment(SeriesChunk(series), newSegmentId()));
    }
    return fromSelectedChunks(output);
  }
}
