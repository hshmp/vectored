part of 'data_frame.dart';

/// Which rows [DataFrame.join] keeps.
enum Keep {
  /// Every row of this table, with the other table's columns added; they
  /// are missing where a row has no match.
  everyLeftRow,

  /// Only rows whose key is found in both tables.
  onlyMatches,

  /// Every key from both tables: matched rows side by side, plus the rows
  /// of either table that have no match, with the other side missing.
  everyKey,
}

/// Key ids for every stored row of a frame, chunk by chunk.
///
/// Ids at or above zero are keys; [deleted] marks deleted rows, which
/// never appear, and [missing] marks live rows lacking a key, which never
/// match.
final class _ChunkIds {
  static const int deleted = -1;
  static const int missing = -2;

  final List<Int32List> ids;

  /// Where [ids] lie back to back in native memory, or 0.
  final int native;

  _ChunkIds(this.ids, [this.native = 0]);

  factory _ChunkIds.of(
      DataFrame frame, List<Expr<Object?>> keys, _GroupEncoder encoder) {
    return _ChunkIds([
      for (final chunk in frame._chunks)
        () {
          final deletedRows = frame._deleted[chunk.id];
          // each key is read once, for both its ids and its missing rows
          final series = [for (final key in keys) key._series(chunk)];
          final ids = encoder.encodeSeries(series, deletedRows);
          for (final values in series) {
            final nulls = values.nulls;
            if (nulls == null) continue;
            for (final row in nulls.toIndices()) {
              if (ids[row] != deleted) ids[row] = missing;
            }
          }
          return ids;
        }(),
    ]);
  }
}

/// Where each joined row comes from: a chunk and row on each side, with a
/// negative chunk for a side that has no row; a row of a side with no row
/// is never read.
///
/// The arrays may run past [length]. Give [allocate] to place them, such
/// as in a pool's scratch memory, which spares the page faults of fresh
/// memory.
final class _JoinPlan {
  final Int32List leftSource;
  final Int32List leftRow;
  final Int32List rightSource;
  final Int32List rightRow;
  final int length;

  _JoinPlan(int capacity, [Int32List Function(int)? allocate])
      : leftSource = (allocate ?? Int32List.new)(capacity),
        leftRow = (allocate ?? Int32List.new)(capacity),
        rightSource = (allocate ?? Int32List.new)(capacity),
        rightRow = (allocate ?? Int32List.new)(capacity),
        length = capacity;

  _JoinPlan._(this.leftSource, this.leftRow, this.rightSource, this.rightRow,
      this.length);

  /// The first [length] rows of this plan, sharing its arrays.
  _JoinPlan trimmed(int length) =>
      _JoinPlan._(leftSource, leftRow, rightSource, rightRow, length);
}

/// The live rows of one frame, numbered in order, with their key ids.
final class _KeyedRows {
  final _RowSet rows;

  // key id per live row; -1 where any key is missing
  final Int32List ids;

  _KeyedRows(this.rows, this.ids);

  /// Encodes [frame]'s live rows through [encoder], reading keys by [keys].
  factory _KeyedRows.of(
      DataFrame frame, List<Expr<Object?>> keys, _GroupEncoder encoder) {
    final rows = _RowSet.live(frame);
    final ids = Int32List(rows.length);
    var at = 0;
    for (final chunk in rows.chunks) {
      final deleted = frame._deleted[chunk.id];
      // each key is read once, for both its ids and its missing rows
      final series = [for (final key in keys) key._series(chunk)];
      final chunkIds = encoder.encodeSeries(series, deleted);
      Bitset? missing;
      for (final values in series) {
        if (values.nulls case final nulls?) {
          missing = missing == null ? nulls : missing | nulls;
        }
      }
      if (deleted == null && missing == null) {
        ids.setRange(at, at + chunk.length, chunkIds);
        at += chunk.length;
        continue;
      }
      for (var row = 0; row < chunk.length; row++) {
        if (deleted != null && deleted[row]) continue;
        ids[at++] = missing != null && missing[row] ? -1 : chunkIds[row];
      }
    }
    return _KeyedRows(rows, ids);
  }
}

/// Checks that [left] and [right] keys pair up, kind by kind.
void _checkKeyPairs(List<Expr<Object?>> left, List<Expr<Object?>> right) {
  if (left.isEmpty) {
    throw ArgumentError.value(left, 'on', 'Join on at least one key');
  }
  if (left.length != right.length) {
    throw ArgumentError.value(right, 'otherOn',
        'Give one key of the other table for each of ${left.length} keys');
  }
  for (var k = 0; k < left.length; k++) {
    final a = left[k]._kind;
    final b = right[k]._kind;
    // whole numbers of either size compare exactly
    if (a == b || _isWhole(a) && _isWhole(b)) continue;
    final hint = a.isNumeric && b.isNumeric
        ? 'convert one side, for example with .toDouble()'
        : a == ColumnKind.dates || b == ColumnKind.dates
            ? 'use .date to turn date-times into dates'
            : 'join keys of the same kind';
    throw ArgumentError.value('${right[k]}', 'otherOn',
        'Cannot match ${a.label} keys with ${b.label} keys; $hint');
  }
}

extension on DataFrame {
  DataFrame _join(
      DataFrame other,
      List<Expr<Object?>> on,
      List<Expr<Object?>> otherOn,
      Keep keep,
      Map<Column<Object?>, String> rename) {
    // every check runs before any work, so a bad call changes nothing
    for (final key in on) {
      key._validate(_schema);
    }
    for (final key in otherOn) {
      key._validate(other._schema);
    }
    _checkKeyPairs(on, otherOn);
    for (final column in rename.keys) {
      other._schema._indexOf(column);
    }

    // the other table's key columns paired with ours appear once
    final merged = <String, Column<Object?>>{};
    for (var k = 0; k < on.length; k++) {
      final left = on[k];
      final right = otherOn[k];
      if (left is Column<Object?> &&
          right is Column<Object?> &&
          left.kind == right.kind) {
        merged[right.name] = left;
      }
    }
    for (final column in rename.keys) {
      if (merged.containsKey(column.name)) {
        throw ArgumentError.value(column.name, 'rename',
            'Key columns appear once, under this table\'s name');
      }
    }

    final everyKey = keep == Keep.everyKey;
    final leftMayMiss = everyKey;
    final rightMayMiss = keep != Keep.onlyMatches;
    final mergedLeft = {for (final column in merged.values) column.name};
    final names = <String>{};
    final leftColumns = <Column<Object?>>[];
    for (final column in _schema) {
      final key = mergedLeft.contains(column.name);
      final rightKey = key
          ? other._schema[merged.entries
              .firstWhere((entry) => entry.value.name == column.name)
              .key]!
          : null;
      final nullable = column.isNullable ||
          (key ? everyKey && rightKey!.isNullable : leftMayMiss);
      leftColumns.add(Column<Object?>._(column.name, column.kind, nullable));
      names.add(column.name);
    }
    final rightColumns = <(Column<Object?>, Column<Object?>)>[];
    for (final column in other._schema) {
      if (merged.containsKey(column.name)) continue;
      final name = rename[column] ?? column.name;
      if (!names.add(name)) {
        throw ArgumentError.value(
            name,
            'other',
            'Both tables have a column called $name; rename the other '
                'table\'s with rename: {$name: \'other_$name\'}');
      }
      rightColumns.add((
        column,
        Column<Object?>._(name, column.kind, column.isNullable || rightMayMiss),
      ));
    }

    // match every row through one set of key ids: the other table first,
    // so an id below [known] is a key it has
    final encoder = _GroupEncoder(on);
    final right = _ChunkIds.of(other, otherOn, encoder);
    final known = encoder.groupCount;
    // our keys only need looking up: a key the other table lacks can't match
    encoder.freeze();
    final left =
        _parallelLookup(on, encoder) ?? _ChunkIds.of(this, on, encoder);

    // the other table's matches per key id, as (chunk, row), in row order
    final starts = Int32List(known + 1);
    for (final ids in right.ids) {
      for (var row = 0; row < ids.length; row++) {
        final id = ids[row];
        if (id >= 0) starts[id + 1]++;
      }
    }
    for (var id = 0; id < known; id++) {
      starts[id + 1] += starts[id];
    }
    final matchChunk = Int32List(starts[known]);
    final matchRow = Int32List(starts[known]);
    final fill = Int32List.fromList(Int32List.sublistView(starts, 0, known));
    for (var c = 0; c < right.ids.length; c++) {
      final ids = right.ids[c];
      for (var row = 0; row < ids.length; row++) {
        final id = ids[row];
        if (id < 0) continue;
        final at = fill[id]++;
        matchChunk[at] = c;
        matchRow[at] = row;
      }
    }

    // the common case: each key at most once in the other table, so
    // every row has at most one match and one pass builds the plan
    var unique = true;
    for (var id = 0; id < known; id++) {
      if (starts[id + 1] - starts[id] > 1) {
        unique = false;
        break;
      }
    }
    // a pooled table plans on its workers, or else into the pool's warm
    // scratch memory
    final pool = _activePool;
    final pooled =
        _parallelPlan(left, right, starts, matchChunk, matchRow, known, keep);
    // only when the workers didn't plan, so their plan's memory is kept
    final allocate = pool == null || pooled != null
        ? null
        : (left.native != 0 ? _Scratch.continued(pool) : _Scratch.of(pool))
            .int32;
    final plan = pooled ??
        (unique
            ? _planUnique(left, right, starts, matchChunk, matchRow, known,
                keep, length + (everyKey ? other.length : 0), allocate)
            : _planMany(left, right, starts, matchChunk, matchRow, known, keep,
                allocate));

    return _joined(other, plan, leftColumns, rightColumns, merged);
  }

  /// Gathers the planned rows into a new frame, chunk by chunk.
  DataFrame _joined(
      DataFrame other,
      _JoinPlan plan,
      List<Column<Object?>> leftColumns,
      List<(Column<Object?>, Column<Object?>)> rightColumns,
      Map<String, Column<Object?>> merged) {
    if (_parallelJoined(other, plan, leftColumns, rightColumns, merged)
        case final frame?) {
      return frame;
    }
    final rightKeyOf = {
      for (final MapEntry(:key, :value) in merged.entries) value.name: key
    };
    List<Series<Object?>> seriesOf(DataFrame frame, String name) =>
        [for (final chunk in frame._chunks) chunk.columns[name]!];

    // a merged key reads this table's chunks, then the other's
    final gatherers = <String, (_Gatherer, bool)>{};
    for (final column in leftColumns) {
      final rightName = rightKeyOf[column.name];
      gatherers[column.name] = rightName == null
          ? (_Gatherer.of(column, seriesOf(this, column.name)), false)
          : (
              _Gatherer.of(column, [
                ...seriesOf(this, column.name),
                ...seriesOf(other, rightName),
              ]),
              true
            );
    }
    for (final (source, column) in rightColumns) {
      gatherers[column.name] =
          (_Gatherer.of(column, seriesOf(other, source.name)), false);
    }
    final rightSide = {for (final (_, column) in rightColumns) column.name};
    final schema = Schema._([
      ...leftColumns,
      for (final (_, column) in rightColumns) column,
    ]);

    final total = plan.length;
    final leftSource = plan.leftSource;
    final leftRow = plan.leftRow;
    final rightSource = plan.rightSource;
    final rightRow = plan.rightRow;
    // a merged key takes this table's row, or else the other's
    var keySource = leftSource;
    var keyRow = leftRow;
    if (gatherers.values.any((entry) => entry.$2)) {
      keySource =
          Int32List.fromList(Int32List.sublistView(leftSource, 0, total));
      keyRow = Int32List.fromList(Int32List.sublistView(leftRow, 0, total));
      final leftChunks = _chunks.length;
      for (var i = 0; i < total; i++) {
        if (leftSource[i] >= 0 || rightSource[i] < 0) continue;
        keySource[i] = leftChunks + rightSource[i];
        keyRow[i] = rightRow[i];
      }
    }

    final chunks = <_FrameSegment>[];
    for (var start = 0; start < total; start += _chunkSize) {
      final end = start + _chunkSize < total ? start + _chunkSize : total;
      Int32List slice(Int32List list) =>
          Int32List.sublistView(list, start, end);
      chunks.add(_FrameSegment(
        _SeriesChunk({
          for (final column in schema)
            column.name: switch (gatherers[column.name]!) {
              (final gatherer, true) =>
                gatherer.build(slice(keySource), slice(keyRow)),
              (final gatherer, _) when rightSide.contains(column.name) =>
                gatherer.build(slice(rightSource), slice(rightRow)),
              (final gatherer, _) =>
                gatherer.build(slice(leftSource), slice(leftRow)),
            },
        }),
        DataFrame._newSegmentId(),
      ));
    }
    final frame = DataFrame._(schema, _chunkSize, chunks, {}, {}, true)
      .._workers = _workers;
    for (final column in schema) {
      if (column.kind.isNumeric) frame._trackDefaults(column);
    }
    return frame;
  }
}

/// Plans a join where each key appears at most once in the other table:
/// one pass into arrays sized for the largest result, then trimmed.
@pragma('vm:unsafe:no-bounds-checks')
_JoinPlan _planUnique(
    _ChunkIds left,
    _ChunkIds right,
    Int32List starts,
    Int32List matchChunk,
    Int32List matchRow,
    int known,
    Keep keep,
    int capacity,
    Int32List Function(int)? allocate) {
  final onlyMatches = keep == Keep.onlyMatches;
  final everyKey = keep == Keep.everyKey;
  // the match of each key id, or -1
  final matchOf = Int32List(known);
  for (var id = 0; id < known; id++) {
    matchOf[id] = starts[id + 1] > starts[id] ? starts[id] : -1;
  }
  final seen = everyKey ? Bitset(known) : null;
  final plan = _JoinPlan(capacity, allocate);
  final leftSource = plan.leftSource;
  final leftRow = plan.leftRow;
  final rightSource = plan.rightSource;
  final rightRow = plan.rightRow;
  var at = 0;
  for (var c = 0; c < left.ids.length; c++) {
    final ids = left.ids[c];
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id == _ChunkIds.deleted) continue;
      final match = id >= 0 && id < known ? matchOf[id] : -1;
      if (match < 0) {
        if (onlyMatches) continue;
        leftSource[at] = c;
        leftRow[at] = row;
        rightSource[at++] = -1;
        continue;
      }
      seen?.set(id);
      leftSource[at] = c;
      leftRow[at] = row;
      rightSource[at] = matchChunk[match];
      rightRow[at++] = matchRow[match];
    }
  }
  if (seen != null) {
    for (var c = 0; c < right.ids.length; c++) {
      final ids = right.ids[c];
      for (var row = 0; row < ids.length; row++) {
        final id = ids[row];
        if (id == _ChunkIds.deleted || id >= 0 && seen[id]) continue;
        leftSource[at] = -1;
        rightSource[at] = c;
        rightRow[at++] = row;
      }
    }
  }
  return plan.trimmed(at);
}

/// Plans a join where keys may repeat in the other table: count the
/// result first, then fill it.
_JoinPlan _planMany(
    _ChunkIds left,
    _ChunkIds right,
    Int32List starts,
    Int32List matchChunk,
    Int32List matchRow,
    int known,
    Keep keep,
    Int32List Function(int)? allocate) {
  final everyKey = keep == Keep.everyKey;
  // count first, so the plan fills fixed typed arrays
  final onlyMatches = keep == Keep.onlyMatches;
  final seen = everyKey ? Bitset(known) : null;
  var total = 0;
  for (final ids in left.ids) {
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id == _ChunkIds.deleted) continue;
      final matches = id >= 0 && id < known ? starts[id + 1] - starts[id] : 0;
      if (matches > 0) {
        total += matches;
        seen?.set(id);
      } else if (!onlyMatches) {
        total++;
      }
    }
  }
  if (seen != null) {
    for (final ids in right.ids) {
      for (final id in ids) {
        if (id == _ChunkIds.missing || id >= 0 && !seen[id]) total++;
      }
    }
  }

  // where every output row comes from, as (chunk, row) on each side
  final plan = _JoinPlan(total, allocate);
  var at = 0;
  for (var c = 0; c < left.ids.length; c++) {
    final ids = left.ids[c];
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id == _ChunkIds.deleted) continue;
      final start = id >= 0 && id < known ? starts[id] : 0;
      final end = id >= 0 && id < known ? starts[id + 1] : 0;
      if (start == end) {
        if (onlyMatches) continue;
        plan.leftSource[at] = c;
        plan.leftRow[at] = row;
        plan.rightSource[at++] = -1;
        continue;
      }
      for (var match = start; match < end; match++) {
        plan.leftSource[at] = c;
        plan.leftRow[at] = row;
        plan.rightSource[at] = matchChunk[match];
        plan.rightRow[at++] = matchRow[match];
      }
    }
  }
  if (seen != null) {
    for (var c = 0; c < right.ids.length; c++) {
      final ids = right.ids[c];
      for (var row = 0; row < ids.length; row++) {
        final id = ids[row];
        if (id == _ChunkIds.deleted || id >= 0 && seen[id]) continue;
        plan.leftSource[at] = -1;
        plan.rightSource[at] = c;
        plan.rightRow[at++] = row;
      }
    }
  }

  return plan;
}

/// Matching keys against another table, for [DataFrame.filter].
extension Lookups<T> on Expr<T> {
  /// Rows whose value is found among [other]'s values of [otherKey], or of
  /// this same column when [otherKey] is not given. Rows without a value
  /// never match.
  ///
  /// Combine it like any condition; `~` gives the rows that are not found:
  ///
  /// ```dart
  /// orders.filter(customerId.foundIn(customers));      // has a customer
  /// orders.filter(~customerId.foundIn(customers, id)); // has none
  /// ```
  Condition foundIn(DataFrame other, [Expr<Object?>? otherKey]) =>
      _FoundCondition(this, other, otherKey ?? this);
}

final class _FoundCondition extends Condition {
  final Expr<Object?> key;
  final DataFrame other;
  final Expr<Object?> otherKey;

  late _GroupEncoder _encoder;
  late Bitset _present;
  int _known = 0;

  // whole-number keys spanning a small range: one byte per value from
  // [_low], set where the other table has it, in native memory where
  // there is any, so workers can read it too
  Uint8List? _dense;
  int _low = 0;

  _FoundCondition(this.key, this.other, this.otherKey);

  @override
  void _validate(Schema schema) {
    key._validate(schema);
    otherKey._validate(other._schema);
    _checkKeyPairs([key], [otherKey]);
    // read the other table afresh each time, so later edits are seen
    _encoder = _GroupEncoder([key]);
    final rows = _KeyedRows.of(other, [otherKey], _encoder);
    _known = _encoder.groupCount;
    _encoder.freeze();
    _present = Bitset(_known);
    for (final id in rows.ids) {
      if (id >= 0) _present.set(id);
    }
    _dense = null;
    _textTable = null;
    _textKeys = null;
    final kind = key._kind;
    final whole = _encoder._encoders.single;
    if ((kind == ColumnKind.ints || kind == ColumnKind.longs) &&
        whole is _WholeKeyEncoder) {
      _denseFrom(whole.values());
    }
  }

  /// Fills [_dense] from the values of the present ids, when they span at
  /// most a few bytes per value or the direct-lookup limit.
  void _denseFrom(List<Object?> values) {
    var low = 0;
    var high = -1;
    var count = 0;
    for (var id = 0; id < _known; id++) {
      final value = values[id];
      if (value is! int || !_present[id]) continue;
      if (count++ == 0) {
        low = high = value;
      } else if (value < low) {
        low = value;
      } else if (value > high) {
        high = value;
      }
    }
    final span = high - low + 1;
    if (span > _WholeKeyEncoder._directLimit && span > 8 * count) return;
    final size = span < 1 ? 1 : span;
    final dense =
        native.nativeAvailable ? native.ownedUint8(size) : Uint8List(size);
    for (var id = 0; id < _known; id++) {
      final value = values[id];
      if (value is int && _present[id]) dense[value - low] = 1;
    }
    _dense = dense;
    _low = low;
  }

  // text keys: the encoder's table and key bytes in native memory, made
  // when workers first need them
  Int32List? _textTable;
  Uint8List? _textKeys;

  @override
  Condition? get _forWorkers {
    final text = _encoder._encoders.single;
    final column = key;
    if (text is _TextKeyEncoder && column is Column<Object?>) {
      if (!native.nativeAvailable) return null;
      var table = _textTable;
      if (table == null) {
        table =
            _textTable = native.ownedInt32(text.slotCount * 4, zeroed: false);
        text.writeTable(table);
      }
      final arenaLength = text.arenaLength;
      final keys = _textKeys ??= native
          .ownedUint8(arenaLength < 1 ? 1 : arenaLength, zeroed: false)
        ..setRange(0, arenaLength, text.arena);
      return _TextFoundCondition(column, native.addressOf(table)!,
          text.slotCount - 1, native.addressOf(keys)!, text.arenaLength);
    }
    final dense = _dense;
    final address = dense == null ? null : native.addressOf(dense);
    if (dense == null || address == null) return null;
    return _DenseFoundCondition(key, _low, dense.length, address);
  }

  @override
  Iterable<Column<Object?>> get _columns => key._columns;

  // reads the other table, which stays with its own isolate
  @override
  bool get _portable => false;

  @override
  Bitset _evaluate(_FrameSegment chunk) {
    if (_dense case final dense?) {
      return _denseFound(key._series(chunk), dense, _low);
    }
    final ids = _encoder.encode(chunk, null);
    final out = Bitset(chunk.length);
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id >= 0 && id < _known && _present[id]) out.set(row);
    }
    // the shared null id may be present; missing values never match
    if (key._series(chunk).nulls case final nulls?) out.andNot(nulls);
    return out;
  }
}

/// [_FoundCondition] as a worker evaluates it: whole-number keys looked up
/// in [span] bytes at [address], one per value from [low], set where the
/// other table has the value.
final class _DenseFoundCondition extends Condition {
  final Expr<Object?> key;
  final int low;
  final int span;
  final int address;

  const _DenseFoundCondition(this.key, this.low, this.span, this.address);

  @override
  void _validate(Schema schema) {}

  @override
  Iterable<Column<Object?>> get _columns => key._columns;

  @override
  Bitset _evaluate(_FrameSegment chunk) =>
      _denseFound(key._series(chunk), native.viewUint8(address, span), low);
}

/// [_FoundCondition] on a text column as a worker evaluates it: the other
/// table's keys are those of the hash table at [table], [mask] + 1 slots
/// as `native.lookupText` reads them, with key bytes at [arena].
final class _TextFoundCondition extends Condition {
  final Column<Object?> key;
  final int table;
  final int mask;
  final int arena;
  final int arenaLength;

  const _TextFoundCondition(
      this.key, this.table, this.mask, this.arena, this.arenaLength);

  @override
  void _validate(Schema schema) {}

  @override
  Iterable<Column<Object?>> get _columns => [key];

  @override
  Bitset _evaluate(_FrameSegment chunk) {
    final series = key._series(chunk) as StringSeries;
    final text = series.text;
    final out = Bitset(series.length);
    native.foundText(
        native.addressOf(text.bytes)!,
        native.addressOf(text.offsets)!,
        series.length,
        0,
        table,
        mask,
        arena,
        arenaLength,
        out.words);
    if (series.nulls case final nulls?) out.andNot(nulls);
    return out;
  }
}

/// The rows of whole-number [series] whose value is set in [present],
/// one byte per value from [low]; rows without a value never match.
Bitset _denseFound(Series<Object?> series, Uint8List present, int low) {
  final out = Bitset(series.length);
  switch (series) {
    case IntSeries(:final tensor):
      _denseWords(
          tensor.buffer, tensor.offset, series.length, present, low, out.words);
    case LongSeries(:final tensor):
      _denseWords(
          tensor.buffer, tensor.offset, series.length, present, low, out.words);
    default:
      throw StateError('Not a whole-number series');
  }
  if (series.nulls case final nulls?) out.andNot(nulls);
  return out;
}

@pragma('vm:unsafe:no-bounds-checks')
void _denseWords(List<int> values, int offset, int length, Uint8List present,
    int low, Uint32List words) {
  final span = present.length;
  for (var row = 0; row < length; row++) {
    final slot = values[offset + row] - low;
    if (slot >= 0 && slot < span && present[slot] != 0) {
      words[row >> 5] |= 1 << (row & 31);
    }
  }
}

/// Gives every distinct key, or combination of keys, a dense id in
/// first-seen order, shared across every chunk it encodes.
abstract interface class _RowEncoder {
  /// The number of ids handed out so far.
  int get groupCount;

  /// The id of every row of [chunk] read through [keys]; -1 for deleted
  /// rows.
  Int32List encodeWith(
      List<Expr<Object?>> keys, _FrameSegment chunk, Bitset? deleted);
}

/// The encoder for [keys]: one key goes through its typed key encoder,
/// several through one hash of the whole row.
_RowEncoder _rowEncoder(List<Expr<Object?>> keys) =>
    keys.length == 1 ? _GroupEncoder(keys) : _RowTable();

/// Ids for whole rows, found by tiered equality: each row is hashed with
/// one typed pass per column, the hash picks a slot, and only rows whose
/// hashes are equal are compared column by column. Two missing values are
/// equal.
///
/// Slots hold the top half of the hash beside the id, so most probes never
/// leave the slot table. Every id keeps its row's number keys side by side,
/// so comparing reads a few ints; only text compares bytes in place.
final class _RowTable implements _RowEncoder {
  // the key series of every chunk encoded so far, read for text
  final List<List<Series<Object?>>> _chunks = [];

  // set on the first chunk: which key positions are text, and how many
  // carry number keys
  List<int>? _textAt;
  int _width = 0;
  int _nullWords = 1;

  // per id: where its first row lives, its hash, its number keys and which
  // of its keys are missing, one bit each
  Int32List _firstChunk = Int32List(1024);
  Int32List _firstRow = Int32List(1024);
  Int64List _hashOf = Int64List(1024);
  Int64List _idKeys = Int64List(0);
  Int64List _idNulls = Int64List(1024);

  // per slot: the hash's top half and id + 1; 0 when empty
  Int64List _slots = Int64List(1 << 12);
  int _count = 0;

  static const int _top = -0x100000000; // the upper 32 bits

  @override
  int get groupCount => _count;

  @override
  @pragma('vm:unsafe:no-bounds-checks')
  Int32List encodeWith(
      List<Expr<Object?>> keys, _FrameSegment chunk, Bitset? deleted) {
    final series = [for (final key in keys) key._series(chunk)];
    final c = _chunks.length;
    _chunks.add(series);
    final textAt = _textAt ??= [
      for (var k = 0; k < series.length; k++)
        if (_isPacked(series[k])) k,
    ];
    if (c == 0) {
      _width = series.length - textAt.length;
      _idKeys = Int64List(1024 * _width);
      _nullWords = (series.length + 63) >> 6;
      _idNulls = Int64List(1024 * _nullWords);
    }
    final width = _width;
    final words = _nullWords;
    final length = chunk.length;
    final (hashes, numbers, nulls) = _rowParts(series, length);
    final ids = Int32List(length);
    for (var row = 0; row < length; row++) {
      if (deleted != null && deleted[row]) {
        ids[row] = -1;
        continue;
      }
      final hash = hashes[row];
      final tag = hash & _top;
      final mask = _slots.length - 1;
      var slot = hash & mask;
      while (true) {
        final entry = _slots[slot];
        if (entry == 0) {
          final id = _add(c, row, hash, numbers, nulls);
          _slots[slot] = tag | (id + 1);
          ids[row] = id;
          if (_count * 2 > _slots.length) _grow();
          break;
        }
        if (entry & _top == tag) {
          final id = (entry & 0xFFFFFFFF) - 1;
          if (_hashOf[id] == hash &&
              _sameNulls(id, words, nulls, row) &&
              _sameNumbers(id, width, numbers, row) &&
              (textAt.isEmpty || _sameText(c, row, id, textAt))) {
            ids[row] = id;
            break;
          }
        }
        slot = (slot + 1) & mask;
      }
    }
    return ids;
  }

  @pragma('vm:prefer-inline')
  bool _sameNulls(int id, int words, Int64List? nulls, int row) {
    final base = id * words;
    for (var w = 0; w < words; w++) {
      if (_idNulls[base + w] != (nulls == null ? 0 : nulls[row * words + w])) {
        return false;
      }
    }
    return true;
  }

  @pragma('vm:prefer-inline')
  bool _sameNumbers(int id, int width, List<Int64List> numbers, int row) {
    final base = id * width;
    for (var k = 0; k < width; k++) {
      if (_idKeys[base + k] != numbers[k][row]) return false;
    }
    return true;
  }

  int _add(
      int chunk, int row, int hash, List<Int64List> numbers, Int64List? nulls) {
    final width = _width;
    final words = _nullWords;
    if (_count == _hashOf.length) {
      final size = _count * 2;
      _firstChunk = Int32List(size)..setRange(0, _count, _firstChunk);
      _firstRow = Int32List(size)..setRange(0, _count, _firstRow);
      _hashOf = Int64List(size)..setRange(0, _count, _hashOf);
      _idNulls = Int64List(size * words)..setRange(0, _count * words, _idNulls);
      _idKeys = Int64List(size * width)..setRange(0, _count * width, _idKeys);
    }
    _firstChunk[_count] = chunk;
    _firstRow[_count] = row;
    _hashOf[_count] = hash;
    if (nulls != null) {
      _idNulls.setRange(
          _count * words, (_count + 1) * words, nulls, row * words);
    }
    final base = _count * width;
    for (var k = 0; k < width; k++) {
      _idKeys[base + k] = numbers[k][row];
    }
    return _count++;
  }

  void _grow() {
    final size = _slots.length * 2;
    final mask = size - 1;
    final slots = Int64List(size);
    for (var id = 0; id < _count; id++) {
      final hash = _hashOf[id];
      var slot = hash & mask;
      while (slots[slot] != 0) {
        slot = (slot + 1) & mask;
      }
      slots[slot] = (hash & _top) | (id + 1);
    }
    _slots = slots;
  }

  /// Whether the text keys at [textAt] of [row] of chunk [c] equal those of
  /// the first row of [id]. Missing values already matched.
  bool _sameText(int c, int row, int id, List<int> textAt) {
    final a = _chunks[c];
    final b = _chunks[_firstChunk[id]];
    final other = _firstRow[id];
    for (final k in textAt) {
      final x = _packedOf(a[k]);
      final y = _packedOf(b[k]);
      if (_compareBytes(x.bytes, x.offsets[row], x.offsets[row + 1], y.bytes,
              y.offsets[other], y.offsets[other + 1]) !=
          0) {
        return false;
      }
    }
    return true;
  }
}

/// [_rowHashes], plus the number keys of every non-text series, with
/// missing values as 0, and per row one bit per series, set where it is
/// missing, in 64-bit words; `null` when nothing is missing.
///
/// Equal keys and equal bits mean equal values: order keys give `-0.0`
/// and `0.0`, and every NaN, one key.
(Int64List, List<Int64List>, Int64List?) _rowParts(
    List<Series<Object?>> series, int length) {
  final numbers = <Int64List>[];
  Int64List? nullBits;
  final words = (series.length + 63) >> 6;
  for (var k = 0; k < series.length; k++) {
    final values = series[k];
    final nulls = values.nulls;
    if (nulls != null) {
      final bits = nullBits ??= Int64List(length * words);
      final word = k >> 6;
      final bit = 1 << (k & 63);
      for (final row in nulls.toIndices()) {
        bits[row * words + word] |= bit;
      }
    }
    if (_isPacked(values)) continue;
    final keys = _chunkKeys(values);
    if (nulls != null) {
      for (final row in nulls.toIndices()) {
        keys[row] = 0;
      }
    }
    numbers.add(keys);
  }
  return (_rowHashes(series, length, numbers), numbers, nullBits);
}

const int _nullHash = 0x5bd1e9955bd1e995;

/// One 64-bit hash per row over every series, mixed column by column with
/// a typed pass each; missing values mix in a marker of their own.
@pragma('vm:unsafe:no-bounds-checks')
Int64List _rowHashes(List<Series<Object?>> series, int length,
    [List<Int64List>? numbers]) {
  final hashes = Int64List(length);
  var number = 0;
  for (final values in series) {
    if (_isPacked(values)) {
      // text hashes every byte, not just the sort-key prefix
      final packed = _packedOf(values);
      final bytes = packed.bytes;
      final data =
          bytes.buffer.asByteData(bytes.offsetInBytes, bytes.lengthInBytes);
      final offsets = packed.offsets;
      for (var row = 0; row < length; row++) {
        hashes[row] = _mixHash(hashes[row],
            _hashText(bytes, data, offsets[row], offsets[row + 1]));
      }
    } else {
      // numbers and flags as order keys: equal values, -0.0 and 0.0, and
      // every NaN share one key
      final keys = numbers?[number++] ?? _chunkKeys(values);
      for (var row = 0; row < length; row++) {
        hashes[row] = _mixHash(hashes[row], keys[row]);
      }
    }
    final nulls = values.nulls;
    if (nulls != null) {
      for (final row in nulls.toIndices()) {
        hashes[row] = _mixHash(hashes[row], _nullHash);
      }
    }
  }
  for (var row = 0; row < length; row++) {
    var h = hashes[row];
    h ^= h >>> 33;
    h *= 0xff51afd7ed558ccd;
    h ^= h >>> 33;
    hashes[row] = h;
  }
  return hashes;
}

@pragma('vm:prefer-inline')
int _mixHash(int hash, int value) => (hash ^ value) * 0x9e3779b97f4a7c15 + 1;

/// The first live row of every key id of [frame], read through [keys]:
/// per id, in first-seen order, its chunk among [frame]'s chunks and its
/// row there. Rows whose keys are missing share ids like any other value.
///
/// Ids are handed out in row order, so a row is the first of its id
/// exactly when its id is the next one, and a chunk is read only until
/// its new ids are all found.
@pragma('vm:unsafe:no-bounds-checks')
(Int32List, Int32List) _firstRowsById(
    DataFrame frame, List<Expr<Object?>> keys, _RowEncoder encoder) {
  var chunkOf = Int32List(1024);
  var rowOf = Int32List(1024);
  final chunks = frame._chunks;
  for (var c = 0; c < chunks.length; c++) {
    final chunk = chunks[c];
    var next = encoder.groupCount;
    final ids = encoder.encodeWith(keys, chunk, frame._deleted[chunk.id]);
    final last = encoder.groupCount;
    if (last > chunkOf.length) {
      var size = chunkOf.length * 2;
      while (size < last) {
        size *= 2;
      }
      chunkOf = Int32List(size)..setRange(0, next, chunkOf);
      rowOf = Int32List(size)..setRange(0, next, rowOf);
    }
    for (var row = 0; next < last; row++) {
      if (ids[row] != next) continue;
      chunkOf[next] = c;
      rowOf[next++] = row;
    }
  }
  return (chunkOf, rowOf);
}

/// The first live row of every distinct combination of [keys] of [frame],
/// in row order: per row kept, its chunk and its row there, plus how many.
///
/// Rows are split by hash into partitions small enough that each one's
/// table stays in cache, each partition marks its first rows reading in
/// row order, and the marks are read back in row order. Equality is as in
/// [_RowTable].
@pragma('vm:unsafe:no-bounds-checks')
(Int32List, Int32List, int) _distinctRows(
    DataFrame frame, List<Expr<Object?>> keys) {
  final chunks = frame._chunks;
  final starts = Int32List(chunks.length + 1);
  for (var c = 0; c < chunks.length; c++) {
    starts[c + 1] = starts[c] + chunks[c].length;
  }
  final total = starts[chunks.length];
  final words = (keys.length + 63) >> 6;

  // every chunk's row hashes, number keys and missing bits
  final series = [
    for (final chunk in chunks) [for (final key in keys) key._series(chunk)]
  ];
  final textAt = [
    if (chunks.isNotEmpty)
      for (var k = 0; k < keys.length; k++)
        if (_isPacked(series.first[k])) k,
  ];
  final width = keys.length - textAt.length;
  final rowParts = [
    for (var c = 0; c < chunks.length; c++)
      _rowParts(series[c], chunks[c].length)
  ];
  final anyNulls = rowParts.any((part) => part.$3 != null);

  // live rows by partition, in row order within each, with their hash,
  // keys and bits copied alongside, so each partition reads straight
  // through
  final bits = (total >> 14).bitLength;
  final parts = 1 << bits;
  final shift = 64 - bits;
  final bounds = Int32List(parts + 1);
  for (var c = 0; c < chunks.length; c++) {
    final deleted = frame._deleted[chunks[c].id];
    final hashes = rowParts[c].$1;
    for (var row = 0; row < hashes.length; row++) {
      if (deleted != null && deleted[row]) continue;
      bounds[(bits == 0 ? 0 : hashes[row] >>> shift) + 1]++;
    }
  }
  var largest = 0;
  for (var p = 0; p < parts; p++) {
    if (bounds[p + 1] > largest) largest = bounds[p + 1];
    bounds[p + 1] += bounds[p];
  }
  final live = bounds[parts];
  final order = Int32List(live);
  final orderHash = Int64List(live);
  final orderKeys = Int64List(live * width);
  final orderNulls = anyNulls ? Int64List(live * words) : null;
  final fill = Int32List.fromList(bounds);
  for (var c = 0; c < chunks.length; c++) {
    final deleted = frame._deleted[chunks[c].id];
    final (hashes, numbers, nulls) = rowParts[c];
    final start = starts[c];
    for (var row = 0; row < hashes.length; row++) {
      if (deleted != null && deleted[row]) continue;
      final hash = hashes[row];
      final at = fill[bits == 0 ? 0 : hash >>> shift]++;
      order[at] = start + row;
      orderHash[at] = hash;
      for (var k = 0; k < width; k++) {
        orderKeys[at * width + k] = numbers[k][row];
      }
      if (nulls != null) {
        orderNulls!.setRange(at * words, (at + 1) * words, nulls, row * words);
      }
    }
  }

  // one table per partition, sized to it, so it never grows
  var capacity = 16;
  while (capacity < largest * 2) {
    capacity <<= 1;
  }
  const top = -0x100000000; // the upper 32 bits
  final slots = Int64List(capacity);
  final idAt = Int32List(largest); // the first row's place in [order]
  final firsts = Uint8List(total);
  var kept = 0;

  // where global row [g] lives, for text
  (int, int) locate(int g) {
    var low = 0;
    var high = chunks.length - 1;
    while (low < high) {
      final middle = (low + high + 1) >> 1;
      if (starts[middle] <= g) {
        low = middle;
      } else {
        high = middle - 1;
      }
    }
    return (low, g - starts[low]);
  }

  bool sameText(int g, int other) {
    final (c, row) = locate(g);
    final (d, first) = locate(other);
    for (final k in textAt) {
      final x = _packedOf(series[c][k]);
      final y = _packedOf(series[d][k]);
      if (_compareBytes(x.bytes, x.offsets[row], x.offsets[row + 1], y.bytes,
              y.offsets[first], y.offsets[first + 1]) !=
          0) {
        return false;
      }
    }
    return true;
  }

  for (var p = 0; p < parts; p++) {
    final from = bounds[p];
    final to = bounds[p + 1];
    if (from == to) continue;
    var size = 16;
    while (size < (to - from) * 2) {
      size <<= 1;
    }
    final mask = size - 1;
    slots.fillRange(0, size, 0);
    var count = 0;
    for (var i = from; i < to; i++) {
      final hash = orderHash[i];
      final tag = hash & top;
      var slot = hash & mask;
      while (true) {
        final entry = slots[slot];
        if (entry == 0) {
          idAt[count] = i;
          slots[slot] = tag | ++count;
          firsts[order[i]] = 1;
          kept++;
          break;
        }
        if (entry & top == tag) {
          // the first row sits earlier in this partition, close by
          final first = idAt[(entry & 0xFFFFFFFF) - 1];
          var same = orderHash[first] == hash;
          if (same && orderNulls != null) {
            for (var w = 0; w < words; w++) {
              if (orderNulls[first * words + w] != orderNulls[i * words + w]) {
                same = false;
                break;
              }
            }
          }
          if (same) {
            for (var k = 0; k < width; k++) {
              if (orderKeys[first * width + k] != orderKeys[i * width + k]) {
                same = false;
                break;
              }
            }
          }
          if (same && textAt.isNotEmpty) {
            same = sameText(order[i], order[first]);
          }
          if (same) break;
        }
        slot = (slot + 1) & mask;
      }
    }
  }

  final chunkOf = Int32List(kept);
  final rowOf = Int32List(kept);
  var at = 0;
  for (var c = 0; c < chunks.length; c++) {
    final start = starts[c];
    for (var g = start; g < starts[c + 1]; g++) {
      if (firsts[g] == 0) continue;
      chunkOf[at] = c;
      rowOf[at++] = g - start;
    }
  }
  return (chunkOf, rowOf, kept);
}

extension on DataFrame {
  void _checkSameColumns(DataFrame other) {
    if (!_schema._sameColumns(other._schema)) {
      throw ArgumentError(
          'Tables must have the same columns: $_schema vs ${other._schema}');
    }
  }

  /// This table's rows, in order, matched copy for copy against
  /// [other]'s: a row [other] holds `n` times matches the first `n`
  /// copies here. Keeps the matched rows if [shared], the rest if not.
  DataFrame _comparedRows(DataFrame other, {required bool shared}) {
    _checkSameColumns(other);
    _flushPending();
    other._flushPending();
    final keys = [..._schema];
    final encoder = _rowEncoder(keys);
    // every live row's id, chunk by chunk; -1 for deleted rows
    final idsOf = [
      for (final chunk in _chunks)
        encoder.encodeWith(keys, chunk, _deleted[chunk.id]),
    ];
    final known = encoder.groupCount;
    // how many copies of each row [other] has
    final copies = Int32List(known);
    for (final chunk in other._chunks) {
      final ids = encoder.encodeWith(keys, chunk, other._deleted[chunk.id]);
      for (final id in ids) {
        if (id >= 0 && id < known) copies[id]++;
      }
    }
    final chunkOf = Int32List(length);
    final rowOf = Int32List(length);
    var kept = 0;
    for (var c = 0; c < idsOf.length; c++) {
      final ids = idsOf[c];
      for (var row = 0; row < ids.length; row++) {
        final id = ids[row];
        if (id < 0) continue;
        // each copy here uses up one copy there
        final matched = copies[id] > 0;
        if (matched) copies[id]--;
        if (matched != shared) continue;
        chunkOf[kept] = c;
        rowOf[kept++] = row;
      }
    }
    return _gatherPicked(chunkOf, rowOf, kept);
  }
}

/// Set logic on whole rows, counting copies as in a multiset: rows are
/// equal when every column is, two missing values count as equal, and a
/// row this table holds `a` times and the other `b` times is kept
///
/// - `max(a, b)` times by [union],
/// - `min(a, b)` times by [intersection],
/// - `a - min(a, b)` times by [difference],
/// - `max(a, b) - min(a, b)` times by [symmetricDifference],
///
/// while [DataFrame.concat] keeps `a + b`. Nothing is deduplicated unless
/// you ask with [distinct], before or after.
extension SetLogic on DataFrame {
  /// The rows with duplicates removed, keeping the first of each.
  ///
  /// With [on], rows count as duplicates when those columns or
  /// expressions are equal: `distinct(on: [email])` keeps the first row
  /// for each email.
  DataFrame distinct({List<Expr<Object?>>? on}) {
    final keys = on ?? [..._schema];
    if (keys.isEmpty) {
      throw ArgumentError.value(keys, 'on', 'Compare at least one column');
    }
    for (final key in keys) {
      key._validate(_schema);
    }
    _flushPending();
    if (keys.length == 1) {
      if (_parallelFirstRows(keys.single) case (final chunkOf, final rowOf)) {
        return _gatherPicked(chunkOf, rowOf, chunkOf.length);
      }
    }
    if (keys.length > 1) {
      final (chunkOf, rowOf, count) = _distinctRows(this, keys);
      return _gatherPicked(chunkOf, rowOf, count);
    }
    final encoder = _rowEncoder(keys);
    final (chunkOf, rowOf) = _firstRowsById(this, keys, encoder);
    return _gatherPicked(chunkOf, rowOf, encoder.groupCount);
  }

  /// Every row of this table, then the copies of [other]'s rows this
  /// table lacks: a row here twice and there three times is kept three
  /// times. Both tables must declare the same columns.
  DataFrame union(DataFrame other) => concat(other.difference(this));

  /// The rows of this table that [other] also has, as many copies of each
  /// as both have: a row here three times and there twice is kept twice,
  /// its first two copies.
  DataFrame intersection(DataFrame other) => _comparedRows(other, shared: true);

  /// The rows of this table left once [other]'s are taken away, one copy
  /// for each copy [other] has: a row here three times and there twice is
  /// kept once, its last copy. Together with [intersection], every row of
  /// this table.
  DataFrame difference(DataFrame other) => _comparedRows(other, shared: false);

  /// The rows of either table without a match in the other: this table's
  /// [difference] with [other], then [other]'s with this one.
  DataFrame symmetricDifference(DataFrame other) =>
      difference(other).concat(other.difference(this));
}
