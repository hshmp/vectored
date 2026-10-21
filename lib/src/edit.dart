part of 'data_frame.dart';

/// Editing cells in place.
///
/// Chunks can be shared between tables, since [DataFrame.concat] links
/// them without copying, so a chunk's values never change underneath
/// anyone. An edit is copy on write instead: the edited column of the one
/// chunk holding the row is copied with the new value, and that chunk of
/// this table switches to the copy. Tables linked to the old values keep
/// them.
///
/// Everything kept current follows the edit, at the cost of a delete plus
/// an add of one value: warm totals swap the old value for the new one,
/// sorted indexes retire the row's old entry and add a new one, and live
/// groups move the row between groups when a key changes.
extension on DataFrame {
  /// Replaces the cells of live row [index] given in [values], by column
  /// position. Every value is checked first, so a bad edit changes
  /// nothing.
  Iterable<RangeTotals<Object?>> _frameRanges(Iterable<String> columns) =>
      _rangeTotals.where((ranges) => columns.any(ranges._uses));

  void _edit(int index, Map<int, Object?> values) {
    if (values.isEmpty) return;
    _flushPending();
    final location = _locationAt(index);
    final chunk = _chunks[location.chunk];
    final row = location.row;

    // check every value by building it the way an added row is built
    final replacements = <String, Series<Object?>>{};
    final declared = <String, Column<Object?>>{};
    for (final MapEntry(key: position, :value) in values.entries) {
      final column = declared[_schema._columns[position].name] =
          _schema._columns[position];
      final builder = _ColumnBuilder.of(column, 1);
      if (value == null) {
        builder.stageNull();
      } else {
        builder.stage(value);
      }
      builder.commit();
      replacements[column.name] = builder.build();
    }
    bool touches(Expr<Object?> source) => replacements.keys.any(source._uses);

    // before: everything that reads the old values takes the row out
    final oldValues = <Expr<Object?>, Object?>{
      for (final MapEntry(key: source, value: tracking) in _tracking.entries)
        if (tracking.anyWarm && touches(source))
          source: source._valueAt(chunk, row),
    };
    final indexes = [
      for (final index in _indexes)
        if (touches(index.source)) index,
    ];
    for (final index in indexes) {
      index._beforeEdit(chunk, row);
    }
    final liveGroups = [
      for (final live in _liveGroups)
        if (live._usesAny(replacements.keys)) live,
    ];
    for (final live in liveGroups) {
      live._onRowDeleted(chunk, row);
    }

    // the edit itself: a copy of each edited column with the new value
    final sourceOf = Int32List(chunk.length);
    final rowOf = Int32List(chunk.length);
    for (var i = 0; i < rowOf.length; i++) {
      rowOf[i] = i;
    }
    sourceOf[row] = 1;
    rowOf[row] = 0;
    final columns = {...chunk.columns};
    for (final MapEntry(key: name, value: replacement)
        in replacements.entries) {
      columns[name] =
          _Gatherer.of(declared[name]!, [columns[name]!, replacement])
              .build(sourceOf, rowOf);
    }
    chunk.data = _SeriesChunk(columns);

    // after: everything takes the row back in with its new values
    for (final MapEntry(key: source, value: old) in oldValues.entries) {
      _tracking[source]!
          .replaceValue(old, source._valueAt(chunk, row), chunk, this, source);
    }
    for (final index in indexes) {
      index._afterEdit(chunk, row);
    }
    for (final live in liveGroups) {
      live._onRowAdded(chunk, row);
    }
    for (final ranges in _frameRanges(replacements.keys)) {
      ranges._onChunkChanged(chunk);
    }
  }
}
