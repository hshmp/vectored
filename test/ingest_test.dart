import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

/// [bytes] delivered in pieces whose sizes come from [sizes], repeating.
Stream<List<int>> piecesOf(List<int> bytes, List<int> sizes) async* {
  var at = 0;
  var k = 0;
  while (at < bytes.length) {
    final size = min(sizes[k++ % sizes.length], bytes.length - at);
    yield bytes.sublist(at, at + size);
    at += size;
  }
}

void main() {
  final id = Column.ints('id');
  final note = Column.strings('note').nullable;
  final amount = Column.doubles('amount').nullable;
  final columns = [id, note, amount];

  List<List<Object?>> rowsOf(DataFrame frame) => [
        for (var row = 0; row < frame.length; row++)
          [for (final column in frame.schema) frame.get(column, row)],
      ];

  final csv = utf8.encode('\uFEFFid,skip,note,amount\r\n'
      '1,x,plain,1.5\r\n'
      '2,x,"with, comma",\r\n'
      '3,x,"two\nlines",2.25\r\n'
      '4,x,"a ""quoted"" word",-3\r\n'
      '5,x,,4\r\n'
      '6,x,last,7.5');

  test('CSV split anywhere reads the same as all at once', () async {
    final whole = DataFrame.fromCsv(Uint8List.fromList(csv), columns);
    final random = Random(3);
    final splits = [
      [1],
      [2],
      [3],
      [7],
      [csv.length],
      for (var i = 0; i < 20; i++)
        [for (var j = 0; j < 5; j++) 1 + random.nextInt(20)],
    ];
    for (final sizes in splits) {
      final frame = DataFrame(columns, chunkSize: 4);
      final added = await frame.addCsv(piecesOf(csv, sizes));
      expect(added, 6, reason: '$sizes');
      expect(rowsOf(frame), rowsOf(whole), reason: '$sizes');
    }
  });

  test('CSV without a header takes the fields in order', () async {
    final frame = DataFrame(columns);
    final added = await frame.addCsv(piecesOf(utf8.encode('1;a;2\n2;;\n'), [3]),
        header: false, separator: ';');
    expect(added, 2);
    expect(rowsOf(frame), [
      [1, 'a', 2.0],
      [2, null, null],
    ]);
  });

  test('JSON Lines split anywhere reads the same as all at once', () async {
    final lines = utf8.encode('{"id": 1, "note": "a\\nb", "amount": 1.5}\n'
        '{"id": 2}\n'
        '\n'
        '{"id": 3, "note": "{\\"x\\": 1}", "amount": -2}');
    final whole = DataFrame.fromJson(Uint8List.fromList(lines), columns);
    for (final size in [1, 2, 5, 13, lines.length]) {
      final frame = DataFrame(columns);
      expect(await frame.addJsonLines(piecesOf(lines, [size])), 3);
      expect(rowsOf(frame), rowsOf(whole), reason: 'pieces of $size');
    }
  });

  test('each piece is one change, one undo step, and totals follow', () async {
    final frame = DataFrame(columns, chunkSize: 2);
    final total = amount.sum();
    frame.track(total);
    frame.compute(total);
    frame.add((row) => row
      ..set(id, 0)
      ..set(amount, 100.0));
    final history = frame.history(limit: 10);
    final watch =
        frame.watch(detail: ChangeDetail.rows, delivery: Delivery.eachChange);
    final changes = <FrameChange>[];
    watch.changes.listen(changes.add);
    final source = StreamController<List<int>>();
    final done = frame.addCsv(source.stream);
    source.add(utf8.encode('id,note,amount\n1,,1\n2,,2\n3,,'));
    source.add(utf8.encode('3\n4,,4\n5,,5\n6,,6\n'));
    await source.close();
    expect(await done, 6);
    await pumpEventQueue();
    expect(frame.values(id), [0, 1, 2, 3, 4, 5, 6]);
    expect(frame.compute(total), 121.0);
    expect(changes.map((change) => change.steps), [
      [const RowsAdded(1, 2)],
      [const RowsAdded(3, 4)],
    ]);
    history.undo();
    expect(frame.values(id), [0, 1, 2]);
    expect(frame.compute(total), 103.0);
  });

  test('a window keeps the newest rows as batches arrive', () async {
    final frame = DataFrame(columns, chunkSize: 4)..keepLast(3);
    final rows = [for (var i = 0; i < 20; i++) '$i,,$i\n'].join();
    await frame.addCsv(piecesOf(utf8.encode(rows), [9]), header: false);
    expect(frame.values(id), [17, 18, 19]);
    expect(frame.sum(amount), 54.0);
  });

  test('a bad record fails its batch only', () async {
    final frame = DataFrame(columns);
    final source = StreamController<List<int>>();
    final done = frame.addCsv(source.stream);
    source.add(utf8.encode('id,note,amount\n1,,1\n2,,2\n'));
    await pumpEventQueue();
    source.add(utf8.encode('3,,3\nfour,,4\n'));
    await expectLater(done, throwsFormatException);
    expect(frame.values(id), [1, 2]);
    expect(source.hasListener, isFalse);
  });

  test('a source of only a header adds nothing', () async {
    final frame = DataFrame(columns);
    expect(await frame.addCsv(piecesOf(utf8.encode('id,note\n'), [2])), 0);
    expect(await frame.addCsv(const Stream.empty()), 0);
    expect(await frame.addJsonLines(Stream.value(utf8.encode('\n \n'))), 0);
    expect(frame.length, 0);
  });
}
