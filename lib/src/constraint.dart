// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'bitset.dart';
import 'condition.dart';
import 'series.dart';
import 'data_frame.dart';
import 'expr.dart';
import 'schema.dart';

/// Rules a table keeps on every change, as a database does.
///
/// A rule is checked against the rows already there when it is added, and
/// then against every new row, edit and streamed batch: one that breaks it
/// is refused with a [ConstraintViolation] and the table stays as it was.
/// Each rule costs its checks on every change, so add only those you need.
///
/// Rules belong to this table: tables made from it, by filters, joins and
/// so on, start without them. Rows streamed in by a [VectoredFollower] are
/// counted but not refused, as they are already in the file. Adding or
/// dropping a rule clears any [DataFrame.history], since earlier states
/// may not keep the new rules.
extension FrameConstraints on DataFrame {
  /// Requires every live row to match [rule], named [name] in errors.
  ///
  /// ```dart
  /// orders.require(qty.gte(0), name: 'quantity is never negative');
  /// orders.require(customerId.foundIn(customers), name: 'known customer');
  /// ```
  ///
  /// A missing value fails a comparison, so allow one in the rule itself:
  /// `qty.isNull | qty.gte(0)`. A rule using [Lookups.foundIn] reads the other
  /// table on each check, and is checked only when this table changes.
  Constraint require(Condition rule, {String? name}) {
    flushPending();
    rule.validate(schema);
    final check = _Check(this, name ?? 'a required rule', rule);
    var before = 0;
    for (final chunk in chunks) {
      final deleted = this.deleted[chunk.id];
      var broken = ~rule.evaluate(chunk);
      if (deleted != null) broken = broken.andNot(deleted);
      final row = broken.toIndices().firstOrNull;
      if (row != null) {
        final at = before + row - (deleted?.countBelow(row) ?? 0);
        throw ConstraintViolation(check, 'Row $at breaks ${check.name}');
      }
      before += chunk.length - (deleted?.count ?? 0);
    }
    return _rulesOf(this)._add(check);
  }

  /// Requires no two live rows to share their values of [columns]. A row
  /// missing any of them is never a clash, as in SQL.
  ///
  /// ```dart
  /// orders.unique([id]);
  /// ```
  ///
  /// Keeps a count per key, updated on every add, delete and edit.
  Constraint unique(List<Column<Object?>> columns) {
    if (columns.isEmpty) throw ArgumentError('Name at least one column');
    for (final column in columns) {
      schema.indexOf(column);
    }
    flushPending();
    final unique = _Unique(this, columns);
    var before = 0;
    for (final chunk in chunks) {
      final deleted = this.deleted[chunk.id];
      for (var row = 0; row < chunk.length; row++) {
        if (deleted != null && deleted[row]) continue;
        final key = unique._keyAt(chunk, row);
        if (key != null && unique._count(key, 1) > 1) {
          final at = before + row - (deleted?.countBelow(row) ?? 0);
          throw ConstraintViolation(unique, 'Row $at repeats ${unique.name}');
        }
      }
      before += chunk.length - (deleted?.count ?? 0);
    }
    return _rulesOf(this)._add(unique);
  }

  /// The rules this table keeps, oldest first.
  List<Constraint> get constraints =>
      List.unmodifiable(constraintRules?._rules ?? const <Constraint>[]);
}

ConstraintRules _rulesOf(DataFrame frame) =>
    frame.constraintRules ??= ConstraintRules._(frame);

/// A rule a table keeps; see [FrameConstraints].
sealed class Constraint {
  final DataFrame _frame;

  /// How errors name this rule.
  final String name;

  bool _dropped = false;

  Constraint._(this._frame, this.name);

  /// Whether [drop] was called, or the rule went with a removed column.
  bool get isDropped => _dropped;

  /// Stops keeping this rule.
  void drop() {
    if (_dropped) return;
    _frame.constraintRules?._remove(this);
  }

  /// Whether this rule reads [column].
  bool _uses(String column);

  @override
  String toString() => 'Constraint($name)';
}

final class _Check extends Constraint {
  final Condition rule;

  _Check(super.frame, super.name, this.rule) : super._();

  @override
  bool _uses(String column) {
    try {
      rule.validate(Schema.internal([
        for (final declared in _frame.schema)
          if (declared.name != column) declared
      ]));
      return false;
    } on Object {
      return true;
    }
  }
}

final class _Unique extends Constraint {
  final List<Column<Object?>> columns;

  // live rows per key
  final Map<Object, int> _counts = {};

  _Unique(DataFrame frame, this.columns)
      : super._(frame,
            'the key (${columns.map((column) => column.name).join(', ')})');

  @override
  bool _uses(String column) => columns.any((c) => c.name == column);

  /// Adds [by] to [key]'s count, returning the new count.
  int _count(Object key, int by) {
    final count = (_counts[key] ?? 0) + by;
    if (count <= 0) {
      _counts.remove(key);
    } else {
      _counts[key] = count;
    }
    return count;
  }

  Object? _keyAt(FrameSegment chunk, int row) =>
      _keyOf([for (final column in columns) column.valueAt(chunk, row)]);

  Object? _keyIn(Map<Column<Object?>, Object?> values) {
    if (columns.length == 1) {
      final value = values[columns.single];
      return value is Uint8List ? _Bytes(value) : value;
    }
    return _keyOf([for (final column in columns) values[column]]);
  }

  /// The map key for [values], or null when one is missing.
  static Object? _keyOf(List<Object?> values) {
    for (var i = 0; i < values.length; i++) {
      final value = values[i];
      if (value == null) return null;
      if (value is Uint8List) values[i] = _Bytes(value);
    }
    return values.length == 1 ? values.single : _Key(values);
  }
}

/// A key of several values.
final class _Key {
  final List<Object?> values;
  final int _hash;

  _Key(this.values) : _hash = Object.hashAll(values);

  @override
  bool operator ==(Object other) {
    if (other is! _Key || other._hash != _hash) return false;
    for (var i = 0; i < values.length; i++) {
      if (values[i] != other.values[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => _hash;
}

/// Bytes compared by content.
final class _Bytes {
  final Uint8List bytes;
  final int _hash;

  _Bytes(this.bytes) : _hash = Object.hashAll(bytes);

  @override
  bool operator ==(Object other) {
    if (other is! _Bytes || other._hash != _hash) return false;
    final theirs = other.bytes;
    if (theirs.length != bytes.length) return false;
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] != theirs[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => _hash;
}

/// A change refused because it would break a table's [constraint].
final class ConstraintViolation implements Exception {
  /// The rule the change would break.
  final Constraint constraint;

  /// What would break it.
  final String message;

  const ConstraintViolation(this.constraint, this.message);

  @override
  String toString() => 'ConstraintViolation: $message';
}

/// A table's rules, and the checks its changes call.
///
/// Meant for use inside Vectored; it may change between versions.
final class ConstraintRules {
  final DataFrame _frame;
  final List<Constraint> _rules = [];

  ConstraintRules._(this._frame);

  Iterable<_Check> get _checks => _rules.whereType<_Check>();
  Iterable<_Unique> get _uniques => _rules.whereType<_Unique>();

  Constraint _add(Constraint rule) {
    _rules.add(rule);
    _frame.historyCleared();
    return rule;
  }

  void _remove(Constraint rule) {
    rule._dropped = true;
    _rules.remove(rule);
    _frame.historyCleared();
    if (_rules.isEmpty) _frame.constraintRules = null;
  }

  /// Drops the rules that read [column], which is being removed.
  void columnRemoved(String column) {
    for (final rule in [..._rules]) {
      if (rule._uses(column)) _remove(rule);
    }
  }

  /// Refuses a new row of [values] that would break a rule; a column
  /// absent from [values] is missing.
  void checkNew(Map<Column<Object?>, Object?> values) {
    for (final unique in _uniques) {
      final key = unique._keyIn(values);
      if (key != null && unique._counts.containsKey(key)) {
        throw ConstraintViolation(unique, 'The new row repeats ${unique.name}');
      }
    }
    _checkRow(values, 'The new row');
  }

  /// Counts a new row of [values], after [checkNew] let it in.
  void added(Map<Column<Object?>, Object?> values) {
    for (final unique in _uniques) {
      final key = unique._keyIn(values);
      if (key != null) unique._count(key, 1);
    }
  }

  /// Refuses, when [check] is set, an edit of stored [row] of [chunk],
  /// live row [at] when known, to [after] that would break a rule;
  /// otherwise counts it. Call before the edit lands.
  void replace(
      FrameSegment chunk, int row, int? at, Map<Column<Object?>, Object?> after,
      {required bool check}) {
    final uniques = _uniques.toList();
    final before = [for (final unique in uniques) unique._keyAt(chunk, row)];
    final keys = [for (final unique in uniques) unique._keyIn(after)];
    final what = at == null ? 'The edit' : 'Editing row $at';
    if (check) {
      for (var i = 0; i < uniques.length; i++) {
        final key = keys[i];
        if (key != null &&
            key != before[i] &&
            uniques[i]._counts.containsKey(key)) {
          throw ConstraintViolation(
              uniques[i], '$what would repeat ${uniques[i].name}');
        }
      }
      _checkRow(after, what, wouldBe: true);
    }
    for (var i = 0; i < uniques.length; i++) {
      if (before[i] case final key?) uniques[i]._count(key, -1);
      if (keys[i] case final key?) uniques[i]._count(key, 1);
    }
  }

  /// Uncounts stored [row] of [chunk], which is being deleted.
  void removed(FrameSegment chunk, int row) {
    for (final unique in _uniques) {
      final key = unique._keyAt(chunk, row);
      if (key != null) unique._count(key, -1);
    }
  }

  /// Counts stored [row] of [chunk] again, as undo puts it back.
  void restored(FrameSegment chunk, int row) {
    for (final unique in _uniques) {
      final key = unique._keyAt(chunk, row);
      if (key != null) unique._count(key, 1);
    }
  }

  /// Counts the live rows of [chunk], which just arrived.
  void arrived(FrameSegment chunk, Bitset? deleted) {
    for (final unique in _uniques) {
      for (var row = 0; row < chunk.length; row++) {
        if (deleted != null && deleted[row]) continue;
        final key = unique._keyAt(chunk, row);
        if (key != null) unique._count(key, 1);
      }
    }
  }

  /// Refuses a batch of [chunks] if any row would break a rule.
  void checkBatch(List<FrameSegment> chunks) {
    var before = 0;
    for (final check in _checks) {
      check.rule.validate(_frame.schema);
    }
    final seen = [for (final _ in _uniques) <Object>{}];
    for (final chunk in chunks) {
      for (final check in _checks) {
        final row = (~check.rule.evaluate(chunk)).toIndices().firstOrNull;
        if (row != null) {
          throw ConstraintViolation(
              check, 'Row ${before + row} of the batch breaks ${check.name}');
        }
      }
      var i = 0;
      for (final unique in _uniques) {
        for (var row = 0; row < chunk.length; row++) {
          final key = unique._keyAt(chunk, row);
          if (key == null) continue;
          if (unique._counts.containsKey(key) || !seen[i].add(key)) {
            throw ConstraintViolation(unique,
                'Row ${before + row} of the batch repeats ${unique.name}');
          }
        }
        i++;
      }
      before += chunk.length;
    }
  }

  /// Refuses a row of [values] that fails a required rule.
  void _checkRow(Map<Column<Object?>, Object?> values, String what,
      {bool wouldBe = false}) {
    final checks = _checks.toList();
    if (checks.isEmpty) return;
    final row = FrameSegment(
        SeriesChunk({
          for (final column in _frame.schema)
            column.name: _single(column, values[column]),
        }),
        -1);
    for (final check in checks) {
      check.rule.validate(_frame.schema);
      if (!check.rule.evaluate(row)[0]) {
        throw ConstraintViolation(
            check, '$what ${wouldBe ? 'would break' : 'breaks'} ${check.name}');
      }
    }
  }

  static Series<Object?> _single(Column<Object?> column, Object? value) {
    final builder = ColumnBuilder.of(column, 1);
    if (value == null) {
      builder.stageNull();
    } else {
      builder.stage(value);
    }
    builder.commit();
    return builder.build();
  }
}
