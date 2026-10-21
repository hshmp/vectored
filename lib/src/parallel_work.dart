part of 'data_frame.dart';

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
const int _parallelRows = 1 << 16;

/// Where one column of a chunk lives in native memory, so a worker can
/// read it without a copy; plain numbers, so it can be sent.
final class _ColumnView {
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

  const _ColumnView(this.name, this.kind, this.length, this.data,
      {this.byteLength = 0, this.offsets = 0, this.nulls = 0});

  /// This column as an ordinary series over the native memory.
  Series<Object?> toSeries() {
    final words = (length + 31) >> 5;
    final missing = nulls == 0
        ? null
        : Bitset.wrap(length, native.viewUint32(nulls, words));
    final Series<Object?> stored = switch (_storageKind(kind)) {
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
      ColumnKind.strings => StringSeries.fromText(
          name,
          TextSeries.fromBytes(name, native.viewUint8(data, byteLength),
              native.viewInt32(offsets, length + 1)),
          nulls: missing),
      _ => throw StateError('No native form for ${kind.label}'),
    };
    return _retag(kind, stored);
  }
}

/// A chunk as a worker sees it: some of its columns, in native memory.
final class _ChunkView {
  final int length;
  final List<_ColumnView> columns;

  const _ChunkView(this.length, this.columns);

  _FrameSegment toSegment() => _FrameSegment(
      _SeriesChunk(
          {for (final column in columns) column.name: column.toSeries()}),
      -1);
}

/// [series] with its values in native memory, and where they are; the
/// same series when they are there already, or `null` when its kind has
/// no native form.
(Series<Object?>, _ColumnView)? _toNative(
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

  (Series<Object?>, _ColumnView) numbers<L extends TypedData>(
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
      return (series, _ColumnView(name, kind, length, address, nulls: nulls));
    }
    return (
      _retag(kind, wrap(values, missing)),
      _ColumnView(name, kind, length, address, nulls: nulls),
    );
  }

  switch (_untag(series)) {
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
        _ColumnView(name, kind, length, address, nulls: nulls),
      );
    case StringSeries(:final text):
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
        StringSeries.fromText(name, TextSeries.fromBytes(name, bytes, offsets),
            nulls: missing),
        _ColumnView(name, kind, length, bytesAt,
            byteLength: bytes.length, offsets: offsetsAt, nulls: nulls),
      );
    default:
      return null;
  }
}

/// Evaluates [condition] on [chunks] in a worker, writing each chunk's
/// selected rows as flag words into [out], starting at [starts].
void Function() _maskJob(Condition condition, List<_ChunkView> chunks, int out,
        int outLength, List<int> starts) =>
    () {
      final words = native.viewUint32(out, outLength);
      for (var i = 0; i < chunks.length; i++) {
        final selected = condition._evaluate(chunks[i].toSegment());
        words.setAll(starts[i], selected.words);
      }
    };

extension on DataFrame {
  /// The pool to use for this table now, or `null` to stay on one core.
  WorkerPool? get _activePool {
    final pool = _workers;
    if (pool == null || pool.isClosed || !native.nativeAvailable) return null;
    if (_storedRows < _parallelRows || _chunks.length < 2) return null;
    return pool;
  }

  /// Every chunk's [names] columns in native memory, moving them there on
  /// first use; `null` when one of them can't move.
  List<_ChunkView>? _nativeViews(Set<String> names) {
    final columns = [
      for (final column in _schema)
        if (names.contains(column.name)) column,
    ];
    final views = <_ChunkView>[];
    for (final chunk in _chunks) {
      var data = chunk.columns;
      Map<String, Series<Object?>>? moved;
      final chunkColumns = <_ColumnView>[];
      for (final column in columns) {
        final converted = _toNative(data[column.name]!, column.kind);
        if (converted == null) return null;
        final (series, view) = converted;
        if (!identical(series, data[column.name])) {
          (moved ??= {...data})[column.name] = series;
        }
        chunkColumns.add(view);
      }
      // like an edit: this table switches to the native copy
      if (moved != null) chunk.data = _SeriesChunk(moved);
      views.add(_ChunkView(chunk.length, chunkColumns));
    }
    return views;
  }

  /// Runs of whole chunks, a few per worker so uneven chunks even out.
  List<(int, int)> _batches(WorkerPool pool) {
    final count = _chunks.length;
    final parts = count < pool.size * 4 ? count : pool.size * 4;
    return [
      for (var p = 0; p < parts; p++)
        (p * count ~/ parts, (p + 1) * count ~/ parts),
    ];
  }

  /// The rows [condition] selects in each chunk, before deletes; on the
  /// pool when this table has one and it pays.
  List<Bitset> _selections(Condition condition) {
    final pool = _activePool;
    if (pool != null && condition._portable) {
      final views = _nativeViews({for (final c in condition._columns) c.name});
      if (views != null) return _parallelSelections(pool, condition, views);
    }
    return [for (final chunk in _chunks) condition._evaluate(chunk)];
  }

  List<Bitset> _parallelSelections(
      WorkerPool pool, Condition condition, List<_ChunkView> views) {
    final starts = Int32List(_chunks.length + 1);
    for (var i = 0; i < _chunks.length; i++) {
      starts[i + 1] = starts[i] + ((_chunks[i].length + 31) >> 5);
    }
    final out = native.ownedUint32(starts[_chunks.length]);
    final address = native.addressOf(out)!;
    pool.runAndWait([
      for (final (from, to) in _batches(pool))
        _maskJob(condition, views.sublist(from, to), address, out.length,
            starts.sublist(from, to)),
    ]);
    return [
      for (var i = 0; i < _chunks.length; i++)
        Bitset.wrap(
            _chunks[i].length,
            Uint32List.fromList(
                Uint32List.sublistView(out, starts[i], starts[i + 1]))),
    ];
  }
}
