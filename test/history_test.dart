import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final id = Column.ints('id');
  final score = Column.ints('score').nullable;
  final team = Column.strings('team');

  DataFrame table() => DataFrame([id, score, team], chunkSize: 4);

  void addRow(DataFrame frame, int n, [int? points]) => frame.add((row) => row
    ..set(id, n)
    ..set(score, points ?? n * 10)
    ..set(team, 'team-${n % 3}'));

  List<(int, int?, String)> rowsOf(DataFrame frame) => [
        for (var row = 0; row < frame.length; row++)
          (frame.get(id, row), frame.get(score, row), frame.get(team, row)),
      ];

  test('random changes undo and redo back to every earlier table', () {
    final random = Random(11);
    final frame = table();
    final history = frame.history(limit: 10000);
    final total = score.sum();
    final low = score.min();
    final middle = score.quantile(0.5);
    for (final agg in [total, low, middle]) {
      frame.track(agg);
      frame.compute(agg);
    }
    final byScore = frame.index(score)..ordered();
    final groups = frame.groupBy([team]).live([
      Agg.count(),
      score.sum(as: 'total'),
      score.max(as: 'top'),
    ]);

    void check(String reason) {
      final rows = rowsOf(frame);
      final fresh = DataFrame.of([
        id.of([for (final r in rows) r.$1]),
        score.of([for (final r in rows) r.$2]),
        team.of([for (final r in rows) r.$3]),
      ], tracked: []);
      for (final agg in [total, low, middle]) {
        expect(frame.compute(agg), fresh.compute(agg), reason: '$agg $reason');
      }
      final present = fresh.filter(score.isNotNull).sort([score.asc]);
      expect(byScore.ordered().materialize().values(id), present.values(id),
          reason: 'index $reason');
      final a = groups.toFrame().sort([team.asc]);
      final b = fresh.groupBy([team]).agg([
        Agg.count(),
        score.sum(as: 'total'),
        score.max(as: 'top'),
      ]).sort([team.asc]);
      for (final column in a.schema) {
        expect(a.values(column), b.values(column), reason: 'group $reason');
      }
    }

    var current = rowsOf(frame);
    final past = <List<(int, int?, String)>>[];
    final future = <List<(int, int?, String)>>[];
    var next = 0;
    for (var round = 0; round < 1500; round++) {
      final length = frame.length;
      final steps = history.undoSteps;
      final choice = random.nextInt(12);
      switch (choice) {
        case 0 || 1 || 2:
          addRow(frame, next++);
        case 3 || 4 when length > 0:
          frame.deleteRow(random.nextInt(length));
        case 5 when length > 0:
          frame.set(score, random.nextInt(length),
              random.nextInt(4) == 0 ? null : random.nextInt(1000));
        case 6 when length > 0:
          frame.update(
              random.nextInt(length),
              (row) => row
                ..set(score, random.nextInt(1000))
                ..set(team, 'team-${random.nextInt(4)}'));
        case 7:
          frame.deleteWhere(id.lt(next - 20 - random.nextInt(10)));
        case 8 || 9:
          final undone = history.undo();
          expect(undone, past.isNotEmpty, reason: 'round $round');
          if (undone) {
            future.add(current);
            current = past.removeLast();
          }
          expect(rowsOf(frame), current, reason: 'undo, round $round');
          check('undo, round $round');
          continue;
        case 10 || 11:
          final redone = history.redo();
          expect(redone, future.isNotEmpty, reason: 'round $round');
          if (redone) {
            past.add(current);
            current = future.removeLast();
          }
          expect(rowsOf(frame), current, reason: 'redo, round $round');
          check('redo, round $round');
          continue;
        default:
          continue;
      }
      final now = rowsOf(frame);
      // a call that changed rows is a step; a new step ends what could
      // be redone
      final added = history.undoSteps - steps;
      expect(added, now.toString() == current.toString() ? anyOf(0, 1) : 1,
          reason: 'round $round');
      if (added > 0) {
        past.add(current);
        future.clear();
        current = now;
      }
      expect(now, current, reason: 'round $round');
      expect(history.redoSteps, future.length, reason: 'round $round');
      if (round % 50 == 0) check('round $round');
    }
  });

  test('each call is one step, and undo takes away added rows', () {
    final frame = table();
    final history = frame.history(limit: 10);
    expect(history.canUndo, isFalse);
    expect(history.undo(), isFalse);
    for (var n = 0; n < 6; n++) {
      addRow(frame, n);
    }
    frame.deleteWhere(id.gt(3));
    expect(frame.values(id), [0, 1, 2, 3]);
    expect(history.undoSteps, 7);
    history.undo();
    expect(frame.values(id), [0, 1, 2, 3, 4, 5]);
    history.undo();
    history.undo();
    expect(frame.values(id), [0, 1, 2, 3]);
    expect(history.redoSteps, 3);
    history.redo();
    expect(frame.values(id), [0, 1, 2, 3, 4]);
    // a new change ends what could be redone
    frame.set(score, 0, 5);
    expect(history.canRedo, isFalse);
    expect(history.redo(), isFalse);
    history.undo();
    expect(frame.get(score, 0), 0);
  });

  test('only the latest steps up to the limit are kept', () {
    final frame = table();
    for (var n = 0; n < 8; n++) {
      addRow(frame, n);
    }
    final history = frame.history(limit: 3);
    expect(history.limit, 3);
    for (var i = 0; i < 5; i++) {
      frame.deleteRow(0);
    }
    expect(history.undoSteps, 3);
    while (history.undo()) {}
    expect(frame.values(id), [2, 3, 4, 5, 6, 7]);
    history.close();
    expect(() => frame.history(limit: 0), throwsRangeError);
  });

  test('rows a window lets go of are not steps and stay gone', () {
    final frame = table()..keepLast(5);
    final history = frame.history(limit: 100);
    for (var n = 0; n < 10; n++) {
      addRow(frame, n);
    }
    expect(frame.values(id), [5, 6, 7, 8, 9]);
    expect(history.undoSteps, 10);
    history.undo();
    expect(frame.values(id), [5, 6, 7, 8]);
    // undoing adds whose rows the window took changes nothing
    while (history.undo()) {}
    expect(frame.values(id), isEmpty);
    while (history.redo()) {}
    // redo adds the rows back, and the window keeps the newest
    expect(frame.values(id), [5, 6, 7, 8, 9]);
  });

  test('compact clears the history, and a closed history records nothing', () {
    final frame = table();
    for (var n = 0; n < 6; n++) {
      addRow(frame, n);
    }
    final history = frame.history(limit: 10);
    frame.deleteRow(2);
    expect(history.canUndo, isTrue);
    frame.compact();
    expect(history.canUndo, isFalse);
    frame.deleteRow(0);
    history.clear();
    expect(history.canUndo, isFalse);
    expect(() => frame.history(limit: 10), throwsStateError);
    history.close();
    expect(history.isClosed, isTrue);
    expect(history.undo, throwsStateError);
    final again = frame.history(limit: 10);
    frame.deleteRow(0);
    again.undo();
    expect(frame.values(id), [1, 3, 4, 5]);
  });

  test('undo skips columns removed since and edits added columns', () {
    final frame = table();
    addRow(frame, 1);
    final history = frame.history(limit: 10);
    frame.update(
        0,
        (row) => row
          ..set(score, 99)
          ..set(team, 'x'));
    frame.removeColumn(team);
    history.undo();
    expect(frame.get(score, 0), 10);
    final bonus = frame.addColumn(Column.ints('bonus'), 0);
    frame.set(bonus, 0, 5);
    history.undo();
    expect(frame.get(bonus, 0), 0);
  });

  test('old values tell watches what an edit replaced and what left', () {
    final frame = table();
    for (var n = 0; n < 3; n++) {
      addRow(frame, n);
    }
    final values =
        frame.watch(detail: ChangeDetail.oldValues, delivery: Delivery.manual);
    final rows =
        frame.watch(detail: ChangeDetail.rows, delivery: Delivery.manual);
    final seen = <List<RowStep>>[];
    final plain = <List<RowStep>>[];
    values.changes.listen((change) => seen.add(change.steps!));
    rows.changes.listen((change) => plain.add(change.steps!));
    frame.deleteRow(1);
    frame.set(score, 0, 99);
    frame.set(score, 0, 98);
    values.flush();
    rows.flush();
    return Future(() {
      expect(seen.single, [
        RowsRemoved(1, 1, [
          {id: 1, score: 10, team: 'team-1'}
        ]),
        RowEdited(0, {score}, {score: 0}),
      ]);
      expect(plain.single, [
        const RowsRemoved(1, 1),
        RowEdited(0, {score}),
      ]);
    });
  });

  test('undo reaches watches as ordinary changes', () async {
    final frame = table();
    for (var n = 0; n < 5; n++) {
      addRow(frame, n);
    }
    final history = frame.history(limit: 10);
    frame.deleteWhere(id.isIn([1, 3]));
    final watch =
        frame.watch(detail: ChangeDetail.rows, delivery: Delivery.manual);
    final seen = <List<RowStep>>[];
    watch.changes.listen((change) => seen.add(change.steps!));
    history.undo();
    watch.flush();
    await pumpEventQueue();
    // newest first: id 3 comes back after id 2, then id 1 after id 0
    expect(seen.single, [const RowsAdded(2, 1), const RowsAdded(1, 1)]);
    expect(frame.values(id), [0, 1, 2, 3, 4]);
  });
}
