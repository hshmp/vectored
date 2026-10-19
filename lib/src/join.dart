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

    // match every row through one set of key ids
    final encoder = _GroupEncoder(on);
    final right = _KeyedRows.of(other, otherOn, encoder);
    final known = encoder.groupCount;
    final left = _KeyedRows.of(this, on, encoder);

    // the other table's rows per key id, in row order
    final starts = Int32List(known + 1);
    for (final id in right.ids) {
      if (id >= 0) starts[id + 1]++;
    }
    for (var id = 0; id < known; id++) {
      starts[id + 1] += starts[id];
    }
    final members = Int32List(starts[known]);
    final fill = Int32List.fromList(starts.sublist(0, known));
    for (var row = 0; row < right.ids.length; row++) {
      final id = right.ids[row];
      if (id >= 0) members[fill[id]++] = row;
    }

    // count first, so the row plan fills fixed typed arrays
    final leftIds = left.ids;
    final onlyMatches = keep == Keep.onlyMatches;
    final seen = everyKey ? Bitset(known) : null;
    var total = 0;
    for (var row = 0; row < leftIds.length; row++) {
      final id = leftIds[row];
      final matches = id >= 0 && id < known ? starts[id + 1] - starts[id] : 0;
      if (matches > 0) {
        total += matches;
        seen?.set(id);
      } else if (!onlyMatches) {
        total++;
      }
    }
    var unmatched = 0;
    if (seen != null) {
      for (final id in right.ids) {
        if (id < 0 || !seen[id]) unmatched++;
      }
    }

    final leftRows = Int32List(total + unmatched);
    final rightRows = Int32List(total + unmatched);
    var at = 0;
    for (var row = 0; row < leftIds.length; row++) {
      final id = leftIds[row];
      final start = id >= 0 && id < known ? starts[id] : 0;
      final end = id >= 0 && id < known ? starts[id + 1] : 0;
      if (start == end) {
        if (onlyMatches) continue;
        leftRows[at] = row;
        rightRows[at++] = -1;
        continue;
      }
      for (var match = start; match < end; match++) {
        leftRows[at] = row;
        rightRows[at++] = members[match];
      }
    }
    if (seen != null) {
      for (var row = 0; row < right.ids.length; row++) {
        final id = right.ids[row];
        if (id >= 0 && seen[id]) continue;
        leftRows[at] = -1;
        rightRows[at++] = row;
      }
    }

    return _joined(other, left.rows, right.rows, leftRows, rightRows,
        leftColumns, rightColumns, merged);
  }

  /// Gathers the planned rows into a new frame, chunk by chunk.
  DataFrame _joined(
      DataFrame other,
      _RowSet left,
      _RowSet right,
      Int32List leftRows,
      Int32List rightRows,
      List<Column<Object?>> leftColumns,
      List<(Column<Object?>, Column<Object?>)> rightColumns,
      Map<String, Column<Object?>> merged) {
    final rightKeyOf = {
      for (final MapEntry(:key, :value) in merged.entries) value.name: key
    };
    List<Series<Object?>> seriesOf(_RowSet rows, String name) =>
        [for (final chunk in rows.chunks) chunk.columns[name]!];

    // a merged key reads this table's chunks, then the other's
    final gatherers = <String, (_Gatherer, bool)>{};
    for (final column in leftColumns) {
      final rightName = rightKeyOf[column.name];
      gatherers[column.name] = rightName == null
          ? (_Gatherer.of(column, seriesOf(left, column.name)), false)
          : (
              _Gatherer.of(column, [
                ...seriesOf(left, column.name),
                ...seriesOf(right, rightName),
              ]),
              true
            );
    }
    for (final (source, column) in rightColumns) {
      gatherers[column.name] =
          (_Gatherer.of(column, seriesOf(right, source.name)), false);
    }
    final rightSide = {for (final (_, column) in rightColumns) column.name};
    final schema = Schema._([
      ...leftColumns,
      for (final (_, column) in rightColumns) column,
    ]);

    // where every output row comes from, worked out once for all columns
    final total = leftRows.length;
    final leftSource = Int32List(total);
    final leftRow = Int32List(total);
    final rightSource = Int32List(total);
    final rightRow = Int32List(total);
    final leftChunkOf = left.chunkOf;
    final leftRowOf = left.rowOf;
    final rightChunkOf = right.chunkOf;
    final rightRowOf = right.rowOf;
    for (var i = 0; i < total; i++) {
      final l = leftRows[i];
      final r = rightRows[i];
      if (l < 0) {
        leftSource[i] = -1;
      } else {
        leftSource[i] = leftChunkOf[l];
        leftRow[i] = leftRowOf[l];
      }
      if (r < 0) {
        rightSource[i] = -1;
      } else {
        rightSource[i] = rightChunkOf[r];
        rightRow[i] = rightRowOf[r];
      }
    }
    // a merged key takes this table's row, or else the other's
    var keySource = leftSource;
    var keyRow = leftRow;
    if (gatherers.values.any((entry) => entry.$2)) {
      keySource = Int32List.fromList(leftSource);
      keyRow = Int32List.fromList(leftRow);
      final leftChunks = left.chunks.length;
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
    final frame = DataFrame._(schema, _chunkSize, chunks, {}, {}, true);
    for (final column in schema) {
      if (column.kind.isNumeric) frame._trackDefaults(column);
    }
    return frame;
  }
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
    _present = Bitset(_known);
    for (final id in rows.ids) {
      if (id >= 0) _present.set(id);
    }
  }

  @override
  Iterable<Column<Object?>> get _columns => key._columns;

  @override
  Bitset _evaluate(_FrameSegment chunk) {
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

/// The key id of every live row of [frame], read through [keys]; rows
/// whose keys are missing share ids like any other value.
(_RowSet, Int32List) _rowIds(
    DataFrame frame, List<Expr<Object?>> keys, _GroupEncoder encoder) {
  final rows = _RowSet.live(frame);
  final ids = Int32List(rows.length);
  var at = 0;
  for (final chunk in rows.chunks) {
    final deleted = frame._deleted[chunk.id];
    final chunkIds = encoder.encodeWith(keys, chunk, deleted);
    for (var row = 0; row < chunk.length; row++) {
      if (deleted != null && deleted[row]) continue;
      ids[at++] = chunkIds[row];
    }
  }
  return (rows, ids);
}

extension on DataFrame {
  void _checkSameColumns(DataFrame other) {
    if (!_schema._sameColumns(other._schema)) {
      throw ArgumentError(
          'Tables must have the same columns: $_schema vs ${other._schema}');
    }
  }

  /// The rows whose ids pass [keep], first row per id, in first-seen order.
  DataFrame _firstRows(
      _RowSet rows, Int32List ids, int idCount, bool Function(int id) keep) {
    final seen = Bitset(idCount);
    final order = <int>[];
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (seen[id]) continue;
      seen.set(id);
      if (keep(id)) order.add(row);
    }
    return _gatherFrame(rows, Int32List.fromList(order), sameRows: false);
  }

  /// Marks the ids of this table's rows that also appear in [other].
  (_RowSet, Int32List, Bitset) _sharedRows(DataFrame other) {
    _checkSameColumns(other);
    _flushPending();
    other._flushPending();
    final keys = [..._schema];
    final encoder = _GroupEncoder(keys);
    final (rows, ids) = _rowIds(this, keys, encoder);
    final known = encoder.groupCount;
    final (_, otherIds) = _rowIds(other, keys, encoder);
    final shared = Bitset(known);
    for (final id in otherIds) {
      if (id < known) shared.set(id);
    }
    return (rows, ids, shared);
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
    final encoder = _GroupEncoder(keys);
    final (rows, ids) = _rowIds(this, keys, encoder);
    return _firstRows(rows, ids, encoder.groupCount, (_) => true);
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
  DataFrame intersection(DataFrame other) {
    final (rows, ids, shared) = _sharedRows(other);
    return _firstRows(rows, ids, shared.length, (id) => shared[id]);
  }

  /// The distinct rows of this table that are not in [other].
  DataFrame difference(DataFrame other) {
    final (rows, ids, shared) = _sharedRows(other);
    return _firstRows(rows, ids, shared.length, (id) => !shared[id]);
  }
}
