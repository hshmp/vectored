// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'expr.dart';

/// Undo and redo for a table's rows; see `DataFrame.history`.
///
/// Each call that changes rows is one step: an [undo] puts back what it
/// did, and a [redo] does it again. Undo puts deleted rows back where they
/// were, edited cells back to their old values, and takes added rows
/// away; everything kept current follows, and watches hear of it like
/// any change. A new change after undoing ends what could be redone.
///
/// Rows a window lets go of are not steps, and stay gone. Column changes
/// are not steps either. [DataFrame.compact] moves every row, so it
/// clears the history.
final class FrameHistory {
  final HistoryLog _log;

  FrameHistory._(this._log);

  /// The most steps kept: older ones are let go of.
  int get limit => _log.limit;

  /// Whether there is a step to undo.
  bool get canUndo => _log._undo.isNotEmpty;

  /// Whether there is an undone step to do again.
  bool get canRedo => _log._redo.isNotEmpty;

  /// The steps that can be undone, and redone.
  int get undoSteps => _log._undo.length;
  int get redoSteps => _log._redo.length;

  /// Puts back what the latest step did; false when there is none.
  bool undo() => _log._replay(_log._undo, _Mode.undoing);

  /// Does the latest undone step again; false when there is none.
  bool redo() => _log._replay(_log._redo, _Mode.redoing);

  /// Forgets every step.
  void clear() => _log.clear();

  /// Stops keeping steps and forgets them; the table records no more.
  void close() {
    _log.clear();
    _log._closed = true;
    _log._detach();
  }

  /// Whether [close] was called.
  bool get isClosed => _log._closed;
}

/// One thing a step did to rows, enough to put it back.
sealed class HistoryOp {
  const HistoryOp();
}

/// [count] rows added, the first at stored position [first], counting
/// from the first row the table ever stored.
final class AddedRows extends HistoryOp {
  final int first;
  final int count;
  const AddedRows(this.first, this.count);
}

/// Stored [row] of the chunk with segment id [segment] was deleted.
final class DeletedRow extends HistoryOp {
  final int segment;
  final int row;
  const DeletedRow(this.segment, this.row);
}

/// Stored [row] of the chunk with segment id [segment] was put back.
final class RestoredRow extends HistoryOp {
  final int segment;
  final int row;
  const RestoredRow(this.segment, this.row);
}

/// Stored [row] of the chunk with segment id [segment] was edited; its
/// values [before] the edit, by column.
final class EditedRow extends HistoryOp {
  final int segment;
  final int row;
  final Map<Column<Object?>, Object?> before;
  const EditedRow(this.segment, this.row, this.before);
}

enum _Mode { recording, undoing, redoing }

/// The steps a table records, and how it plays them back.
///
/// Meant for use inside Vectored; it may change between versions.
final class HistoryLog {
  final int limit;
  final List<List<HistoryOp>> _undo = [];
  final List<List<HistoryOp>> _redo = [];
  List<HistoryOp> _current = [];
  _Mode _mode = _Mode.recording;
  bool _closed = false;

  /// Settles the table before a replay: rows still pending are stored.
  final void Function() _prepare;

  /// Puts back what [step] did, newest first, recording what it does.
  final void Function(List<HistoryOp> step) _putBack;

  /// Ends the replay as one change.
  final void Function() _finish;

  final void Function() _detach;

  late final FrameHistory history = FrameHistory._(this);

  HistoryLog(
      this.limit, this._prepare, this._putBack, this._finish, this._detach) {
    RangeError.checkValueInInterval(limit, 1, 1 << 30, 'limit');
  }

  /// Notes [op] as part of the step under way.
  void record(HistoryOp op) {
    final current = _current;
    if (op is AddedRows && current.isNotEmpty) {
      final last = current.last;
      if (last is AddedRows && last.first + last.count == op.first) {
        current.last = AddedRows(last.first, last.count + op.count);
        return;
      }
    }
    current.add(op);
  }

  /// Ends the step under way, at the end of a call.
  void endStep() {
    final step = _current;
    if (step.isEmpty) return;
    _current = [];
    switch (_mode) {
      case _Mode.recording:
        _redo.clear();
        _push(_undo, step);
      case _Mode.undoing:
        _push(_redo, step);
      case _Mode.redoing:
        _push(_undo, step);
    }
  }

  void _push(List<List<HistoryOp>> stack, List<HistoryOp> step) {
    stack.add(step);
    if (stack.length > limit) stack.removeAt(0);
  }

  bool _replay(List<List<HistoryOp>> from, _Mode mode) {
    if (_closed) throw StateError('The history is closed');
    _prepare();
    if (from.isEmpty) return false;
    final step = from.removeLast();
    _mode = mode;
    try {
      _putBack(step);
      _finish();
    } finally {
      _mode = _Mode.recording;
      _current = [];
    }
    return true;
  }

  void clear() {
    _undo.clear();
    _redo.clear();
    _current = [];
  }
}
