@TestOn('vm')
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final id = Column.ints('id');
  final price = Column.doubles('price').nullable;
  final word = Column.strings('word');
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('vctr_sync'));
  tearDown(() => dir.deleteSync(recursive: true));

  List<List<Object?>> rowsOf(DataFrame frame) => [
        for (var row = 0; row < frame.length; row++)
          [for (final column in frame.schema) frame.get(column, row)],
      ];

  DataFrame sample(int rows) {
    final frame = DataFrame([id, price, word], chunkSize: 64);
    for (var i = 0; i < rows; i++) {
      frame.add((row) => row
        ..set(id, i)
        ..set(price, i % 7 == 0 ? null : i * 0.5)
        ..set(word, 'w${i % 13}'));
    }
    return frame;
  }

  test('streams and followers take saved edits, deletes and adds', () {
    final path = '${dir.path}/table.vctr';
    File(path).writeAsBytesSync(sample(500).toVectored(blockRows: 128));
    final table = VectoredFile.open(path);
    final stream = VectoredStream();
    var fed = 0;
    void feed() {
      final bytes = File(path).readAsBytesSync();
      while (fed < bytes.length) {
        final end = min(bytes.length, fed + 333);
        stream.add(Uint8List.sublistView(bytes, fed, end));
        fed = end;
      }
    }

    feed();
    final follower = VectoredFile.follow(path);
    // what is built on the streamed table keeps up with every save
    final streamed = stream.frame;
    final total = price.sum();
    streamed.track(total);
    streamed.compute(total);
    final byPrice = streamed.index(price)..ordered();
    final watch =
        streamed.watch(detail: ChangeDetail.rows, delivery: Delivery.manual);
    final mirror = rowsOf(streamed);
    final changes = <FrameChange>[];
    watch.changes.listen(changes.add);

    // undo brings deleted rows back, edited, which saves then carry
    final history = table.history(limit: 100);
    final random = Random(4);
    var next = 1000;
    for (var save = 0; save < 25; save++) {
      for (var step = 0; step < 12; step++) {
        final length = table.length;
        switch (random.nextInt(11)) {
          case 9:
            history.undo();
          case 10:
            history.redo();
          case 0 || 1 when length > 0:
            table.deleteRow(random.nextInt(length));
          case 2 || 3 when length > 0:
            table.set(price, random.nextInt(length),
                random.nextInt(5) == 0 ? null : random.nextDouble());
          case 4 when length > 0:
            table.set(word, random.nextInt(length), 'e$save');
          case 5 || 6:
            final n = next++;
            table.add((row) => row
              ..set(id, n)
              ..set(price, n.toDouble())
              ..set(word, 'new'));
          case 7:
            table.deleteWhere(id.lt(random.nextInt(60)));
          case 8 when save % 9 == 8:
            table.compact(); // every chunk written again
        }
      }
      table.saveChanges();
      feed();
      follower.refresh();
      final expected =
          rowsOf(DataFrame.fromVectored(File(path).readAsBytesSync()));
      expect(rowsOf(stream.frame), expected, reason: 'stream, save $save');
      expect(rowsOf(follower.frame), expected, reason: 'follower, save $save');
      expect(
          streamed.compute(total),
          closeTo(
              DataFrame.of([
                price.of([for (final r in expected) r[1] as double?])
              ]).sum(price),
              1e-9),
          reason: 'total, save $save');
      expect(
          byPrice.ordered().column(id).toList(),
          streamed
              .sort([price.asc])
              .filter(price.isNotNull)
              .column(id)
              .toList(),
          reason: 'index, save $save');
    }
    // the watch's steps rebuild the same rows
    watch.flush();
    return Future(() {
      for (final change in changes) {
        for (final step in change.steps!) {
          switch (step) {
            case RowsAdded(:final at, :final count):
              mirror.insertAll(at, List.generate(count, (_) => <Object?>[]));
            case RowsRemoved(:final at, :final count):
              mirror.removeRange(at, at + count);
            case RowEdited(:final at):
              mirror[at] = [];
          }
        }
      }
      final rows = rowsOf(streamed);
      expect(mirror.length, rows.length);
      for (var i = 0; i < rows.length; i++) {
        if (mirror[i].isEmpty) mirror[i] = rows[i];
      }
      expect(mirror, rows);
    });
  });

  test('rows brought back by undo come back with their latest values', () {
    final path = '${dir.path}/undo.vctr';
    File(path).writeAsBytesSync(sample(100).toVectored(blockRows: 64));
    final table = VectoredFile.open(path);
    final history = table.history(limit: 10);
    final stream = VectoredStream();
    var fed = 0;
    final follower = VectoredFile.follow(path);
    void sync() {
      final bytes = File(path).readAsBytesSync();
      stream.add(Uint8List.sublistView(bytes, fed));
      fed = bytes.length;
      follower.refresh();
      final expected =
          rowsOf(DataFrame.fromVectored(File(path).readAsBytesSync()));
      expect(rowsOf(stream.frame), expected);
      expect(rowsOf(follower.frame), expected);
    }

    sync();
    final total = price.sum();
    stream.frame.track(total);
    stream.frame.compute(total);
    void totalMatches() => expect(
        stream.frame.compute(total),
        closeTo(DataFrame.fromVectored(File(path).readAsBytesSync()).sum(price),
            1e-9));

    table.deleteRow(3); // id 3
    table.saveChanges();
    sync();
    // back, edited and deleted again: its chunk is written again with the
    // row deleted and a new value
    history.undo();
    table.set(price, 3, 99.0);
    table.deleteRow(3);
    table.saveChanges();
    sync();
    totalMatches();
    // back for good: only the deleted rows change
    history.undo();
    table.saveChanges();
    sync();
    totalMatches();
    expect(stream.frame.get(price, 3), 99.0);
    // back in a chunk written again for another edit
    table.deleteRow(5); // id 5
    table.saveChanges();
    sync();
    history.undo();
    table.set(price, 6, 1.25);
    table.saveChanges();
    sync();
    totalMatches();
  });

  test('spatial indexes find rows that arrive deleted and come back once', () {
    final x = Column.doubles('x');
    final y = Column.doubles('y');
    final original = DataFrame([id, x, y], chunkSize: 16);
    final bytes = original.toVectored();
    final file = '${dir.path}/spatial.vctr';
    File(file).writeAsBytesSync(bytes);
    final table = VectoredFile.open(file);
    final history = table.history(limit: 10);
    final stream = VectoredStream();
    var fed = 0;
    void sync() {
      final now = File(file).readAsBytesSync();
      stream.add(Uint8List.sublistView(now, fed));
      fed = now.length;
    }

    sync();
    final grid = stream.frame.gridIndex(x, y, cell: 2);
    final tree = stream.frame.pointIndex([x, y]);
    grid.within([0, 0], [0, 0]);
    tree.within([0, 0], [0, 0]);
    // new rows saved with one deleted: they reach the stream as a block
    // with a delete record
    for (var i = 0; i < 5; i++) {
      table.add((row) => row
        ..set(id, i)
        ..set(x, i.toDouble())
        ..set(y, 0.0));
    }
    table.deleteRow(2);
    table.saveChanges();
    sync();
    expect(grid.within([0, 0], [9, 9]).column(id).toList(), [0, 1, 3, 4]);
    expect(tree.within([0, 0], [9, 9]).column(id).toList(), [0, 1, 3, 4]);
    history.undo();
    table.saveChanges();
    sync();
    expect(grid.within([0, 0], [9, 9]).column(id).toList(), [0, 1, 2, 3, 4]);
    expect(tree.within([0, 0], [9, 9]).column(id).toList(), [0, 1, 2, 3, 4]);
  });

  test('a stream of a file without saved changes is unchanged', () {
    final bytes = sample(300).toVectored(blockRows: 100);
    final stream = VectoredStream()..add(bytes);
    expect(stream.isFinished, isTrue);
    expect(rowsOf(stream.frame), rowsOf(DataFrame.fromVectored(bytes)));
  });
}
