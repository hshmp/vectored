import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final id = Column.ints('id');
  final qty = Column.ints('qty').nullable;
  final tag = Column.strings('tag');

  DataFrame table() => DataFrame([id, qty, tag], chunkSize: 4);

  void addRow(DataFrame frame, int n, [int? amount, String text = 'x']) =>
      frame.add((row) => row
        ..set(id, n)
        ..set(qty, amount)
        ..set(tag, text));

  test('a required rule refuses adds, edits and batches that break it', () {
    final frame = table();
    for (var n = 0; n < 5; n++) {
      addRow(frame, n, n);
    }
    final rule = frame.require(qty.gte(0), name: 'quantity is never negative');
    expect(frame.constraints, [rule]);
    expect(
        () => addRow(frame, 9, -1),
        throwsA(isA<ConstraintViolation>()
            .having((e) => e.constraint, 'constraint', rule)
            .having((e) => e.message, 'message',
                'The new row breaks quantity is never negative')));
    expect(() => frame.set(qty, 2, -5), throwsA(isA<ConstraintViolation>()));
    expect(
        () => frame.update(
            3,
            (row) => row
              ..set(qty, -1)
              ..set(tag, 'y')),
        throwsA(isA<ConstraintViolation>()));
    // nothing changed, totals included
    expect(frame.values(qty), [0, 1, 2, 3, 4]);
    expect(frame.values(tag), ['x', 'x', 'x', 'x', 'x']);
    expect(frame.sum(qty), 10);
    // a missing value fails a comparison unless the rule allows it
    expect(() => addRow(frame, 9), throwsA(isA<ConstraintViolation>()));
    rule.drop();
    expect(rule.isDropped, isTrue);
    frame.require(qty.isNull | qty.gte(0));
    addRow(frame, 9);
    expect(frame.length, 6);
  });

  test('a rule the rows already break is not added', () {
    final frame = table();
    addRow(frame, 0, 1);
    addRow(frame, 1, -1);
    frame.deleteRow(0);
    expect(
        () => frame.require(qty.gt(0), name: 'positive'),
        throwsA(isA<ConstraintViolation>()
            .having((e) => e.message, 'message', 'Row 0 breaks positive')));
    expect(frame.constraints, isEmpty);
    // deleted rows don't count
    frame.deleteRow(0);
    frame.require(qty.gt(0)).drop();
    addRow(frame, 2, 1);
    addRow(frame, 2, 1);
    expect(() => frame.unique([id]), throwsA(isA<ConstraintViolation>()));
    expect(frame.constraints, isEmpty);
  });

  test('unique keys refuse repeats, and free up when rows go', () {
    final frame = table();
    for (var n = 0; n < 4; n++) {
      addRow(frame, n);
    }
    frame.unique([id]);
    expect(
        () => addRow(frame, 2),
        throwsA(isA<ConstraintViolation>().having(
            (e) => e.message, 'message', 'The new row repeats the key (id)')));
    expect(frame.length, 4);
    frame.deleteRow(2); // id 2
    addRow(frame, 2);
    // editing to a taken key is refused; other columns of the row are fine
    expect(() => frame.set(id, 0, 3), throwsA(isA<ConstraintViolation>()));
    frame.set(id, 0, 0);
    frame.set(tag, 0, 'y');
    frame.set(id, 0, 10);
    addRow(frame, 0);
    expect(frame.values(id), [10, 1, 3, 2, 0]);
  });

  test('keys of several columns, missing parts and bytes', () {
    final key = Column.bytes('key');
    final part = Column.ints('part').nullable;
    final frame = DataFrame([key, part]);
    void put(List<int> bytes, int? n) => frame.add((row) => row
      ..set(key, Uint8List.fromList(bytes))
      ..set(part, n));
    frame.unique([key, part]);
    put([1, 2], 1);
    put([1, 2], 2);
    put([1, 3], 1);
    expect(() => put([1, 2], 1), throwsA(isA<ConstraintViolation>()));
    // a key with a missing part never clashes
    put([1, 2], null);
    put([1, 2], null);
    expect(frame.length, 5);
    // bytes compare by content: [1, 2] repeats on its own
    expect(() => frame.unique([key]), throwsA(isA<ConstraintViolation>()));
  });

  test('random changes refuse exactly the repeated keys', () {
    final random = Random(5);
    final frame = table();
    final history = frame.history(limit: 1000);
    frame.unique([id]);
    for (var round = 0; round < 3000; round++) {
      final live = frame.values(id).toSet();
      final length = frame.length;
      switch (random.nextInt(10)) {
        case 0 || 1 || 2 || 3:
          final n = random.nextInt(40);
          if (live.contains(n)) {
            expect(() => addRow(frame, n), throwsA(isA<ConstraintViolation>()),
                reason: 'round $round');
          } else {
            addRow(frame, n);
          }
        case 4 when length > 0:
          frame.deleteRow(random.nextInt(length));
        case 5 when length > 0:
          final row = random.nextInt(length);
          final n = random.nextInt(40);
          if (live.contains(n) && frame.get(id, row) != n) {
            expect(() => frame.set(id, row, n),
                throwsA(isA<ConstraintViolation>()),
                reason: 'round $round');
          } else {
            frame.set(id, row, n);
          }
        case 6:
          history.undo();
        case 7:
          history.redo();
        case 8 when round % 40 == 0:
          frame.compact(); // clears the history
        case 9:
          frame.deleteWhere(id.gt(30 + random.nextInt(10)));
      }
      final ids = frame.values(id);
      expect(ids.toSet().length, ids.length, reason: 'round $round');
    }
  });

  test('undo puts keys back as they were', () {
    final frame = table();
    frame.unique([id]);
    final history = frame.history(limit: 10);
    addRow(frame, 1);
    frame.set(id, 0, 5);
    history.undo();
    expect(frame.values(id), [1]);
    expect(() => addRow(frame, 1), throwsA(isA<ConstraintViolation>()));
    addRow(frame, 5);
    expect(frame.values(id), [1, 5]);
  });

  test('a window frees the keys of rows it lets go of', () {
    final frame = table()..keepLast(2);
    frame.unique([id]);
    addRow(frame, 1);
    addRow(frame, 2);
    addRow(frame, 3);
    expect(frame.values(id), [2, 3]);
    addRow(frame, 1);
    expect(frame.values(id), [3, 1]);
  });

  test('a streamed batch that breaks a rule adds nothing', () async {
    final frame = table();
    frame.unique([id]);
    frame.require(qty.gte(0));
    await frame.addCsv(Stream.value(utf8.encode('id,qty,tag\n1,1,a\n2,2,b\n')));
    for (final bad in ['3,1,c\n3,1,d\n', '2,1,c\n', '4,-1,c\n']) {
      await expectLater(
          frame.addCsv(Stream.value(utf8.encode('id,qty,tag\n$bad'))),
          throwsA(isA<ConstraintViolation>()),
          reason: bad);
    }
    expect(frame.values(id), [1, 2]);
    await frame.addCsv(Stream.value(utf8.encode('id,qty,tag\n3,3,c\n')));
    expect(frame.values(id), [1, 2, 3]);
  });

  test('references to another table, checked as this one changes', () {
    final customers = DataFrame.of([
      id.of([1, 2])
    ]);
    final customer = Column.ints('customer');
    final orders = DataFrame([customer]);
    orders.require(customer.foundIn(customers, id), name: 'known customer');
    orders.add((row) => row.set(customer, 2));
    expect(() => orders.add((row) => row.set(customer, 3)),
        throwsA(isA<ConstraintViolation>()));
    customers.add((row) => row.set(id, 3));
    orders.add((row) => row.set(customer, 3));
    expect(orders.values(customer), [2, 3]);
  });

  test('rules go with their columns, and changing rules clears history', () {
    final frame = table();
    addRow(frame, 1, 1);
    final history = frame.history(limit: 10);
    frame.deleteRow(0);
    final byQty = frame.require(qty.gte(0));
    final byTag = frame.unique([tag]);
    expect(history.canUndo, isFalse);
    frame.removeColumn(qty);
    expect(byQty.isDropped, isTrue);
    expect(frame.constraints, [byTag]);
    frame.add((row) => row
      ..set(id, 2)
      ..set(tag, 'a'));
    expect(
        () => frame.add((row) => row
          ..set(id, 3)
          ..set(tag, 'a')),
        throwsA(isA<ConstraintViolation>()));
  });
}
