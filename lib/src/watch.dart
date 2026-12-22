// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'expr.dart';

/// How much a [FrameWatch] reports about each change: you choose, and
/// pay only for what you choose.
enum ChangeDetail {
  /// How many rows were added and removed, and which columns were edited,
  /// added or removed. Costs a few counters per change.
  columns,

  /// Everything [columns] reports, plus each step at its row position:
  /// rows added at, rows removed at and a row edited at. Enough to update
  /// a copy of the table row by row, such as a list on screen. Each
  /// removed row costs a step per chunk to place.
  rows,

  /// Everything [rows] reports, plus the values each step replaced: the
  /// old values of edited cells in [RowEdited.before], and the removed
  /// rows in [RowsRemoved.rows]. Enough to keep a full history. Each
  /// removed row also costs a read of every column.
  oldValues,
}

/// A row's values by column, as a step of [ChangeDetail.oldValues] keeps
/// them.
typedef RowValues = Map<Column<Object?>, Object?>;

bool _sameValues(RowValues? a, RowValues? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (final MapEntry(:key, :value) in a.entries) {
    if (!b.containsKey(key) || b[key] != value) return false;
  }
  return true;
}

/// When a [FrameWatch] delivers what changed. There is no default: how
/// often to hear about changes is yours to decide.
sealed class Delivery {
  const Delivery._();

  /// Each change on its own: one event per row added, per call that
  /// removes rows, per edit and so on.
  static const Delivery eachChange = _EachChange();

  /// The changes of one turn of the event loop merged into one event, so
  /// a burst of synchronous edits arrives once.
  static const Delivery eachTurn = _EachTurn();

  /// Only when [FrameWatch.flush] is called: changes merge until then.
  static const Delivery manual = _Manual();

  /// At most once per [interval]: the first change starts the clock, and
  /// everything until it runs out arrives merged.
  const factory Delivery.every(Duration interval) = _Every;
}

final class _EachChange extends Delivery {
  const _EachChange() : super._();
}

final class _EachTurn extends Delivery {
  const _EachTurn() : super._();
}

final class _Manual extends Delivery {
  const _Manual() : super._();
}

final class _Every extends Delivery {
  final Duration interval;
  const _Every(this.interval) : super._();
}

/// What changed in a table, from one event of [FrameWatch.changes].
///
/// To keep a copy current without reading the whole table again, apply
/// [steps] to the copy, marking the rows they touch, and read only those
/// rows back when [isCurrent] says the table has not moved on since.
final class FrameChange {
  /// Rows added, counting rows that were then removed too.
  final int rowsAdded;

  /// Rows removed, counting rows added in the same change.
  final int rowsRemoved;

  /// Columns whose values changed in rows that were already there.
  final Set<Column<Object?>> edited;

  /// Columns added to every row.
  final List<Column<Object?>> columnsAdded;

  /// Columns taken away; apply these before [columnsAdded].
  final List<Column<Object?>> columnsRemoved;

  /// Each step in order, at live row positions as they were at that step;
  /// `null` unless the watch asked for [ChangeDetail.rows].
  final List<RowStep>? steps;

  final ChangeHub _hub;
  final int _version;

  FrameChange._(this._hub, this._version, this.rowsAdded, this.rowsRemoved,
      this.edited, this.columnsAdded, this.columnsRemoved, this.steps);

  /// Whether the table is still as this change left it, so reading the
  /// rows it touched gives their values right after it. When false,
  /// more changes are on their way.
  bool get isCurrent => _hub.version == _version;

  @override
  String toString() => 'FrameChange(+$rowsAdded -$rowsRemoved'
      '${edited.isEmpty ? '' : ' edited ${edited.map((c) => c.name)}'}'
      '${columnsAdded.isEmpty ? '' : ' added ${columnsAdded.map((c) => c.name)}'}'
      '${columnsRemoved.isEmpty ? '' : ' removed ${columnsRemoved.map((c) => c.name)}'}'
      '${steps == null ? '' : ' $steps'})';
}

/// One step of a [FrameChange], at a live row position.
sealed class RowStep {
  /// The live row position where the step happened.
  final int at;
  const RowStep._(this.at);
}

/// [count] rows added, the first at position [at].
final class RowsAdded extends RowStep {
  final int count;
  const RowsAdded(super.at, this.count) : super._();

  @override
  bool operator ==(Object other) =>
      other is RowsAdded && other.at == at && other.count == count;

  @override
  int get hashCode => Object.hash(RowsAdded, at, count);

  @override
  String toString() => 'RowsAdded($at, $count)';
}

/// [count] rows removed from position [at] on.
final class RowsRemoved extends RowStep {
  final int count;

  /// The removed rows' values, in order; `null` unless the watch asked
  /// for [ChangeDetail.oldValues].
  final List<RowValues>? rows;

  const RowsRemoved(super.at, this.count, [this.rows]) : super._();

  @override
  bool operator ==(Object other) {
    if (other is! RowsRemoved || other.at != at || other.count != count) {
      return false;
    }
    final mine = rows;
    final theirs = other.rows;
    if (mine == null || theirs == null) return mine == theirs;
    if (mine.length != theirs.length) return false;
    for (var i = 0; i < mine.length; i++) {
      if (!_sameValues(mine[i], theirs[i])) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(RowsRemoved, at, count);

  @override
  String toString() => 'RowsRemoved($at, $count'
      '${rows == null ? '' : ', ${rows!.map(_show).toList()}'})';
}

String _show(RowValues values) =>
    '{${values.entries.map((e) => '${e.key.name}: ${e.value}').join(', ')}}';

/// Row [at] had [columns] edited.
final class RowEdited extends RowStep {
  final Set<Column<Object?>> columns;

  /// The edited cells' values before the edit, by column; `null` unless
  /// the watch asked for [ChangeDetail.oldValues].
  final RowValues? before;

  const RowEdited(super.at, this.columns, [this.before]) : super._();

  @override
  bool operator ==(Object other) =>
      other is RowEdited &&
      other.at == at &&
      other.columns.length == columns.length &&
      other.columns.containsAll(columns) &&
      _sameValues(other.before, before);

  @override
  int get hashCode =>
      Object.hash(RowEdited, at, Object.hashAllUnordered(columns));

  @override
  String toString() =>
      'RowEdited($at, {${columns.map((c) => c.name).join(', ')}}'
      '${before == null ? '' : ', before ${_show(before!)}'})';
}

/// Changes to a table, delivered as you asked; see `DataFrame.watch`.
///
/// Events arrive on [changes] asynchronously, in order. [close] it when
/// done: a watch nobody listens to keeps its events.
final class FrameWatch {
  /// What each change reports.
  final ChangeDetail detail;

  /// When changes arrive.
  final Delivery delivery;

  final ChangeHub _hub;
  final StreamController<FrameChange> _out = StreamController();
  _Gathered? _gathered;
  bool _turnScheduled = false;
  Timer? _timer;

  FrameWatch._(this._hub, this.detail, this.delivery);

  /// The table's changes, one event per delivery.
  Stream<FrameChange> get changes => _out.stream;

  /// Delivers the changes gathered so far now, if there are any.
  void flush() {
    _timer?.cancel();
    _timer = null;
    // a table with rows still to settle, such as a window's, settles them
    // first, so what arrives includes them and reading changes nothing
    _hub._beforeDelivery();
    final gathered = _gathered;
    if (gathered == null || _out.isClosed) return;
    _gathered = null;
    _out.add(gathered.take(_hub));
  }

  /// Delivers what is gathered, stops watching and ends [changes].
  void close() {
    if (_out.isClosed) return;
    flush();
    _hub._watches.remove(this);
    _out.close();
  }

  _Gathered get _open => _gathered ??= _Gathered(
      detail != ChangeDetail.columns, detail == ChangeDetail.oldValues);

  void _settle() {
    if (_gathered == null) return;
    switch (delivery) {
      case _EachChange():
        flush();
      case _EachTurn():
        if (_turnScheduled) return;
        _turnScheduled = true;
        scheduleMicrotask(() {
          _turnScheduled = false;
          flush();
        });
      case _Every(:final interval):
        _timer ??= Timer(interval, flush);
      case _Manual():
        break;
    }
  }
}

/// The changes a watch has gathered but not yet delivered.
final class _Gathered {
  final List<RowStep>? steps;
  final bool values;
  var added = 0;
  var removed = 0;
  final edited = <Column<Object?>>{};
  final columnsAdded = <Column<Object?>>[];
  final columnsRemoved = <Column<Object?>>[];

  _Gathered(bool rows, this.values) : steps = rows ? [] : null;

  void rowsAdded(int at, int count) {
    added += count;
    final steps = this.steps;
    if (steps == null) return;
    final last = steps.isEmpty ? null : steps.last;
    if (last is RowsAdded && last.at + last.count == at) {
      steps.last = RowsAdded(last.at, last.count + count);
    } else if (last is RowsAdded && last.at == at) {
      // rows put back one before another, as undoing deletes does
      steps.last = RowsAdded(at, last.count + count);
    } else {
      steps.add(RowsAdded(at, count));
    }
  }

  void rowRemoved(int at, RowValues? row) {
    removed++;
    final steps = this.steps;
    if (steps == null) return;
    final kept = values ? row : null;
    final last = steps.isEmpty ? null : steps.last;
    if (last is RowsRemoved && last.at == at) {
      // the next row along: it follows those removed before
      steps.last = RowsRemoved(
          at, last.count + 1, kept == null ? null : [...last.rows!, kept]);
    } else if (last is RowsRemoved && last.at == at + 1) {
      // the row before: it comes first
      steps.last = RowsRemoved(
          at, last.count + 1, kept == null ? null : [kept, ...last.rows!]);
    } else {
      steps.add(RowsRemoved(at, 1, kept == null ? null : [kept]));
    }
  }

  void rowEdited(int at, Set<Column<Object?>> columns, RowValues? before) {
    edited.addAll(columns);
    final steps = this.steps;
    if (steps == null) return;
    final kept = values ? before : null;
    final last = steps.isEmpty ? null : steps.last;
    if (last is RowEdited && last.at == at) {
      // the first edit's old values are the ones from before both
      steps.last = RowEdited(at, {...last.columns, ...columns},
          kept == null ? null : {...kept, ...last.before!});
    } else {
      steps.add(RowEdited(at, columns, kept));
    }
  }

  void columnAdded(Column<Object?> column) => columnsAdded.add(column);

  void columnRemoved(Column<Object?> column) {
    edited.remove(column);
    if (!columnsAdded.remove(column)) columnsRemoved.add(column);
  }

  FrameChange take(ChangeHub hub) => FrameChange._(
      hub,
      hub.version,
      added,
      removed,
      Set.unmodifiable(edited),
      List.unmodifiable(columnsAdded),
      List.unmodifiable(columnsRemoved),
      steps == null ? null : List.unmodifiable(steps!));
}

/// A table's watches, told of every change by the table.
final class ChangeHub {
  final List<FrameWatch> _watches = [];
  final void Function() _beforeDelivery;

  ChangeHub(this._beforeDelivery);

  /// Bumped on every change, so a delivered change can tell whether the
  /// table has moved on since.
  int version = 0;

  /// Whether any watch wants row positions.
  bool get wantsRows =>
      _watches.any((watch) => watch.detail != ChangeDetail.columns);

  /// Whether any watch wants the values steps replaced.
  bool get wantsValues =>
      _watches.any((watch) => watch.detail == ChangeDetail.oldValues);

  FrameWatch watch(ChangeDetail detail, Delivery delivery) {
    if (delivery case _Every(:final interval) when interval.isNegative) {
      throw ArgumentError.value(interval, 'delivery', 'Must not be negative');
    }
    final watch = FrameWatch._(this, detail, delivery);
    _watches.add(watch);
    return watch;
  }

  void rowsAdded(int at, int count) {
    version++;
    for (final watch in _watches) {
      watch._open.rowsAdded(at, count);
    }
  }

  /// A row removed at live position [at], or -1 when no watch wants it.
  void rowRemoved(int at, [RowValues? row]) {
    version++;
    for (final watch in _watches) {
      watch._open.rowRemoved(at, row);
    }
  }

  void rowEdited(int at, Set<Column<Object?>> columns, [RowValues? before]) {
    version++;
    for (final watch in _watches) {
      watch._open.rowEdited(at, columns, before);
    }
  }

  void columnAdded(Column<Object?> column) {
    version++;
    for (final watch in _watches) {
      watch._open.columnAdded(column);
    }
  }

  void columnRemoved(Column<Object?> column) {
    version++;
    for (final watch in _watches) {
      watch._open.columnRemoved(column);
    }
  }

  /// Ends one change: watches deliver it, or schedule it, as they asked.
  void settle() {
    for (final watch in _watches) {
      watch._settle();
    }
  }
}
