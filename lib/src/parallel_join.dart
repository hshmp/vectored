// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';
import 'bitset.dart';
import 'double_tensor.dart';
import 'float_tensor.dart';
import 'int_tensor.dart';
import 'long_tensor.dart';
import 'parallel/native.dart' as native;
import 'series.dart';
import 'text_series.dart';
import 'group_by.dart';
import 'join.dart';
import 'expr.dart';
import 'parallel_group.dart';
import 'parallel_work.dart';
import 'schema.dart';
import 'sort.dart';
import 'tracker.dart';
import 'data_frame.dart';

// Building a join's result on a worker pool.
//
// The plan says where every result row comes from: a chunk and row of
// either table, or no row. The caller copies the plan into native memory
// once, with a small table per result column listing where each source
// chunk's arrays live. Workers then fill whole result chunks straight
// from those addresses into one native buffer per column, text in two
// passes, its byte counts and then its bytes, and each result chunk is a
// view of its part of the buffers.

/// How a result column is copied: by value width, as flag bits, or text.
enum _Planned { four, eight, bits, text }

/// One result column, as numbers; sendable.
final class _PlannedColumn {
  final _Planned copy;

  // the plan rows this column reads: a source chunk and row per result row
  final int sources;
  final int rows;

  // per source chunk: its values (or bytes, or flag words), its missing
  // flags or 0, and its text row offsets
  final int dataOf;
  final int nullsOf;
  final int offsetsOf;

  // where the results go: values (or bytes, or flag words), missing flags,
  // text row offsets, and per result chunk its first byte
  final int values;
  final int nulls;
  final int textOffsets;
  final int byteStarts;

  const _PlannedColumn(
      this.copy,
      this.sources,
      this.rows,
      this.dataOf,
      this.nullsOf,
      this.offsetsOf,
      this.values,
      this.nulls,
      this.textOffsets,
      this.byteStarts);
}

/// Everything a gather job needs; sendable.
final class _PlannedGather {
  final List<_PlannedColumn> columns;
  final int total;
  final int chunkSize;
  final int chunks;

  // per column and result chunk: whether any row is missing, then for
  // text columns, how many bytes the chunk takes
  final int anyMissing;
  final int byteCounts;

  const _PlannedGather(this.columns, this.total, this.chunkSize, this.chunks,
      this.anyMissing, this.byteCounts);

  int get words => (chunkSize + 31) >> 5;
}

/// Counts the bytes each text column takes in result chunks [from] to
/// [to].
void Function() _plannedBytesJob(_PlannedGather job, int from, int to) => () {
      final counts =
          native.viewInt64(job.byteCounts, job.columns.length * job.chunks);
      for (var c = 0; c < job.columns.length; c++) {
        final column = job.columns[c];
        if (column.copy != _Planned.text) continue;
        for (var k = from; k < to; k++) {
          final start = k * job.chunkSize;
          final end = start + job.chunkSize < job.total
              ? start + job.chunkSize
              : job.total;
          counts[c * job.chunks + k] = native.plannedTextBytes(
              column.sources, column.rows, start, end, column.offsetsOf);
        }
      }
    };

/// Fills result chunks [from] to [to] of every column.
void Function() _plannedGatherJob(_PlannedGather job, int from, int to) => () {
      final anyMissing =
          native.viewUint8(job.anyMissing, job.columns.length * job.chunks);
      final words = job.words;
      for (var c = 0; c < job.columns.length; c++) {
        final column = job.columns[c];
        final byteStarts = column.copy == _Planned.text
            ? native.viewInt64(column.byteStarts, job.chunks + 1)
            : null;
        for (var k = from; k < to; k++) {
          final start = k * job.chunkSize;
          final end = start + job.chunkSize < job.total
              ? start + job.chunkSize
              : job.total;
          final flags = column.nulls + k * words * 4;
          anyMissing[c * job.chunks + k] = native.plannedBits(column.sources,
                  column.rows, start, end, column.nullsOf, flags, true)
              ? 1
              : 0;
          switch (column.copy) {
            case _Planned.four:
              native.plannedGather32(column.sources, column.rows, start, end,
                  column.dataOf, column.values + start * 4);
            case _Planned.eight:
              native.plannedGather64(column.sources, column.rows, start, end,
                  column.dataOf, column.values + start * 8);
            case _Planned.bits:
              native.plannedBits(column.sources, column.rows, start, end,
                  column.dataOf, column.values + k * words * 4, false);
            case _Planned.text:
              native.plannedGatherText(
                  column.sources,
                  column.rows,
                  start,
                  end,
                  column.dataOf,
                  column.offsetsOf,
                  column.values + byteStarts![k],
                  column.textOffsets + (start + k) * 4);
          }
        }
      }
    };

extension FrameParallelJoins on DataFrame {
  /// The join's result, built on the pool from [plan]; `null` to build it
  /// on one core instead. The arguments are as for `_joined`.
  DataFrame? parallelJoined(
      DataFrame other,
      JoinPlan plan,
      List<Column<Object?>> leftColumns,
      List<(Column<Object?>, Column<Object?>)> rightColumns,
      Map<String, Column<Object?>> merged,
      {Map<Expr<Object?>, ColumnTracking>? tracking}) {
    final pool = activePool;
    final total = plan.length;
    if (pool == null || total < parallelRows) return null;
    final rightKeyOf = {
      for (final MapEntry(:key, :value) in merged.entries) value.name: key
    };

    // each table's columns the result reads, in native memory
    final leftNames = {for (final column in leftColumns) column.name};
    final rightNames = {
      for (final (source, _) in rightColumns) source.name,
      ...rightKeyOf.values,
    };
    final leftSource = [
      for (final column in this.schema)
        if (leftNames.contains(column.name)) column,
    ];
    final rightSource = [
      for (final column in other.schema)
        if (rightNames.contains(column.name)) column,
    ];
    final leftFound = nativeSources(leftSource);
    if (leftFound == null) return null;
    // a gather from this table alone, such as a sort, reads no other
    final rightFound =
        rightSource.isEmpty ? null : other.nativeSources(rightSource);
    if (rightSource.isNotEmpty && rightFound == null) return null;
    final (_, leftTable) = leftFound;
    final rightTable = rightFound?.$2;
    final leftChunks = this.chunks.length;
    final rightChunks = other.chunks.length;

    // the plan, in native memory; a merged key takes this table's row, or
    // else the other's, numbered after this table's chunks
    // the plan was made in this scratch memory, so carry on after it
    final scratch = Scratch.continued(pool);
    Int32List copied(Int32List list) =>
        scratch.int32(total)..setRange(0, total, list);
    Int32List inPlace(Int32List list) =>
        native.addressOf(list) == null ? copied(list) : list;
    final planLeft = inPlace(plan.leftSource);
    final planLeftRow = inPlace(plan.leftRow);
    final planRight = inPlace(plan.rightSource);
    final planRightRow = inPlace(plan.rightRow);
    Int32List? planKey;
    Int32List? planKeyRow;
    if (rightKeyOf.isNotEmpty) {
      planKey = copied(plan.leftSource);
      planKeyRow = copied(plan.leftRow);
      for (var i = 0; i < total; i++) {
        if (planLeft[i] >= 0 || planRight[i] < 0) continue;
        planKey[i] = leftChunks + planRight[i];
        planKeyRow[i] = planRightRow[i];
      }
    }

    final schema = Schema.internal([
      ...leftColumns,
      for (final (_, column) in rightColumns) column,
    ]);
    final chunkSize = this.chunkSize;
    final chunks = (total + chunkSize - 1) ~/ chunkSize;
    final words = (chunkSize + 31) >> 5;
    int address(TypedData list) => native.addressOf(list)!;

    // per result column: where its source chunks' arrays live
    final columns = <_PlannedColumn>[];
    final outputs = <(TypedData, Uint32List, Int32List?, Int64List?)>[];
    for (final column in schema) {
      final rightName = rightKeyOf[column.name];
      final fromRight = !leftNames.contains(column.name);
      // the source tables and the column's place in each
      final parts = <(Int64List, int, int)>[
        if (!fromRight)
          (
            leftTable,
            leftSource.indexWhere((c) => c.name == column.name),
            leftChunks
          ),
        if (fromRight || rightName != null)
          (
            rightTable!,
            rightSource.indexWhere((c) =>
                c.name ==
                (rightName ??
                    rightColumns
                        .firstWhere((entry) => entry.$2.name == column.name)
                        .$1
                        .name)),
            rightChunks
          ),
      ];
      final sourceCount = parts.fold(0, (sum, part) => sum + part.$3);
      final dataOf = scratch.int64(sourceCount);
      final nullsOf = scratch.int64(sourceCount);
      final offsetsOf = scratch.int64(sourceCount);
      var at = 0;
      for (final (table, index, count) in parts) {
        final width = table.length ~/ (count * fields);
        for (var c = 0; c < count; c++) {
          final field = (c * width + index) * fields;
          dataOf[at] = table[field + 1];
          offsetsOf[at] = table[field + 3];
          nullsOf[at++] = table[field + 4];
        }
      }
      final (sources, rows) = rightName != null
          ? (planKey!, planKeyRow!)
          : fromRight
              ? (planRight, planRightRow)
              : (planLeft, planLeftRow);
      final storage = storageKind(column.kind);
      final copy = switch (storage) {
        ColumnKind.ints || ColumnKind.floats => _Planned.four,
        ColumnKind.longs || ColumnKind.doubles => _Planned.eight,
        ColumnKind.bools => _Planned.bits,
        _ => _Planned.text,
      };
      final TypedData values = switch (storage) {
        ColumnKind.ints => native.ownedInt32(total, zeroed: false),
        ColumnKind.floats => native.ownedFloat32(total, zeroed: false),
        ColumnKind.longs => native.ownedInt64(total, zeroed: false),
        ColumnKind.doubles => native.ownedFloat64(total, zeroed: false),
        ColumnKind.bools => native.ownedUint32(chunks * words, zeroed: false),
        // text bytes are sized once their counts are known
        _ => Uint8List(0),
      };
      final nulls = native.ownedUint32(chunks * words, zeroed: false);
      final textOffsets = copy == _Planned.text
          ? native.ownedInt32(total + chunks, zeroed: false)
          : null;
      final byteStarts =
          copy == _Planned.text ? scratch.int64(chunks + 1) : null;
      outputs.add((values, nulls, textOffsets, byteStarts));
      columns.add(_PlannedColumn(
          copy,
          address(sources),
          address(rows),
          address(dataOf),
          address(nullsOf),
          address(offsetsOf),
          copy == _Planned.text ? 0 : address(values),
          address(nulls),
          textOffsets == null ? 0 : address(textOffsets),
          byteStarts == null ? 0 : address(byteStarts)));
    }
    final anyMissing = scratch.uint8(columns.length * chunks);
    final byteCounts = scratch.int64(columns.length * chunks);
    final held = <Object?>[scratch, leftTable, rightTable, outputs];
    final batches = [
      for (var b = 0; b < pool.size * 4; b++)
        (b * chunks ~/ (pool.size * 4), (b + 1) * chunks ~/ (pool.size * 4)),
    ].where((range) => range.$2 > range.$1).toList();

    // text first needs its byte counts, to know where each chunk's go
    var job = _PlannedGather(columns, total, chunkSize, chunks,
        address(anyMissing), address(byteCounts));
    if (columns.any((column) => column.copy == _Planned.text)) {
      pool.runAndWait([
        for (final (from, to) in batches) _plannedBytesJob(job, from, to),
      ], keepAlive: held);
      for (var c = 0; c < columns.length; c++) {
        final starts = outputs[c].$4;
        if (starts == null) continue;
        starts[0] = 0;
        for (var k = 0; k < chunks; k++) {
          starts[k + 1] = starts[k] + byteCounts[c * chunks + k];
        }
        final bytes = native.ownedUint8(starts[chunks], zeroed: false);
        outputs[c] = (bytes, outputs[c].$2, outputs[c].$3, starts);
        final old = columns[c];
        columns[c] = _PlannedColumn(
            old.copy,
            old.sources,
            old.rows,
            old.dataOf,
            old.nullsOf,
            old.offsetsOf,
            address(bytes),
            old.nulls,
            old.textOffsets,
            old.byteStarts);
      }
      job = _PlannedGather(columns, total, chunkSize, chunks,
          address(anyMissing), address(byteCounts));
    }
    pool.runAndWait([
      for (final (from, to) in batches) _plannedGatherJob(job, from, to),
    ], keepAlive: held);

    // each result chunk views its part of the buffers
    final result = <FrameSegment>[];
    final schemaColumns = schema.columns;
    for (var k = 0; k < chunks; k++) {
      final start = k * chunkSize;
      final count =
          (start + chunkSize < total ? start + chunkSize : total) - start;
      final chunkWords = (count + 31) >> 5;
      final series = <String, Series<Object?>>{};
      for (var c = 0; c < schemaColumns.length; c++) {
        final column = schemaColumns[c];
        final name = column.name;
        final (values, nulls, textOffsets, byteStarts) = outputs[c];
        final missing = anyMissing[c * chunks + k] == 0
            ? null
            : Bitset.wrap(count, slice(nulls, k * words, chunkWords));
        final Series<Object?> stored = switch (storageKind(column.kind)) {
          ColumnKind.ints => IntSeries(
              name, IntTensor.wrap(slice(values as Int32List, start, count)),
              nulls: missing),
          ColumnKind.floats => FloatSeries(name,
              FloatTensor.wrap(slice(values as Float32List, start, count)),
              nulls: missing),
          ColumnKind.longs => LongSeries(
              name, LongTensor.wrap(slice(values as Int64List, start, count)),
              nulls: missing),
          ColumnKind.doubles => DoubleSeries(name,
              DoubleTensor.wrap(slice(values as Float64List, start, count)),
              nulls: missing),
          ColumnKind.bools => BoolSeries(
              name,
              Bitset.wrap(
                  count, slice(values as Uint32List, k * words, chunkWords)),
              nulls: missing),
          _ => StringSeries.fromText(
              name,
              TextSeries.fromBytes(
                  name,
                  slice(values as Uint8List, byteStarts![k],
                      byteStarts[k + 1] - byteStarts[k]),
                  slice(textOffsets!, start + k, count + 1)),
              nulls: missing),
        };
        series[name] = retag(column.kind, stored);
      }
      result.add(FrameSegment(SeriesChunk(series), newSegmentId()));
    }
    // the same rows in a new order keep their totals; others count afresh
    final frame = buildFrame(
        schema,
        this.chunkSize,
        result,
        {},
        {
          if (tracking != null)
            for (final MapEntry(:key, :value) in tracking.entries)
              key: value.copy(),
        },
        true)
      ..workers = workers;
    if (tracking == null) {
      for (final column in schema) {
        if (column.kind.isNumeric) frame.trackDefaults(column);
      }
    }
    return frame;
  }

  /// [rows] in [order], gathered on the pool; `null` to gather on one core
  /// instead. The result holds exactly this table's rows, so it keeps
  /// their running totals.
  DataFrame? parallelSorted(RowSet rows, Int32List order) {
    final pool = activePool;
    if (pool == null || order.length < parallelRows) return null;
    if (!aggregateCaching) return null;
    final plan = JoinPlan(order.length, Scratch.of(pool).int32);
    final leftSource = plan.leftSource;
    final leftRow = plan.leftRow;
    final rightSource = plan.rightSource;
    final chunkOf = rows.chunkOf;
    final rowOf = rows.rowOf;
    for (var i = 0; i < order.length; i++) {
      final row = order[i];
      leftSource[i] = chunkOf[row];
      leftRow[i] = rowOf[row];
      rightSource[i] = -1;
    }
    return parallelJoined(this, plan, [...schema], const [], const {},
        tracking: tracking);
  }
}

// planning a join on the pool: workers count each of this table's chunks'
// result rows, the caller turns the counts into starting places, and the
// workers fill their chunks' rows in at those places, in row order

/// What a planning job needs, as numbers; sendable.
final class _PlanJob {
  // this table's key ids, chunk after chunk, and where each chunk's start
  final int ids;
  final int idStarts;
  final int chunks;

  // the other table's matches: per key id where they begin, then each
  // match's chunk and row; ids at or above [known] have none
  final int starts;
  final int matchChunk;
  final int matchRow;
  final int known;
  final bool onlyMatches;

  // per key id, whether this table matched it, or 0 when nobody asks
  final int seen;

  // per chunk, its result rows, then where they start
  final int counts;
  final int outStarts;

  // the plan's arrays, once it has them
  final int leftSource;
  final int leftRow;
  final int rightSource;
  final int rightRow;

  const _PlanJob(
      this.ids,
      this.idStarts,
      this.chunks,
      this.starts,
      this.matchChunk,
      this.matchRow,
      this.known,
      this.onlyMatches,
      this.seen,
      this.counts,
      this.outStarts,
      [this.leftSource = 0,
      this.leftRow = 0,
      this.rightSource = 0,
      this.rightRow = 0]);
}

/// Counts the result rows of chunks [from] to [to].
void Function() _planCountJob(_PlanJob job, int from, int to) => () {
      final idStarts = native.viewInt64(job.idStarts, job.chunks + 1);
      final counts = native.viewInt64(job.counts, job.chunks);
      for (var c = from; c < to; c++) {
        counts[c] = native.planCount(
            job.ids + idStarts[c] * 4,
            idStarts[c + 1] - idStarts[c],
            job.starts,
            job.known,
            job.onlyMatches,
            job.seen);
      }
    };

/// Fills in the result rows of chunks [from] to [to].
void Function() _planFillJob(_PlanJob job, int from, int to) => () {
      final idStarts = native.viewInt64(job.idStarts, job.chunks + 1);
      final outStarts = native.viewInt64(job.outStarts, job.chunks + 1);
      for (var c = from; c < to; c++) {
        native.planFill(
            job.ids + idStarts[c] * 4,
            idStarts[c + 1] - idStarts[c],
            c,
            job.starts,
            job.matchChunk,
            job.matchRow,
            job.known,
            job.onlyMatches,
            outStarts[c],
            job.leftSource,
            job.leftRow,
            job.rightSource,
            job.rightRow);
      }
    };

extension FrameParallelPlans on DataFrame {
  /// The join's plan, made on the pool in its scratch memory; `null` to
  /// plan on one core instead. The arguments are as for `_planMany`.
  JoinPlan? parallelPlan(ChunkIds left, ChunkIds right, Int32List starts,
      Int32List matchChunk, Int32List matchRow, int known, Keep keep) {
    final pool = activePool;
    if (pool == null || storedRows < parallelRows) return null;
    final everyKey = keep == Keep.everyKey;
    // ids looked up on the pool are already in its scratch memory, and
    // planning carries on after them
    final looked = left.native != 0;
    final scratch = looked ? Scratch.continued(pool) : Scratch.of(pool);
    final chunks = left.ids.length;

    // this table's key ids and the other's matches, in native memory
    final idStarts = scratch.int64(chunks + 1)..[0] = 0;
    for (var c = 0; c < chunks; c++) {
      idStarts[c + 1] = idStarts[c] + left.ids[c].length;
    }
    final ids = looked ? null : scratch.int32(idStarts[chunks]);
    if (ids != null) {
      for (var c = 0; c < chunks; c++) {
        ids.setAll(idStarts[c], left.ids[c]);
      }
    }
    final matches = starts[known];
    final nativeStarts = scratch.int32(known + 1)..setAll(0, starts);
    final nativeChunk = scratch.int32(matches)
      ..setRange(0, matches, matchChunk);
    final nativeRow = scratch.int32(matches)..setRange(0, matches, matchRow);
    final seen = everyKey ? scratch.uint8(known) : null;
    seen?.fillRange(0, known, 0);
    final counts = scratch.int64(chunks);
    final outStarts = scratch.int64(chunks + 1);
    int address(TypedData list) => native.addressOf(list)!;
    final counting = _PlanJob(
        ids == null ? left.native : address(ids),
        address(idStarts),
        chunks,
        address(nativeStarts),
        address(nativeChunk),
        address(nativeRow),
        known,
        keep == Keep.onlyMatches,
        seen == null ? 0 : address(seen),
        address(counts),
        address(outStarts));
    final batches = this.batches(pool);
    pool.runAndWait([
      for (final (from, to) in batches) _planCountJob(counting, from, to),
    ], keepAlive: scratch);

    // where each chunk's rows start; every key adds the other table's
    // rows this table never matched, at the end
    outStarts[0] = 0;
    for (var c = 0; c < chunks; c++) {
      outStarts[c + 1] = outStarts[c] + counts[c];
    }
    final ours = outStarts[chunks];
    var theirs = 0;
    if (seen != null) {
      for (final rowIds in right.ids) {
        for (final id in rowIds) {
          if (id == ChunkIds.missing || id >= 0 && seen[id] == 0) theirs++;
        }
      }
    }
    final plan = JoinPlan(ours + theirs, scratch.int32);
    final filling = _PlanJob(
        counting.ids,
        counting.idStarts,
        chunks,
        counting.starts,
        counting.matchChunk,
        counting.matchRow,
        known,
        counting.onlyMatches,
        counting.seen,
        counting.counts,
        counting.outStarts,
        address(plan.leftSource),
        address(plan.leftRow),
        address(plan.rightSource),
        address(plan.rightRow));
    pool.runAndWait([
      for (final (from, to) in batches) _planFillJob(filling, from, to),
    ], keepAlive: scratch);
    if (seen != null) {
      var at = ours;
      for (var c = 0; c < right.ids.length; c++) {
        final rowIds = right.ids[c];
        for (var row = 0; row < rowIds.length; row++) {
          final id = rowIds[row];
          if (id == ChunkIds.deleted || id >= 0 && seen[id] != 0) continue;
          plan.leftSource[at] = -1;
          plan.rightSource[at] = c;
          plan.rightRow[at++] = row;
        }
      }
    }
    return plan;
  }
}

// looking a join's text keys up on the pool: once the other table's keys
// are encoded, the table only answers lookups, so workers can share a
// copy of it in native memory and each look up their own chunks

/// What a lookup job needs, as numbers; sendable.
final class _LookupJob {
  // the key column's field table
  final Sources sources;

  // per chunk: its first stored row (one more at the end), then its first
  // deleted-flag word or -1
  final int chunks;
  final int chunkInfo;
  final int deleted;

  // the encoder's table and key bytes, as native.lookupText reads them
  final int table;
  final int mask;
  final int arena;
  final int arenaLength;

  // every stored row's key id, chunk after chunk
  final int out;

  const _LookupJob(this.sources, this.chunks, this.chunkInfo, this.deleted,
      this.table, this.mask, this.arena, this.arenaLength, this.out);
}

/// Looks up the keys of chunks [from] to [to].
void Function() _lookupJob(_LookupJob job, int from, int to) => () {
      final table = job.sources.view();
      final info = native.viewInt64(job.chunkInfo, 2 * job.chunks + 1);
      for (var i = from; i < to; i++) {
        final key = i * fields;
        final deletedFrom = info[job.chunks + 1 + i];
        native.lookupText(
            table[key + 1],
            table[key + 3],
            table[key],
            table[key + 4],
            deletedFrom < 0 ? 0 : job.deleted + deletedFrom * 4,
            job.table,
            job.mask,
            job.arena,
            job.arenaLength,
            job.out + info[i] * 4);
      }
    };

extension FrameParallelKeys on DataFrame {
  /// This table's key ids through [encoder], which is frozen, looked up on
  /// the pool; `null` to look them up on one core instead. Covers one
  /// plain text column as the key. The ids lie in the pool's scratch
  /// memory, chunk after chunk, so planning carries on after them.
  ChunkIds? parallelLookup(List<Expr<Object?>> keys, GroupEncoder encoder) {
    final pool = activePool;
    if (pool == null || storedRows < parallelRows || keys.length != 1) {
      return null;
    }
    final key = keys.single;
    if (key is! Column<Object?> || key.resultKind != ColumnKind.strings) {
      return null;
    }
    final text = encoder.encoders.single;
    if (text is! TextKeyEncoder || !text.frozen) return null;
    final column =
        schema.columns.firstWhere((column) => column.name == key.name);
    final found = nativeSources([column]);
    if (found == null) return null;
    final (sources, fields) = found;
    final scratch = Scratch.of(pool);
    final chunks = this.chunks.length;

    // where each chunk's rows start, and its deleted flags
    final info = scratch.int64(2 * chunks + 1)..[0] = 0;
    var deletedWords = 0;
    for (var i = 0; i < chunks; i++) {
      final chunk = this.chunks[i];
      info[i + 1] = info[i] + chunk.length;
      final gone = this.deleted[chunk.id];
      info[chunks + 1 + i] = gone == null ? -1 : deletedWords;
      if (gone != null) deletedWords += gone.words.length;
    }
    final deleted = deletedWords == 0 ? null : scratch.uint32(deletedWords);
    if (deleted != null) {
      for (var i = 0; i < chunks; i++) {
        final gone = this.deleted[this.chunks[i].id];
        if (gone != null) deleted.setAll(info[chunks + 1 + i], gone.words);
      }
    }
    final table = scratch.int32(text.slotCount * 4);
    text.writeTable(table);
    final arenaLength = text.arenaLength;
    final arena = scratch.uint8(arenaLength)
      ..setRange(0, arenaLength, text.arena);
    final ids = scratch.int32(info[chunks]);
    int address(TypedData list) => native.addressOf(list)!;
    final job = _LookupJob(
        sources,
        chunks,
        address(info),
        deleted == null ? 0 : address(deleted),
        address(table),
        text.slotCount - 1,
        address(arena),
        arenaLength,
        address(ids));
    pool.runAndWait([
      for (final (from, to) in batches(pool)) _lookupJob(job, from, to),
    ], keepAlive: [
      scratch,
      fields
    ]);
    return ChunkIds([
      for (var i = 0; i < chunks; i++)
        Int32List.sublistView(ids, info[i], info[i + 1]),
    ], address(ids));
  }
}
