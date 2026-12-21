// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'data_frame.dart';
import 'expr.dart';
import 'schema.dart';
import 'vector.dart';

/// Vectors from tables: a column as one long vector, or a row's numbers
/// across several columns, as a point or a direction is stored with one
/// column per dimension.
///
/// ```dart
/// final weights = frame.vector(weight);        // a whole column
/// final point = frame.rowVector([x, y, z], 0); // one row's coordinates
/// ```
extension FrameVectors on DataFrame {
  /// The live values of [source], a column or an expression such as
  /// `price * qty`, as one vector. Throws when a value is missing; give
  /// a fallback with `orElse` first.
  ///
  /// ```dart
  /// frame.vector(price).dot(frame.vector(qty)); // the revenue
  /// ```
  Vector vector(Expr<num?> source) {
    final values = this.values(source);
    final out = Float64List(values.length);
    for (var i = 0; i < values.length; i++) {
      out[i] = (values[i] ?? _missing(source)).toDouble();
    }
    return Vector(out);
  }

  /// Live row [row]'s values of [dimensions], one number per column or
  /// expression, as a vector. Throws when a value is missing.
  Vector rowVector(List<Expr<num?>> dimensions, int row) {
    for (final dimension in dimensions) {
      dimension.validate(schema);
    }
    flushPending();
    final at = locationAt(row);
    final chunk = chunks[at.chunk];
    return Vector([
      for (final dimension in dimensions)
        (dimension.valueAt(chunk, at.row) as num?) ?? _missing(dimension),
    ]);
  }

  /// Every live row's values of [dimensions] as vectors, in row order.
  /// Throws when a value is missing.
  List<Vector> rowVectors(List<Expr<num?>> dimensions) {
    final columns = [for (final dimension in dimensions) values(dimension)];
    final rows = columns.isEmpty ? 0 : columns.first.length;
    return [
      for (var row = 0; row < rows; row++)
        Vector([
          for (var d = 0; d < columns.length; d++)
            columns[d][row] ?? _missing(dimensions[d]),
        ]),
    ];
  }

  static Never _missing(Expr<Object?> source) => throw ArgumentError.value(
      source, 'source', 'Has missing values; use orElse on it first');
}

/// Setting a row's columns from a vector.
extension RowVectors on RowBuilder {
  /// Sets [columns] to [value]'s numbers in order, one per column.
  ///
  /// ```dart
  /// frame.add((row) => row.setVector([x, y, z], Vector([1, 2, 3])));
  /// ```
  void setVector(List<Column<double?>> columns, Vector value) {
    if (columns.length != value.dimensions) {
      throw ArgumentError.value(value, 'value',
          'Has ${value.dimensions} numbers for ${columns.length} columns');
    }
    for (var i = 0; i < columns.length; i++) {
      set(columns[i], value[i]);
    }
  }
}
