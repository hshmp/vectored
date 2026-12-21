// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';
import 'bitset.dart';
import 'text_series.dart';
import 'expr.dart';
import 'schema.dart';
import 'sort.dart';
import 'data_frame.dart';

/// A sorted index over one column or expression, kept up to date as the
/// frame changes.
///
/// Created by [DataFrame.index]. Ordered questions such as the lowest or
/// highest rows, a value range, or the whole column in order are answered
/// from the index without sorting the frame again, and every answer is a
/// zero-copy [DataFrameView].
///
/// ```dart
/// final byPrice = frame.index(price);
/// byPrice.highest(10);        // the 10 most expensive rows
/// byPrice.between(5.0, 20.0); // every row priced 5 to 20, in order
/// ```
///
/// The index works like a log-structured merge tree: a large sorted main run
/// plus a small sorted run for newly added rows, folded together once the
/// small run grows. The newest entries wait unsorted in a short tail, so a
/// query sorts only those and merges them in. Deleted rows are skipped when
/// read and purged in bulk.
/// Rows without a value are not indexed.
final class SortedIndex<T> {
  final DataFrame _frame;

  /// The indexed column or expression.
  final Expr<T> source;

  _Run _main = _Run();
  _Run _fresh = _Run();
  // the newest entries, sorted before a query but for the latest; merged
  // into [_fresh] once longer than [_tailLimit]
  _Run _tail = _Run();
  // how many leading tail entries are in order
  int _tailSorted = 0;
  int _layout = -1;
  int _deletedBaseline = 0;

  // set once a row was edited: entries may then sit out of row order, so
  // ties are put in row order explicitly
  bool _edited = false;

  /// Meant for use inside Vectored; it may change between versions.
  SortedIndex.internal(this._frame, this.source);

  /// Every indexed row in order, smallest first unless [descending].
  DataFrameView ordered({bool descending = false}) {
    _refresh();
    return _view(_walk(_starts, _ends, descending, null));
  }

  /// The [count] rows with the smallest values, smallest first.
  DataFrameView lowest(int count) {
    RangeError.checkNotNegative(count, 'count');
    _refresh();
    return _view(_walk(_starts, _ends, false, count));
  }

  /// The [count] rows with the largest values, largest first.
  DataFrameView highest(int count) {
    RangeError.checkNotNegative(count, 'count');
    _refresh();
    return _view(_walk(_starts, _ends, true, count));
  }

  /// Every row whose value lies from [low] to [high] inclusive, in order.
  ///
  /// Found by binary search, so the cost depends on how many rows match,
  /// not on the size of the frame.
  DataFrameView between(T low, T high) {
    if (low == null || high == null) {
      throw ArgumentError('between needs two values; nulls are not indexed');
    }
    _refresh();
    final lowKey = _probe(low);
    final highKey = _probe(high);
    return _view(_walk(
      [for (final run in _runs) _bound(run, lowKey, false)],
      [for (final run in _runs) _bound(run, highKey, true)],
      false,
      null,
    ));
  }

  /// The sorted runs, oldest first: main, fresh and tail.
  List<_Run> get _runs => [_main, _fresh, _tail];

  List<int> get _starts => const [0, 0, 0];

  List<int> get _ends => [for (final run in _runs) run.length];

  // maintenance

  /// Brings the index up to date with the frame before a query.
  void _refresh() {
    _frame.flushPending();
    if (_layout != _frame.layout) {
      _rebuild();
      return;
    }
    _sortTail();
    final threshold = _main.length >> 3;
    if (_fresh.length + _tail.length > (threshold < 256 ? 256 : threshold)) {
      _settleTail();
      _main = _Run.merge(_main, _fresh, this);
      _fresh = _Run();
    }
    final entries = _main.length + _fresh.length + _tail.length;
    final dead = (_main.dead?.length ?? 0) +
        (_fresh.dead?.length ?? 0) +
        (_tail.dead?.length ?? 0);
    if (dead > 64 && dead * 4 > entries) {
      _main = _main.live();
      _fresh = _fresh.live();
      _tail = _tail.live();
      _tailSorted = _tail.length;
    }
    final deletes = _frame.deletedCounter - _deletedBaseline;
    if (deletes > 64 && deletes * 4 > entries) {
      _main = _main.withoutDeleted(_frame);
      _fresh = _fresh.withoutDeleted(_frame);
      _tail = _tail.withoutDeleted(_frame);
      _tailSorted = _tail.length;
      _deletedBaseline = _frame.deletedCounter;
    }
  }

  /// Longest the tail grows before an edit merges it into the fresh run.
  /// Growing with the fresh run keeps each merge's share of an edit small,
  /// while a short tail keeps sorting it and retiring entries there cheap.
  int get _tailLimit {
    final share = _fresh.length >> 5;
    return share < 256 ? 256 : share;
  }

  /// Puts the tail in order: a few new entries are inserted, more sorted.
  void _sortTail() {
    final tail = _tail;
    if (_tailSorted == tail.length) return;
    if (tail.length - _tailSorted > 8 || tail.dead != null) {
      _tail = tail.sorted(this);
      _tailSorted = _tail.length;
      return;
    }
    for (var at = _tailSorted; at < tail.length; at++) {
      // after every entry ordered before or equal to it
      var low = 0;
      var high = at;
      while (low < high) {
        final middle = (low + high) >> 1;
        if (_compare(tail, middle, tail, at) <= 0) {
          low = middle + 1;
        } else {
          high = middle;
        }
      }
      if (low == at) continue;
      final key = tail.keys[at];
      final segment = tail.segments[at];
      final row = tail.rows[at];
      tail.keys.setRange(low + 1, at + 1, tail.keys, low);
      tail.segments.setRange(low + 1, at + 1, tail.segments, low);
      tail.rows.setRange(low + 1, at + 1, tail.rows, low);
      tail.keys[low] = key;
      tail.segments[low] = segment;
      tail.rows[low] = row;
    }
    _tailSorted = tail.length;
  }

  /// Merges the tail into the fresh run.
  void _settleTail() {
    if (_tail.length == 0) return;
    _sortTail();
    _fresh = _fresh.length == 0 ? _tail : _Run.merge(_fresh, _tail, this);
    _tail = _Run();
    _tailSorted = 0;
  }

  /// Indexes every live row from scratch.
  void _rebuild() {
    _frame.flushPending();
    final run = _Run();
    for (final chunk in _frame.chunks) {
      run.addChunk(chunk, source, _frame.deleted[chunk.id]);
    }
    _edited = false;
    _main = run.sorted(this);
    _fresh = _Run();
    _tail = _Run();
    _tailSorted = 0;
    _layout = _frame.layout;
    _deletedBaseline = _frame.deletedCounter;
  }

  /// Notes that the frame let go of chunks whose rows had all been
  /// deleted: retired entries may still name them, so the index starts
  /// over on its next query.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onChunksDropped() => _layout = -1;

  /// Notes a chunk the frame just added.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onChunkAdded(FrameSegment chunk) {
    if (_layout != _frame.layout) return;
    _tail.addChunk(chunk, source, null);
  }

  // editing

  /// Retires the entry for [row] of [chunk] before its value is edited,
  /// while the old value can still be read.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void beforeEdit(FrameSegment chunk, int row) {
    if (_layout != _frame.layout) return;
    _edited = true;
    final value = source.valueAt(chunk, row);
    if (value == null) return;
    if (_tail.length > _tailLimit) _settleTail();
    final probe = _probe(value);
    if (_retire(_main, probe, chunk.id, row, sorted: true)) return;
    if (_retire(_fresh, probe, chunk.id, row, sorted: true)) return;
    if (_retire(_tail, probe, chunk.id, row, sorted: false)) return;
    // not found where it should be: start over on the next query
    _layout = -1;
  }

  /// Marks the live entry for [row] of segment [segment] in [run] as dead,
  /// keeping its text, so it still orders as it did.
  bool _retire(_Run run, (int, Uint8List?) probe, int segment, int row,
      {required bool sorted}) {
    final start = sorted ? _bound(run, probe, false) : 0;
    final end = sorted ? _bound(run, probe, true) : run.length;
    if (sorted && end - start > 8) {
      // equal values sit in row order: find the row by its position
      final chunk = _frame.chunkPosition(segment);
      var low = start;
      var high = end;
      while (low < high) {
        final middle = (low + high) >> 1;
        final at = _frame.chunkPosition(run.segments[middle]);
        if (at < chunk || (at == chunk && run.rows[middle] < row)) {
          low = middle + 1;
        } else {
          high = middle;
        }
      }
      var stop = low;
      while (stop < end &&
          run.segments[stop] == segment &&
          run.rows[stop] == row) {
        stop++;
      }
      if (_retireFrom(run, probe, segment, row, low, stop)) return true;
    }
    return _retireFrom(run, probe, segment, row, start, end);
  }

  /// Retires the first live entry for [row] of [segment] in
  /// `[start, end)` of [run].
  bool _retireFrom(_Run run, (int, Uint8List?) probe, int segment, int row,
      int start, int end) {
    for (var i = start; i < end; i++) {
      if (run.segments[i] != segment || run.rows[i] != row) continue;
      if (run.dead?.contains(i) ?? false) continue;
      (run.dead ??= {}).add(i);
      if (probe.$2 case final bytes?) (run.deadText ??= {})[i] = bytes;
      return true;
    }
    return false;
  }

  /// Adds the entry for [row] of [chunk] after its value was edited.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void afterEdit(FrameSegment chunk, int row) {
    if (_layout != _frame.layout) return;
    final value = source.valueAt(chunk, row);
    if (value == null) return;
    final tail = _tail.._reserve(_tail.length + 1);
    tail.keys[tail.length] = _probe(value).$1;
    tail.segments[tail.length] = chunk.id;
    tail.rows[tail.length] = row;
    tail.length++;
  }

  // ordering

  /// Orders entry [i] of run [a] against entry [j] of run [b]: by value,
  /// then, for equal values, by row order.
  int _compare(_Run a, int i, _Run b, int j) {
    final order = _compareValue(a, i, b, j);
    if (order != 0 || !_edited) return order;
    return _comparePosition(a, i, b, j);
  }

  /// Orders two entries by value alone.
  int _compareValue(_Run a, int i, _Run b, int j) {
    final keyA = a.keys[i];
    final keyB = b.keys[j];
    if (keyA != keyB) return keyA < keyB ? -1 : 1;
    if (!source.resultKind.isPacked) return 0;
    final (bytesA, startA, endA) = _text(a, i);
    final (bytesB, startB, endB) = _text(b, j);
    return compareBytes(bytesA, startA, endA, bytesB, startB, endB);
  }

  /// Orders two entries by where their rows sit in the frame.
  int _comparePosition(_Run a, int i, _Run b, int j) {
    final chunkA = _frame.chunkPosition(a.segments[i]);
    final chunkB = _frame.chunkPosition(b.segments[j]);
    if (chunkA != chunkB) return chunkA < chunkB ? -1 : 1;
    return a.rows[i].compareTo(b.rows[j]);
  }

  /// The bytes of entry [i]'s text: its array, start and end. A retired
  /// entry reads the text it had, not its row's current text.
  (Uint8List, int, int) _text(_Run run, int i) {
    if (run.deadText?[i] case final old?) return (old, 0, old.length);
    final segment = _frame.segment(run.segments[i]);
    final text = packedOf(source.series(segment));
    final row = run.rows[i];
    return (text.bytes, text.offsets[row], text.offsets[row + 1]);
  }

  /// A query value as a key, plus its bytes for text tie-breaks.
  (int, Uint8List?) _probe(Object value) {
    final key = KeyCodec.of(source.resultKind, value);
    return (
      key,
      switch (source.resultKind) {
        ColumnKind.strings => utf8.encode(value as String),
        ColumnKind.bytes => Uint8List.fromList(value as Uint8List),
        _ => null,
      },
    );
  }

  /// Returns the first entry of [run] above (when [after]) or at least
  /// [probe].
  int _bound(_Run run, (int, Uint8List?) probe, bool after) {
    final (key, bytes) = probe;
    var low = 0;
    var high = run.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      var order =
          run.keys[middle] < key ? -1 : (run.keys[middle] > key ? 1 : 0);
      if (order == 0 && bytes != null) {
        final (text, start, end) = _text(run, middle);
        order = compareBytes(text, start, end, bytes, 0, bytes.length);
      }
      if (order < 0 || (after && order == 0)) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  /// Merges entries `[starts[r], ends[r])` of each run `r` of [_runs] in
  /// order, skipping deleted rows.
  ///
  /// Rows with equal values always come out in the order they were added,
  /// in both directions, matching [DataFrame.sort].
  List<RowPointer> _walk(
      List<int> starts, List<int> ends, bool descending, int? limit) {
    final runs = _runs;
    final out = <RowPointer>[];
    bool full() => limit != null && out.length >= limit;

    void emit(_Run run, int at) {
      if (run.dead?.contains(at) ?? false) return;
      final segmentId = run.segments[at];
      final row = run.rows[at];
      final deleted = _frame.deleted[segmentId];
      if (deleted != null && deleted[row]) return;
      out.add(RowPointer(_frame.segment(segmentId), row));
    }

    // emits `[from[r], to[r])` of every run in ascending order; older runs
    // go first on a tie
    void ascending(List<int> from, List<int> to) {
      while (!full()) {
        var best = -1;
        for (var r = 0; r < runs.length; r++) {
          if (from[r] >= to[r]) continue;
          if (best < 0 ||
              _compare(runs[r], from[r], runs[best], from[best]) < 0) {
            best = r;
          }
        }
        if (best < 0) return;
        emit(runs[best], from[best]++);
      }
    }

    if (!descending) {
      ascending([...starts], ends);
      return out;
    }

    // largest first, one block of equal values at a time; each block is
    // replayed forwards so ties keep their insertion order
    final at = [for (final end in ends) end - 1];
    while (!full()) {
      var best = -1;
      for (var r = 0; r < runs.length; r++) {
        if (at[r] < starts[r]) continue;
        if (best < 0 || _compare(runs[r], at[r], runs[best], at[best]) > 0) {
          best = r;
        }
      }
      if (best < 0) break;
      final run = runs[best];
      final top = at[best];
      final blocks = [...at];
      for (var r = 0; r < runs.length; r++) {
        while (blocks[r] >= starts[r] &&
            _compareValue(runs[r], blocks[r], run, top) == 0) {
          blocks[r]--;
        }
      }
      ascending([for (final block in blocks) block + 1],
          [for (final end in at) end + 1]);
      at.setAll(0, blocks);
    }
    return out;
  }

  DataFrameView _view(List<RowPointer> rows) =>
      buildView(_frame, _frame.schema, rows);
}

/// Index entries in parallel arrays: sort key, segment id and row.
final class _Run {
  Int64List keys;
  Int32List segments;
  Int32List rows;
  int length;

  // positions of entries retired by edits, and the text they had
  Set<int>? dead;
  Map<int, Uint8List>? deadText;

  _Run()
      : keys = Int64List(0),
        segments = Int32List(0),
        rows = Int32List(0),
        length = 0;

  _Run._(this.keys, this.segments, this.rows, this.length);

  /// Appends the live, non-null rows of [chunk].
  void addChunk(FrameSegment chunk, Expr<Object?> source, Bitset? deleted) {
    final series = source.series(chunk);
    final nulls = series.nulls;
    final chunkKeys = chunkKeysOf(series);
    _reserve(length + chunk.length);
    for (var row = 0; row < chunk.length; row++) {
      if (deleted != null && deleted[row]) continue;
      if (nulls != null && nulls[row]) continue;
      keys[length] = chunkKeys[row];
      segments[length] = chunk.id;
      rows[length] = row;
      length++;
    }
  }

  void _reserve(int size) {
    if (keys.length >= size) return;
    var capacity = keys.isEmpty ? 64 : keys.length;
    while (capacity < size) {
      capacity *= 2;
    }
    keys = Int64List(capacity)..setRange(0, length, keys);
    segments = Int32List(capacity)..setRange(0, length, segments);
    rows = Int32List(capacity)..setRange(0, length, rows);
  }

  /// These entries without retired ones; this run when there are none.
  _Run live() {
    final dead = this.dead;
    if (dead == null) return this;
    final out = _Run().._reserve(length - dead.length);
    for (var i = 0; i < length; i++) {
      if (dead.contains(i)) continue;
      out.keys[out.length] = keys[i];
      out.segments[out.length] = segments[i];
      out.rows[out.length] = rows[i];
      out.length++;
    }
    return out;
  }

  /// Returns these entries in index order.
  _Run sorted(SortedIndex<Object?> index) {
    if (dead != null) return live().sorted(index);
    final out = _sortedByValue(index);
    if (index._edited) out._tiesInRowOrder(index);
    return out;
  }

  /// Puts each run of equal values in row order, since an edit adds its
  /// entry behind rows that may come after it.
  void _tiesInRowOrder(SortedIndex<Object?> index) {
    var start = 0;
    while (start < length) {
      var end = start + 1;
      while (end < length && index._compareValue(this, start, this, end) == 0) {
        end++;
      }
      if (end - start > 1) {
        final order = [for (var i = start; i < end; i++) i]
          ..sort((a, b) => index._comparePosition(this, a, this, b));
        final tieKeys = [for (final i in order) keys[i]];
        final tieSegments = [for (final i in order) segments[i]];
        final tieRows = [for (final i in order) rows[i]];
        for (var i = start; i < end; i++) {
          keys[i] = tieKeys[i - start];
          segments[i] = tieSegments[i - start];
          rows[i] = tieRows[i - start];
        }
      }
      start = end;
    }
  }

  _Run _sortedByValue(SortedIndex<Object?> index) {
    final identity = Int32List(length);
    for (var i = 0; i < length; i++) {
      identity[i] = i;
    }
    final view = Int64List.sublistView(keys, 0, length);
    if (!index.source.resultKind.isPacked) {
      return _permuted(radixSort(identity, view));
    }

    // text: resolve each entry's chunk once, then radix-sort byte slices
    final texts = <TextSeries>[];
    final textIndex = <int, int>{};
    final textOf = Int32List(length);
    for (var i = 0; i < length; i++) {
      textOf[i] = textIndex.putIfAbsent(segments[i], () {
        final segment = index._frame.segment(segments[i]);
        texts.add(packedOf(index.source.series(segment)));
        return texts.length - 1;
      });
    }
    final refiner = TextRefiner(
        texts, textOf, Int32List.sublistView(rows, 0, length),
        descending: false);
    return _permuted(refiner.sort(identity, view, null));
  }

  _Run _permuted(Int32List order) {
    final out = _Run._(Int64List(order.length), Int32List(order.length),
        Int32List(order.length), order.length);
    for (var i = 0; i < order.length; i++) {
      final from = order[i];
      out.keys[i] = keys[from];
      out.segments[i] = segments[from];
      out.rows[i] = rows[from];
    }
    return out;
  }

  /// Merges two sorted runs into one.
  static _Run merge(_Run left, _Run right, SortedIndex<Object?> index) {
    final a = left.live();
    final b = right.live();
    final out = _Run._(
        Int64List(a.length + b.length),
        Int32List(a.length + b.length),
        Int32List(a.length + b.length),
        a.length + b.length);
    final outKeys = out.keys;
    final outSegments = out.segments;
    final outRows = out.rows;
    final aKeys = a.keys;
    final bKeys = b.keys;
    var i = 0;
    var j = 0;
    var at = 0;
    while (i < a.length && j < b.length) {
      final keyA = aKeys[i];
      final keyB = bKeys[j];
      // keys settle most entries; equal keys need the full comparison
      if (keyA < keyB || (keyA == keyB && index._compare(a, i, b, j) <= 0)) {
        outKeys[at] = keyA;
        outSegments[at] = a.segments[i];
        outRows[at++] = a.rows[i++];
      } else {
        outKeys[at] = keyB;
        outSegments[at] = b.segments[j];
        outRows[at++] = b.rows[j++];
      }
    }
    for (final (run, from) in [(a, i), (b, j)]) {
      final rest = run.length - from;
      outKeys.setRange(at, at + rest, run.keys, from);
      outSegments.setRange(at, at + rest, run.segments, from);
      outRows.setRange(at, at + rest, run.rows, from);
      at += rest;
    }
    return out;
  }

  /// Returns these entries without rows the [frame] has deleted.
  _Run withoutDeleted(DataFrame frame) {
    final out = _Run().._reserve(length);
    for (var i = 0; i < length; i++) {
      if (dead?.contains(i) ?? false) continue;
      final deleted = frame.deleted[segments[i]];
      if (deleted != null && deleted[rows[i]]) continue;
      out.keys[out.length] = keys[i];
      out.segments[out.length] = segments[i];
      out.rows[out.length] = rows[i];
      out.length++;
    }
    return out;
  }
}
