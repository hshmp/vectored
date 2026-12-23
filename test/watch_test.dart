import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

/// A copy of one column kept current from row steps alone: steps move
/// rows about and mark the ones to read again, and only those are read.
class _Mirror {
  final DataFrame frame;
  final Column<int> column;
  final List<int?> values = [];
  var reads = 0;

  _Mirror(this.frame, this.column);

  void apply(FrameChange change) {
    for (final step in change.steps!) {
      switch (step) {
        case RowsAdded(:final at, :final count):
          values.insertAll(at, List<int?>.filled(count, null));
        case RowsRemoved(:final at, :final count):
          values.removeRange(at, at + count);
        case RowEdited(:final at):
          values[at] = null;
      }
    }
    if (!change.isCurrent) return;
    for (var row = 0; row < values.length; row++) {
      if (values[row] != null) continue;
      values[row] = frame.get(column, row);
      reads++;
    }
  }
}

void main() {
  final id = Column.ints('id');
  final score = Column.ints('score');

  test('row steps keep a copy exact through random changes', () async {
    final random = Random(7);
    final frame = DataFrame([id, score], chunkSize: 8);
    final watch =
        frame.watch(detail: ChangeDetail.rows, delivery: Delivery.manual);
    final mirror = _Mirror(frame, score);
    final events = <FrameChange>[];
    watch.changes.listen(events.add);
    var next = 0;
    for (var round = 0; round < 300; round++) {
      for (var step = random.nextInt(6); step >= 0; step--) {
        final length = frame.length;
        switch (random.nextInt(10)) {
          case 0 || 1 || 2 || 3:
            final n = next++;
            frame.add((row) => row
              ..set(id, n)
              ..set(score, n * 10));
          case 4 when length > 0:
            frame.deleteRow(random.nextInt(length));
          case 5 when length > 0:
            frame.set(score, random.nextInt(length), -random.nextInt(1000));
          case 6:
            frame.deleteWhere(id.lt(next - 40 - random.nextInt(20)));
          case 7 when round % 50 == 0:
            frame.keepLast(30 + random.nextInt(30));
          case 8 when round % 70 == 0:
            frame.keepAll();
          case 9 when round % 25 == 0:
            frame.compact();
        }
      }
      watch.flush();
      // one turn of the event loop: browsers make every timer wait, so
      // pumping many turns each round is slow on the web
      await Future<void>(() {});
      events.forEach(mirror.apply);
      events.clear();
      expect(mirror.values, frame.values(score), reason: 'round $round');
    }
    // the copy read only what changed, not the whole table each round
    expect(mirror.reads, lessThan(frame.length * 300 ~/ 4));
    watch.close();
  });

  test('a window reports the rows it drops', () async {
    final frame = DataFrame([id, score], chunkSize: 4)..keepLast(3);
    final watch =
        frame.watch(detail: ChangeDetail.rows, delivery: Delivery.eachTurn);
    final events = <FrameChange>[];
    watch.changes.listen(events.add);
    for (var i = 0; i < 5; i++) {
      frame.add((row) => row
        ..set(id, i)
        ..set(score, i));
    }
    expect(frame.length, 3); // counting applies the window
    await pumpEventQueue();
    expect(events, hasLength(1));
    // a full chunk applies the window as it is stored, the rest on reading
    expect(events.single.steps, [
      RowsAdded(0, 4),
      RowsRemoved(0, 1),
      RowsAdded(3, 1),
      RowsRemoved(0, 1),
    ]);
    expect(events.single.rowsAdded, 5);
    expect(events.single.rowsRemoved, 2);
    expect(events.single.isCurrent, isTrue);
    watch.close();
  });

  test('neighbouring removals merge into one step', () async {
    final frame = DataFrame([id, score]);
    for (var i = 0; i < 6; i++) {
      frame.add((row) => row
        ..set(id, i)
        ..set(score, i));
    }
    final watch =
        frame.watch(detail: ChangeDetail.rows, delivery: Delivery.manual);
    final events = <FrameChange>[];
    watch.changes.listen(events.add);
    frame
      ..deleteRow(3) // back to front
      ..deleteRow(2)
      ..deleteRow(1)
      ..deleteRow(1) // front to back
      ..deleteRow(1);
    watch.flush();
    await pumpEventQueue();
    expect(events.single.steps, [RowsRemoved(1, 5)]);
    expect(frame.values(id), [0]);
    watch.close();
  });

  test('columns detail names what changed and counts rows', () async {
    final frame = DataFrame([id, score]);
    for (var i = 0; i < 4; i++) {
      frame.add((row) => row
        ..set(id, i)
        ..set(score, i));
    }
    final watch =
        frame.watch(detail: ChangeDetail.columns, delivery: Delivery.manual);
    frame.set(score, 1, 99);
    frame.deleteWhere(id.lt(2));
    final note = frame.addColumn(Column.strings('note'), 'x');
    final events = <FrameChange>[];
    watch.changes.listen(events.add);
    await pumpEventQueue();
    expect(events, isEmpty, reason: 'manual waits for flush');
    watch.flush();
    await pumpEventQueue();
    final change = events.single;
    expect(change.steps, isNull);
    expect(change.rowsAdded, 0);
    expect(change.rowsRemoved, 2);
    expect(change.edited, {score});
    expect(change.columnsAdded, [note]);
    frame.removeColumn(note);
    frame.add((row) => row
      ..set(id, 9)
      ..set(score, 9));
    watch.flush();
    await pumpEventQueue();
    expect(events.last.columnsRemoved, [note]);
    expect(events.last.rowsAdded, 1);
    watch.close();
  });

  test('each change arrives on its own, a call removing many as one', () async {
    final frame = DataFrame([id, score]);
    final watch =
        frame.watch(detail: ChangeDetail.rows, delivery: Delivery.eachChange);
    final events = <FrameChange>[];
    watch.changes.listen(events.add);
    for (var i = 0; i < 3; i++) {
      frame.add((row) => row
        ..set(id, i)
        ..set(score, i));
    }
    frame.deleteWhere(id.lt(2));
    frame.update(
        0,
        (row) => row
          ..set(id, 5)
          ..set(score, 5));
    await pumpEventQueue();
    expect([
      for (final e in events) e.steps
    ], [
      [RowsAdded(0, 1)],
      [RowsAdded(1, 1)],
      [RowsAdded(2, 1)],
      [RowsRemoved(0, 2)],
      [
        RowEdited(0, {id, score})
      ],
    ]);
    expect(events.first.isCurrent, isFalse);
    expect(events.last.isCurrent, isTrue);
    watch.close();
  });

  test('every interval merges what happens within it', () async {
    final frame = DataFrame([id, score]);
    final watch = frame.watch(
        detail: ChangeDetail.columns,
        // wide enough that slow browser timers stay well inside it
        delivery: const Delivery.every(Duration(milliseconds: 300)));
    final events = <FrameChange>[];
    watch.changes.listen(events.add);
    frame.add((row) => row
      ..set(id, 0)
      ..set(score, 0));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    frame.add((row) => row
      ..set(id, 1)
      ..set(score, 1));
    await Future<void>(() {});
    expect(events, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(events, hasLength(1));
    expect(events.single.rowsAdded, 2);
    watch.close();
  });

  test('closing delivers what is gathered and ends the stream', () async {
    final frame = DataFrame([id, score]);
    final watch =
        frame.watch(detail: ChangeDetail.columns, delivery: Delivery.manual);
    frame.add((row) => row
      ..set(id, 0)
      ..set(score, 0));
    final done = watch.changes.toList();
    watch.close();
    final events = await done;
    expect(events.single.rowsAdded, 1);
    // a closed watch hears nothing more
    frame.add((row) => row
      ..set(id, 1)
      ..set(score, 1));
    expect(() => watch.flush(), returnsNormally);
    expect(
        () => frame.watch(
            detail: ChangeDetail.rows,
            delivery: const Delivery.every(Duration(seconds: -1))),
        throwsArgumentError);
  });

  test('rows streamed from a .vctr file arrive as added rows', () async {
    final original = DataFrame([id, score], chunkSize: 16);
    for (var i = 0; i < 100; i++) {
      original.add((row) => row
        ..set(id, i)
        ..set(score, i * 3));
    }
    original.deleteWhere(id.lt(10));
    final bytes = original.toVectored(blockRows: 20);
    final stream = VectoredStream();
    var at = 0;
    while (!stream.hasFrame) {
      stream.add(Uint8List.sublistView(bytes, at, at += 64));
    }
    final frame = stream.frame;
    final watch =
        frame.watch(detail: ChangeDetail.rows, delivery: Delivery.manual);
    final mirror = _Mirror(frame, score)..values.addAll(frame.values(score));
    final events = <FrameChange>[];
    watch.changes.listen(events.add);
    while (at < bytes.length) {
      stream.add(Uint8List.sublistView(bytes, at, min(bytes.length, at += 97)));
      watch.flush();
      await Future<void>(() {});
      events.forEach(mirror.apply);
      events.clear();
      expect(mirror.values, frame.values(score));
    }
    expect(mirror.values, original.values(score));
    watch.close();
  });
}
