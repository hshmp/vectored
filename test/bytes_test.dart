@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

Uint8List b(List<int> values) => Uint8List.fromList(values);

void main() {
  final key = Column.bytes('key').nullable;
  final n = Column.ints('n');

  test('bytes filter, group, join, sort and round-trip by content', () {
    final frame = DataFrame.of([
      key.of([
        b([2]),
        b([1, 0]),
        null,
        b([1]),
        b([2]),
        b([])
      ]),
      n.of([1, 2, 3, 4, 5, 6]),
    ]);
    // a different list with the same bytes still matches
    expect(frame.filter(key.eq(b([2]))).values(n), [1, 5]);
    expect(
        frame
            .filter(key.isIn({
              b([1]),
              b([])
            }))
            .values(n),
        [4, 6]);
    expect(frame.sort([key.asc]).values(n), [6, 4, 2, 1, 5, 3]);
    final total = n.sum();
    final totals = frame.groupBy([key]).agg([total]);
    expect(totals.length, 5);
    expect(totals.filter(key.eq(b([2]))).values(total.column), [6]);
    final names = DataFrame.of([
      key.of([
        b([1, 0]),
        b([2])
      ]),
      Column.strings('name').of(['ten', 'two']),
    ]);
    expect(
        frame.join(names,
            on: [key]).sort([n.asc]).values(Column.strings('name').nullable),
        ['two', 'ten', null, null, 'two', null]);
    // stored values are copies: changing the list later changes nothing
    final source = b([9, 9]);
    final copy = DataFrame.of([
      key.of([source])
    ]);
    source[0] = 0;
    expect(copy.get(key, 0), [9, 9]);
    for (final again in [
      DataFrame.fromArrow(frame.toArrow()),
      DataFrame.fromVectored(frame.toVectored()),
    ]) {
      expect(again.values(key), frame.values(key));
      expect(again.schema.first.kind, ColumnKind.bytes);
    }
    expect(() => DataFrame.fromCsv(b('key\n1\n'.codeUnits), [key]),
        throwsA(isA<ArgumentError>()));
  });

  test('bytes cells are added, edited, deleted and indexed by content', () {
    final frame = DataFrame([key, n]);
    for (var i = 0; i < 40; i++) {
      frame.add((row) => row
        ..set(key, i % 6 == 0 ? null : b([i % 5, i]))
        ..set(n, i));
    }
    final byKey = frame.index(key);
    frame.update(3, (row) => row.set(key, b([9])));
    expect(frame.get(key, 3), [9]);
    expect(frame.deleteWhere(key.eq(b([4, 4]))), 1);
    expect(frame.length, 39);
    expect(byKey.highest(1).materialize().values(key), [
      [9]
    ]);
    expect(byKey.between(b([1]), b([1, 255])).materialize().values(n),
        [1, 11, 16, 21, 26, 31]);
    final both = frame.concat(frame);
    expect(both.filter(key.eq(b([9]))).length, 2);
  });

  test('a .vctr file with bytes opens, takes edits and saves them', () {
    final dir = Directory.systemTemp.createTempSync('bytes');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/blobs.vctr';
    final frame = DataFrame.of([
      key.of([
        b([1, 2, 3]),
        null,
        b([])
      ]),
      n.of([1, 2, 3]),
    ]);
    File(path).writeAsBytesSync(frame.toVectored());
    final opened = VectoredFile.open(path);
    expect(opened.values(key), [
      [1, 2, 3],
      null,
      <int>[],
    ]);
    opened.add((row) => row
      ..set(key, b([255, 0]))
      ..set(n, 4));
    opened.update(1, (row) => row.set(key, b([7])));
    opened.saveChanges();
    final again = DataFrame.fromVectored(File(path).readAsBytesSync());
    expect(again.values(key), [
      [1, 2, 3],
      [7],
      <int>[],
      [255, 0],
    ]);
  });
}
