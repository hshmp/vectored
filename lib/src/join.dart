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
final class _RowTable implements _RowEncoder {
  // the key series of every chunk encoded so far
  final List<List<Series<Object?>>> _chunks = [];

  // per id: where its first row lives, and its hash
  Int32List _firstChunk = Int32List(1024);
  Int32List _firstRow = Int32List(1024);
  Int64List _hashOf = Int64List(1024);

  Int32List _slots = Int32List(1 << 12)..fillRange(0, 1 << 12, -1);
  int _count = 0;

  @override
  int get groupCount => _count;

  @override
  @pragma('vm:unsafe:no-bounds-checks')
  Int32List encodeWith(
      List<Expr<Object?>> keys, _FrameSegment chunk, Bitset? deleted) {
    final series = [for (final key in keys) key._series(chunk)];
    final c = _chunks.length;
    _chunks.add(series);
    final hashes = _rowHashes(series, chunk.length);
    final ids = Int32List(chunk.length);
    for (var row = 0; row < ids.length; row++) {
      if (deleted != null && deleted[row]) {
        ids[row] = -1;
        continue;
      }
      final hash = hashes[row];
      final mask = _slots.length - 1;
      var slot = hash & mask;
      while (true) {
        final id = _slots[slot];
        if (id < 0) {
          ids[row] = _slots[slot] = _add(c, row, hash);
          if (_count * 2 > _slots.length) _grow();
          break;
        }
        // tier two: equal hashes; tier three: equal values
        if (_hashOf[id] == hash && _sameRow(c, row, id)) {
          ids[row] = id;
          break;
        }
        slot = (slot + 1) & mask;
      }
    }
    return ids;
  }

  int _add(int chunk, int row, int hash) {
    if (_count == _hashOf.length) {
      final size = _count * 2;
      _firstChunk = Int32List(size)..setRange(0, _count, _firstChunk);
      _firstRow = Int32List(size)..setRange(0, _count, _firstRow);
      _hashOf = Int64List(size)..setRange(0, _count, _hashOf);
    }
    _firstChunk[_count] = chunk;
    _firstRow[_count] = row;
    _hashOf[_count] = hash;
    return _count++;
  }

  void _grow() {
    final size = _slots.length * 2;
    final mask = size - 1;
    final slots = Int32List(size)..fillRange(0, size, -1);
    for (var id = 0; id < _count; id++) {
      var slot = _hashOf[id] & mask;
      while (slots[slot] >= 0) {
        slot = (slot + 1) & mask;
      }
      slots[slot] = id;
    }
    _slots = slots;
  }

  /// Whether [row] of chunk [c] equals the first row of [id], column by
  /// column, with the same equality as the key encoders: `-0.0` equals
  /// `0.0`, every NaN is equal, and two missing values are equal.
  bool _sameRow(int c, int row, int id) {
    final a = _chunks[c];
    final b = _chunks[_firstChunk[id]];
    final other = _firstRow[id];
    for (var k = 0; k < a.length; k++) {
      final x = a[k];
      final y = b[k];
      final xNull = x.isNull(row);
      final yNull = y.isNull(other);
      if (xNull || yNull) {
        if (xNull != yNull) return false;
        continue;
      }
      final bool same;
      if (x is IntSeries && y is IntSeries) {
        same = x[row] == y[other];
      } else if (x is LongSeries && y is LongSeries) {
        same = x[row] == y[other];
      } else if (x is FloatSeries && y is FloatSeries) {
        same = _KeyCodec.ofDouble(x[row]) == _KeyCodec.ofDouble(y[other]);
      } else if (x is DoubleSeries && y is DoubleSeries) {
        same = _KeyCodec.ofDouble(x[row]) == _KeyCodec.ofDouble(y[other]);
      } else if (x is StringSeries && y is StringSeries) {
        same = _compareBytes(
                x.text.bytes,
                x.text.offsets[row],
                x.text.offsets[row + 1],
                y.text.bytes,
                y.text.offsets[other],
                y.text.offsets[other + 1]) ==
            0;
      } else {
        same = x.valueAt(row) == y.valueAt(other);
      }
      if (!same) return false;
    }
    return true;
  }
}

const int _nullHash = 0x5bd1e9955bd1e995;

/// One 64-bit hash per row over every series, mixed column by column with
/// a typed pass each; missing values mix in a marker of their own.
@pragma('vm:unsafe:no-bounds-checks')
Int64List _rowHashes(List<Series<Object?>> series, int length) {
  final hashes = Int64List(length);
  for (final values in series) {
    if (values is StringSeries) {
      // text hashes every byte, not just the sort-key prefix
      final bytes = values.text.bytes;
      final data =
          bytes.buffer.asByteData(bytes.offsetInBytes, bytes.lengthInBytes);
      final offsets = values.text.offsets;
      for (var row = 0; row < length; row++) {
        hashes[row] = _mixHash(hashes[row],
            _hashText(bytes, data, offsets[row], offsets[row + 1]));
      }
    } else {
      // numbers and flags as order keys: equal values, -0.0 and 0.0, and
      // every NaN share one key
      final keys = _chunkKeys(values);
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

extension on DataFrame {
  void _checkSameColumns(DataFrame other) {
    if (!_schema._sameColumns(other._schema)) {
      throw ArgumentError(
          'Tables must have the same columns: $_schema vs ${other._schema}');
    }
  }

  /// The distinct rows of this table, first of each, kept when [other]
  /// has them too if [shared], or when it lacks them if not.
  DataFrame _comparedRows(DataFrame other, {required bool shared}) {
    _checkSameColumns(other);
    _flushPending();
    other._flushPending();
    final keys = [..._schema];
    final encoder = _rowEncoder(keys);
    final (chunkOf, rowOf) = _firstRowsById(this, keys, encoder);
    final known = encoder.groupCount;
    final found = Bitset(known);
    for (final chunk in other._chunks) {
      final ids = encoder.encodeWith(keys, chunk, other._deleted[chunk.id]);
      for (final id in ids) {
        if (id >= 0 && id < known) found.set(id);
      }
    }
    var kept = 0;
    for (var id = 0; id < known; id++) {
      if (found[id] != shared) continue;
      chunkOf[kept] = chunkOf[id];
      rowOf[kept++] = rowOf[id];
    }
    return _gatherPicked(chunkOf, rowOf, kept);
  }
}

/// Set logic on whole rows, as in Dart's [Set]: rows are equal when every
/// column is, two missing values count as equal, and results keep each
/// distinct row once, in the order it first appears.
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
    final encoder = _rowEncoder(keys);
    final (chunkOf, rowOf) = _firstRowsById(this, keys, encoder);
    return _gatherPicked(chunkOf, rowOf, encoder.groupCount);
  }

  /// The distinct rows of this table and [other] together.
  ///
  /// Both tables must declare the same columns. To keep every row,
  /// duplicates included, use [DataFrame.concat].
  DataFrame union(DataFrame other) {
    _checkSameColumns(other);
    return concat(other).distinct();
  }

  /// The distinct rows of this table that are also in [other].
  DataFrame intersection(DataFrame other) => _comparedRows(other, shared: true);

  /// The distinct rows of this table that are not in [other].
  DataFrame difference(DataFrame other) => _comparedRows(other, shared: false);
}
