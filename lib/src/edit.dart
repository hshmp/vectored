// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';
import 'series.dart';
import 'expr.dart';
import 'range_totals.dart';
import 'schema.dart';
import 'sort.dart';
import 'data_frame.dart';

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
extension FrameEdits on DataFrame {
  /// Replaces the cells of live row [index] given in [values], by column
  /// position. Every value is checked first, so a bad edit changes
  /// nothing.
  Iterable<RangeTotals<Object?>> _frameRanges(Iterable<String> columns) =>
      rangeTotals.where((ranges) => columns.any(ranges.uses));

  void edit(int index, Map<int, Object?> values) {
    if (values.isEmpty) return;
    flushPending();
    final location = locationAt(index);
    editStored(chunks[location.chunk], location.row, index, values);
    settleEdit();
  }

  /// Replaces the cells of stored [row] of [chunk], live row [index] when
  /// known, given in [values] by column position, without ending the
  /// change.
  void editStored(
      FrameSegment chunk, int row, int? index, Map<int, Object?> values) {
    checkWritable();
    // check every value by building it the way an added row is built
    final replacements = <String, Series<Object?>>{};
    final declared = <String, Column<Object?>>{};
    for (final MapEntry(key: position, :value) in values.entries) {
      final column =
          declared[schema.columns[position].name] = schema.columns[position];
      final builder = ColumnBuilder.of(column, 1);
      if (value == null) {
        builder.stageNull();
      } else {
        builder.stage(value);
      }
      builder.commit();
      replacements[column.name] = builder.build();
    }
    bool touches(Expr<Object?> source) => replacements.keys.any(source.uses);
    final rules = constraintRules;
    if (rules != null) {
      final after = <Column<Object?>, Object?>{
        for (final column in schema)
          column: declared.containsKey(column.name)
              ? values[schema.indexOf(column)]
              : column.valueAt(chunk, row),
      };
      rules.replace(chunk, row, index, after, check: checksRules);
    }
    final before = wantsOldValues
        ? {
            for (final column in declared.values)
              column: column.valueAt(chunk, row)
          }
        : null;

    // before: everything that reads the old values takes the row out
    final oldValues = <Expr<Object?>, Object?>{
      for (final MapEntry(key: source, value: tracking)
          in this.tracking.entries)
        if (tracking.anyWarm && touches(source))
          source: source.valueAt(chunk, row),
    };
    final indexes = [
      for (final index in this.indexes)
        if (touches(index.source)) index,
    ];
    for (final index in indexes) {
      index.beforeEdit(chunk, row);
    }
    final spatial = [
      for (final index in spatialIndexes)
        if (replacements.keys.any(index.uses)) index,
    ];
    for (final index in spatial) {
      index.onRowLeaving(chunk, row);
    }
    final liveGroups = [
      for (final live in this.liveGroups)
        if (live.usesAny(replacements.keys)) live,
    ];
    for (final live in liveGroups) {
      live.onRowDeleted(chunk, row);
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
          Gatherer.of(declared[name]!, [columns[name]!, replacement])
              .build(sourceOf, rowOf);
    }
    chunk.data = SeriesChunk(columns);

    // after: everything takes the row back in with its new values
    for (final MapEntry(key: source, value: old) in oldValues.entries) {
      tracking[source]!
          .replaceValue(old, source.valueAt(chunk, row), chunk, this, source);
    }
    for (final index in indexes) {
      index.afterEdit(chunk, row);
    }
    for (final index in spatial) {
      index.onRowArrived(chunk, row);
    }
    for (final live in liveGroups) {
      live.onRowAdded(chunk, row);
    }
    for (final ranges in _frameRanges(replacements.keys)) {
      ranges.onChunkChanged(chunk);
    }
    noteEdited(chunk, row, index, {...declared.values}, before);
  }
}
