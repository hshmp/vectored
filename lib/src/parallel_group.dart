// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';
import 'parallel/native.dart' as native;
import 'parallel/pool.dart';
import 'accurate_sum.dart';
import 'group_by.dart';
import 'expr.dart';
import 'parallel_work.dart';
import 'schema.dart';
import 'data_frame.dart';

// Grouping on a worker pool, for dense whole-number keys.
//
// 1. Each worker takes runs of chunks and folds every row straight into
//    its own slot array, one slot per key value from the lowest key, plus
//    one for the missing key, noting the first row each slot sees. The
//    loops are native kernels, so workers allocate nothing per chunk.
// 2. One job per band of slots merges that band from every run, in run
//    order, so each slot keeps the first row it was seen on.
// 3. The caller sorts the present slots by first row, which puts every
//    group in the order its key first appears, as on one core.
//
// Counts, whole-number sums, min and max merge exactly. Decimal sums
// merge with their dropped rounding error, as every decimal sum does (see
// [DecimalTotal]), so they come out as accurate as on one core.
//
// The pool is only used where it wins: when every run's slot arrays fit
// in about a core's cache. Other keys group on one core.

/// How one aggregation folds a group's rows.
enum _Fold { rows, present, sum, mean, min, max }

/// Arrays per fold, in [_GroupJob.local] and [_GroupJob.merged]: totals
/// or extremes, dropped errors of decimal totals, counts, seen flags.
const int _foldArrays = 4;

/// Bytes a run's slot arrays may take, about one core's cache, so each
/// run's folds stay out of main memory.
const int _slotBytes = 1 << 20;

/// What a group job needs, as numbers; sendable.
final class _GroupJob {
  // the key column, then each source column
  final Sources sources;
  final int rows;
  final int bands;

  // the lowest key, and how many key values the keys span
  final int low;
  final int span;

  // per chunk, in native memory: its first row (one more at the end),
  // then its first deleted-flag word or -1
  final int chunks;
  final int chunkInfo;
  final int deleted;
  final int runs;

  // per run and slot, its first row or -1; per slot, the merged first
  // row; per band of slots, its present slots listed from its first slot,
  // with how many in [bandCounts]
  final int localFirsts;
  final int mergedFirsts;
  final int bandSlots;
  final int bandCounts;

  // per source column: whole numbers or not
  final List<bool> wholeSources;

  // per fold: its source column (0 for none) and its arrays
  final List<_Fold> folds;
  final List<int> sourceOf;
  final List<int> local;
  final List<int> merged;

  const _GroupJob({
    required this.sources,
    required this.rows,
    required this.bands,
    required this.low,
    required this.span,
    required this.chunks,
    required this.chunkInfo,
    required this.deleted,
    required this.runs,
    required this.localFirsts,
    required this.mergedFirsts,
    required this.bandSlots,
    required this.bandCounts,
    required this.wholeSources,
    required this.folds,
    required this.sourceOf,
    required this.local,
    required this.merged,
  });

  /// Each chunk's first row, then each one's first deleted-flag word.
  Int64List chunkView() => native.viewInt64(chunkInfo, 2 * chunks + 1);

  bool wholeFold(int f) => sourceOf[f] == 0 || wholeSources[sourceOf[f] - 1];
}

/// One fold's arrays at [addresses], `rows` long, viewed in a worker.
final class _FoldViews {
  final Int64List wholes;
  final Float64List decimals;
  final Float64List errors;
  final Int64List counts;
  final Uint8List seen;

  _FoldViews(List<int> addresses, int f, int rows)
      : wholes = native.viewInt64(addresses[f * _foldArrays], rows),
        decimals = native.viewFloat64(addresses[f * _foldArrays], rows),
        errors = native.viewFloat64(addresses[f * _foldArrays + 1], rows),
        counts = native.viewInt64(addresses[f * _foldArrays + 2], rows),
        seen = native.viewUint8(addresses[f * _foldArrays + 3], rows);
}

/// Copies every fold of group [at] in [from] to group [target] in [into].
@pragma('vm:prefer-inline')
void _copyGroup(
    List<_FoldViews> from, int at, List<_FoldViews> into, int target) {
  for (var f = 0; f < from.length; f++) {
    final a = from[f];
    final b = into[f];
    b.wholes[target] = a.wholes[at];
    b.errors[target] = a.errors[at];
    b.counts[target] = a.counts[at];
    b.seen[target] = a.seen[at];
  }
}

/// Folds every fold of group [at] in [from], which holds later rows, into
/// group [target] in [into]: counts and whole sums add exactly, decimal
/// sums keep their dropped errors, extremes keep the better.
void _mergeGroup(List<_Fold> folds, List<bool> whole, List<_FoldViews> from,
    int at, List<_FoldViews> into, int target) {
  for (var f = 0; f < folds.length; f++) {
    final a = from[f];
    final b = into[f];
    switch (folds[f]) {
      case _Fold.rows || _Fold.present:
        b.counts[target] += a.counts[at];
      case _Fold.sum || _Fold.mean:
        b.counts[target] += a.counts[at];
        if (whole[f]) {
          b.wholes[target] += a.wholes[at];
        } else {
          final sum = b.decimals[target];
          final value = a.decimals[at];
          final total = sum + value;
          b.errors[target] += a.errors[at] + lostAdding(sum, value, total);
          b.decimals[target] = total;
        }
      case _Fold.min || _Fold.max:
        if (a.seen[at] == 0) continue;
        final smaller = folds[f] == _Fold.min;
        if (b.seen[target] == 0) {
          b.seen[target] = 1;
          b.wholes[target] = a.wholes[at];
        } else if (whole[f]) {
          final value = a.wholes[at];
          final best = b.wholes[target];
          if (smaller ? value < best : value > best) b.wholes[target] = value;
        } else {
          final value = a.decimals[at];
          final best = b.decimals[target];
          if (smaller ? value < best : value > best) {
            b.decimals[target] = value;
          }
        }
    }
  }
}

// dense whole-number keys: one slot per key value, no hashing

/// Groups run [run], chunks [from] to [to], straight into its own slots:
/// one per key value from [_GroupJob.low], and one more for the
/// missing key. Each slot notes the first row it saw, or -1. The loops
/// are native kernels, so the worker allocates nothing per chunk.
void Function() _slotGroupJob(_GroupJob job, int run, int from, int to) => () {
      final table = job.sources.view();
      final info = job.chunkView();
      final columns = job.sources.names.length;
      final span = job.span;
      final slots = span + 1;
      final low = job.low;
      final base = run * slots;
      native.fillInt32(job.localFirsts + base * 4, slots, -1);
      final longKeys = storageKind(job.sources.kinds[0]) == ColumnKind.longs;
      final longest = _longestChunk(table, columns, from, to);
      final places = Int32List(longest);
      final fresh = Int32List(longest);
      final folds = job.folds;
      final local = job.local;
      final storage = [
        for (final kind in job.sources.kinds) storageKind(kind),
      ];
      for (var i = from; i < to; i++) {
        final start = info[i];
        final key = i * columns * fields;
        final length = table[key];
        final deletedFrom = info[job.chunks + 1 + i];
        final seenFirst = native.slotPlaces(
            table[key + 1],
            longKeys,
            length,
            table[key + 4],
            deletedFrom < 0 ? 0 : job.deleted + deletedFrom * 4,
            low,
            span,
            base,
            job.localFirsts,
            start,
            places,
            fresh);
        for (var f = 0; f < folds.length; f++) {
          final at = f * _foldArrays;
          if (seenFirst > 0) {
            native.clearPlaces(fresh, seenFirst, local[at], local[at + 1],
                local[at + 2], local[at + 3]);
          }
          final source = job.sourceOf[f];
          final column = (i * columns + source) * fields;
          final values = source == 0 ? 0 : table[column + 1];
          final nulls = source == 0 ? 0 : table[column + 4];
          final kind = storage[source];
          switch (folds[f]) {
            case _Fold.rows:
              native.slotCount(places, length, 0, local[at + 2]);
            case _Fold.present:
              native.slotCount(places, length, nulls, local[at + 2]);
            case _Fold.sum || _Fold.mean:
              if (job.wholeFold(f)) {
                native.slotSumWhole(places, length, values,
                    kind == ColumnKind.longs, nulls, local[at], local[at + 2]);
              } else {
                native.slotSumDecimal(
                    places,
                    length,
                    values,
                    kind == ColumnKind.floats,
                    nulls,
                    local[at],
                    local[at + 1],
                    local[at + 2]);
              }
            case _Fold.min || _Fold.max:
              final smaller = folds[f] == _Fold.min;
              if (job.wholeFold(f)) {
                native.slotExtremeWhole(
                    places,
                    length,
                    values,
                    kind == ColumnKind.longs,
                    nulls,
                    local[at],
                    local[at + 3],
                    smaller);
              } else {
                native.slotExtremeDecimal(
                    places,
                    length,
                    values,
                    kind == ColumnKind.floats,
                    nulls,
                    local[at],
                    local[at + 3],
                    smaller);
              }
          }
        }
      }
    };

/// Merges band [band], slots [from] to [to], of every run, in run order,
/// so each slot keeps the first row it was seen on, then lists the band's
/// present slots.
void Function() _slotMergeJob(_GroupJob job, int band, int from, int to) => () {
      final slots = job.span + 1;
      final all = job.runs * slots;
      final firsts = native.viewInt32(job.localFirsts, all);
      final merged = native.viewInt32(job.mergedFirsts, slots)
        ..fillRange(from, to, -1);
      final folds = job.folds;
      final local = [
        for (var f = 0; f < folds.length; f++) _FoldViews(job.local, f, all),
      ];
      final into = [
        for (var f = 0; f < folds.length; f++) _FoldViews(job.merged, f, slots),
      ];
      final whole = [for (var f = 0; f < folds.length; f++) job.wholeFold(f)];
      for (var run = 0; run < job.runs; run++) {
        final base = run * slots;
        for (var slot = from; slot < to; slot++) {
          final first = firsts[base + slot];
          if (first < 0) continue;
          if (merged[slot] < 0) {
            merged[slot] = first;
            _copyGroup(local, base + slot, into, slot);
          } else {
            _mergeGroup(folds, whole, local, base + slot, into, slot);
          }
        }
      }
      final listed = native.viewInt32(job.bandSlots, slots);
      var count = 0;
      for (var slot = from; slot < to; slot++) {
        if (merged[slot] >= 0) listed[from + count++] = slot;
      }
      native.viewInt64(job.bandCounts, job.bands)[band] = count;
    };

/// [slots] sorted by their first rows in [firsts], which are distinct row
/// numbers below [rows]: a two-pass radix sort, each pass on half of the
/// bits the row numbers need, so its counts stay small.
Int32List _sortedByFirst(Int32List slots, Int32List firsts, int rows) {
  final count = slots.length;
  final bits = (rows.bitLength + 1) ~/ 2;
  final digits = 1 << bits;
  final mask = digits - 1;
  var from = slots;
  var into = Int32List(count);
  for (var shift = 0; shift < 2 * bits; shift += bits) {
    final starts = Int32List(digits + 1);
    for (var i = 0; i < count; i++) {
      starts[((firsts[from[i]] >> shift) & mask) + 1]++;
    }
    for (var d = 0; d < digits; d++) {
      starts[d + 1] += starts[d];
    }
    for (var i = 0; i < count; i++) {
      final slot = from[i];
      into[starts[(firsts[slot] >> shift) & mask]++] = slot;
    }
    final swap = from;
    from = into;
    into = identical(swap, slots) ? Int32List(count) : swap;
  }
  return from;
}

/// The longest chunk in [from] to [to], for scratch lists.
int _longestChunk(Int64List table, int columns, int from, int to) {
  var longest = 0;
  for (var i = from; i < to; i++) {
    final length = table[i * columns * fields];
    if (length > longest) longest = length;
  }
  return longest;
}

extension FrameParallelGroups on DataFrame {
  /// The key column and each agg's results, one per group in first-seen
  /// order, grouped on the pool; `null` to group on one core instead.
  ///
  /// Covers one plain whole-number column as the key, when its values are
  /// dense enough that every run's slot arrays stay cache-sized, and the
  /// built-in count, sum, mean, min and max of plain numeric columns.
  List<List<Object?>>? parallelGroups(
      List<Expr<Object?>> keys, List<Agg<Object?>> aggs) {
    if (activePool == null || keys.length != 1) return null;
    final key = keys.single;
    if (key is! Column<Object?>) return null;

    // each distinct part folds once, however many aggs share it
    final parts = AggPart.distinct(aggs);
    final folds = <_Fold>[];
    final sourceNames = <String>[];
    final sourceOf = <int>[];
    for (final part in parts) {
      final source = part.source;
      if (source != null &&
          (source is! Column<Object?> || !_numericStorage(source.resultKind))) {
        return null;
      }
      final fold = switch (part.accumulator()) {
        CountAccumulator() => _Fold.rows,
        ValueCountAccumulator() => _Fold.present,
        SumAccumulator(:final mean) => mean ? _Fold.mean : _Fold.sum,
        NumericExtremeAccumulator(:final keepSmaller) =>
          keepSmaller ? _Fold.min : _Fold.max,
        _ => null,
      };
      if (fold == null) return null;
      folds.add(fold);
      if (source == null) {
        sourceOf.add(0);
      } else {
        var index = sourceNames.indexOf(source.name);
        if (index < 0) {
          index = sourceNames.length;
          sourceNames.add(source.name);
        }
        sourceOf.add(index + 1);
      }
    }

    final slotted = _slotGroups(key, folds, sourceNames, sourceOf);
    if (slotted == null) return null;
    final (:order, :firsts, :merged, :job, :low, :span) = slotted;
    final keyValues = List<Object?>.filled(order.length, null);
    for (var g = 0; g < order.length; g++) {
      final slot = order[g];
      if (slot != span) keyValues[g] = low + slot;
    }
    final total = order.length;

    final perPart = <AggPart, List<Object?>>{};
    for (var f = 0; f < folds.length; f++) {
      final whole = job.wholeFold(f);
      final wholes = merged[f * _foldArrays] as Int64List;
      final decimals = Float64List.sublistView(wholes);
      final errors =
          Float64List.sublistView(merged[f * _foldArrays + 1] as Int64List);
      final counts = merged[f * _foldArrays + 2] as Int64List;
      final seen = merged[f * _foldArrays + 3] as Uint8List;
      final List<Object?> out;
      switch (folds[f]) {
        case _Fold.rows || _Fold.present:
          final values = Int64List(total);
          for (var g = 0; g < total; g++) {
            values[g] = counts[order[g]];
          }
          out = values;
        case _Fold.sum when whole:
          final values = Int64List(total);
          for (var g = 0; g < total; g++) {
            values[g] = wholes[order[g]];
          }
          out = values;
        case _Fold.sum:
          final values = Float64List(total);
          for (var g = 0; g < total; g++) {
            final at = order[g];
            values[g] = withError(decimals[at], errors[at]);
          }
          out = values;
        case _Fold.mean:
          out = List<Object?>.filled(total, null);
          for (var g = 0; g < total; g++) {
            final at = order[g];
            final count = counts[at];
            if (count == 0) continue;
            out[g] = whole
                ? wholes[at] / count
                : withError(decimals[at], errors[at]) / count;
          }
        case _Fold.min || _Fold.max:
          out = List<Object?>.filled(total, null);
          for (var g = 0; g < total; g++) {
            final at = order[g];
            if (seen[at] == 0) continue;
            out[g] = whole ? wholes[at] : decimals[at];
          }
      }
      perPart[parts[f]] = out;
    }
    return [
      keyValues,
      for (final agg in aggs) agg.perGroup(perPart, total),
    ];
  }

  /// Groups this table by [key] on the pool with [folds], reading source
  /// columns [sourceNames] as [sourceOf] says; `null` to group on one core
  /// instead. Returns the present slots in first-seen order, each slot's
  /// first stored row in [firsts], the merged fold arrays, the job, and
  /// the slots' key range: slot `s` holds key `low + s`, and slot [span]
  /// the missing key.
  ({
    Int32List order,
    Int32List firsts,
    List<TypedData> merged,
    _GroupJob job,
    int low,
    int span,
  })? _slotGroups(Column<Object?> key, List<_Fold> folds,
      List<String> sourceNames, List<int> sourceOf) {
    final pool = activePool;
    if (pool == null) return null;
    final kind = key.resultKind;
    if (kind != ColumnKind.ints && kind != ColumnKind.longs) return null;

    // the keys' range, from the totals every numeric column keeps; one
    // slot per value must fit a run's share of cache
    final numbers = key as Column<num?>;
    final low = min(numbers);
    final high = max(numbers);
    if (low is! int || high is! int) return null;
    final span = high - low + 1;
    final slots = span + 1;
    final slotBytes = 4 + folds.length * (3 * 8 + 1);
    if (slots * slotBytes > _slotBytes) return null;

    Column<Object?> stored(String name) =>
        schema.columns.firstWhere((column) => column.name == name);
    final columns = [
      stored(key.name),
      for (final name in sourceNames) stored(name),
    ];
    final found = nativeSources(columns);
    if (found == null) return null;
    final (sources, table) = found;
    final chunks = this.chunks.length;
    final rows = storedRows;
    final wholeSources = [
      for (var s = 1; s < columns.length; s++)
        isWhole(storageKind(columns[s].kind)),
    ];
    final scratch = Scratch.of(pool);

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

    // a few runs per worker, so fast cores take more of them, unless the
    // slots outnumber the rows a run reads: merging every run's slots
    // would then cost more than grouping
    final perRun = rows ~/ (pool.size * 4);
    final runs = [
      for (final (from, to) in batches(pool, perWorker: slots > perRun ? 1 : 4))
        if (to > from) (from, to),
    ];
    final bands = pool.size * 2 < slots ? pool.size * 2 : slots;
    final localFirsts = scratch.int32(runs.length * slots);
    final mergedFirsts = scratch.int32(slots);
    final bandSlots = scratch.int32(slots);
    final bandCounts = scratch.int64(bands);
    final local = <TypedData>[];
    final merged = <TypedData>[];
    for (var f = 0; f < folds.length; f++) {
      for (final (arrays, size) in [
        (local, runs.length * slots),
        (merged, slots),
      ]) {
        arrays
          ..add(scratch.int64(size))
          ..add(scratch.int64(size))
          ..add(scratch.int64(size))
          ..add(scratch.uint8(size));
      }
    }
    int address(TypedData list) => native.addressOf(list)!;
    final job = _GroupJob(
      sources: sources,
      rows: rows,
      bands: bands,
      low: low,
      span: span,
      chunks: chunks,
      chunkInfo: address(info),
      deleted: deleted == null ? 0 : address(deleted),
      runs: runs.length,
      localFirsts: address(localFirsts),
      mergedFirsts: address(mergedFirsts),
      bandSlots: address(bandSlots),
      bandCounts: address(bandCounts),
      wholeSources: wholeSources,
      folds: folds,
      sourceOf: sourceOf,
      local: [for (final list in local) address(list)],
      merged: [for (final list in merged) address(list)],
    );
    final held = [scratch, table];

    pool.runAndWait([
      for (var r = 0; r < runs.length; r++)
        _slotGroupJob(job, r, runs[r].$1, runs[r].$2),
    ], keepAlive: held);
    pool.runAndWait([
      for (var b = 0; b < bands; b++)
        _slotMergeJob(job, b, b * slots ~/ bands, (b + 1) * slots ~/ bands),
    ], keepAlive: held);

    // the present slots, sorted by first row, are in first-seen order
    var count = 0;
    for (var b = 0; b < bands; b++) {
      count += bandCounts[b];
    }
    final present = Int32List(count);
    var next = 0;
    for (var b = 0; b < bands; b++) {
      final listed = bandCounts[b];
      present.setRange(next, next + listed, bandSlots, b * slots ~/ bands);
      next += listed;
    }
    final order = _sortedByFirst(present, mergedFirsts, rows);
    return (
      order: order,
      firsts: mergedFirsts,
      merged: merged,
      job: job,
      low: low,
      span: span,
    );
  }

  /// The first live row of every value of [key], in first-seen order, as
  /// each one's chunk and row there, found on the pool; `null` to find
  /// them on one core instead.
  (Int32List, Int32List)? parallelFirstRows(Expr<Object?> key) {
    if (key is! Column<Object?>) return null;
    final slotted = _slotGroups(key, const [], const [], const []);
    if (slotted == null) return null;
    final (:order, :firsts, merged: _, job: _, low: _, span: _) = slotted;
    final chunkOf = Int32List(order.length);
    final rowOf = Int32List(order.length);
    // first rows are stored row numbers, ascending in group order
    var c = 0;
    var start = 0;
    for (var g = 0; g < order.length; g++) {
      final row = firsts[order[g]];
      while (row >= start + chunks[c].length) {
        start += chunks[c++].length;
      }
      chunkOf[g] = c;
      rowOf[g] = row - start;
    }
    return (chunkOf, rowOf);
  }
}

/// Native buffers a pool's grouping reuses from call to call.
///
/// Fresh memory costs the operating system a page fault on the first
/// touch of each page, which outweighed the grouping itself, and nothing
/// in these buffers outlives a call. A pool keeps them, as large as its
/// largest grouping needed, for as long as the pool lives.
final class Scratch {
  final List<Uint8List> _slots = [];
  int _next = 0;

  static final Expando<Scratch> _byPool = Expando('pool scratch');

  /// The pool's buffers, handed out again from the first.
  static Scratch of(WorkerPool pool) =>
      (_byPool[pool] ??= Scratch()).._next = 0;

  /// The pool's buffers, carrying on after those already handed out, for
  /// work that continues what an earlier step started.
  static Scratch continued(WorkerPool pool) => _byPool[pool] ??= Scratch();

  /// The next buffer's address, with room for [bytes].
  int _take(int bytes) {
    final slot = _next++;
    if (slot == _slots.length) {
      _slots.add(native.ownedUint8(bytes, zeroed: false));
    } else if (_slots[slot].length < bytes) {
      _slots[slot] = native.ownedUint8(bytes, zeroed: false);
    }
    return native.addressOf(_slots[slot])!;
  }

  /// [view] of the buffer at [address], findable by [native.addressOf].
  static L marked<L extends TypedData>(L view, int address) {
    native.markAddress(view, address);
    return view;
  }

  Uint8List uint8(int length) {
    final at = _take(length);
    return marked(native.viewUint8(at, length), at);
  }

  Int32List int32(int length) {
    final at = _take(length * 4);
    return marked(native.viewInt32(at, length), at);
  }

  Uint32List uint32(int length) {
    final at = _take(length * 4);
    return marked(native.viewUint32(at, length), at);
  }

  Int64List int64(int length) {
    final at = _take(length * 8);
    return marked(native.viewInt64(at, length), at);
  }
}

/// Whether values of [kind] are stored as plain numbers a group job reads.
bool _numericStorage(ColumnKind kind) => switch (storageKind(kind)) {
      ColumnKind.ints ||
      ColumnKind.longs ||
      ColumnKind.floats ||
      ColumnKind.doubles =>
        true,
      _ => false,
    };
