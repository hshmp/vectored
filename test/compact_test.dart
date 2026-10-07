import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

final n = Column.ints('n').nullable;
final ts = Column.longs('ts');
final f = Column.floats('f');
final d = Column.doubles('d').nullable;
final s = Column.strings('s').nullable;
final b = Column.bools('b');

/// One reference row per frame row, built from [i].
Map<String, Object?> _row(int i) => {
      'n': i % 5 == 0 ? null : i,
      'ts': 1700000000000 + i,
      'f': i * 0.5,
      'd': i % 7 == 0 ? null : i * 0.1,
      's': i % 3 == 0 ? null : 'row-$i',
      'b': i.isEven,
    };

void _add(DataFrame frame, int i) {
  final row = _row(i);
  frame.add((r) => r
    ..set(n, row['n'] as int?)
    ..set(ts, row['ts'] as int)
    ..set(f, row['f'] as double)
    ..set(d, row['d'] as double?)
    ..set(s, row['s'] as String?)
    ..set(b, row['b'] as bool));
}

void _expectMatches(DataFrame frame, List<Map<String, Object?>> reference) {
  expect(frame.length, equals(reference.length));
  for (final column in [n, ts, f, d, s, b]) {
    expect(frame.column(column).toList(),
        equals([for (final row in reference) row[column.name]]),
        reason: column.name);
  }
  final liveN = [for (final row in reference) row['n']].whereType<int>();
  expect(frame.sum(n), equals(liveN.fold<int>(0, (a, v) => a + v)));
  expect(frame.count(n), equals(liveN.length));
  expect(
      frame.min(ts),
      equals(reference.isEmpty
          ? null
          : reference.map((row) => row['ts'] as int).reduce(min)));
  expect(frame.mask((c) => c(b).isTrue).count,
      equals(reference.where((row) => row['b'] == true).length));
  expect(frame.filter((c) => c(s).isNull).length,
      equals(reference.where((row) => row['s'] == null).length));
}

void main() {
  test('random edits across every column type survive compaction', () {
    final random = Random(11);
    final frame = DataFrame([n, ts, f, d, s, b], chunkSize: 16);
    final reference = <Map<String, Object?>>[];
    var next = 0;
    for (var step = 0; step < 600; step++) {
      if (reference.isEmpty || random.nextInt(5) < 3) {
        _add(frame, next);
        reference.add(_row(next++));
      } else {
        final index = random.nextInt(reference.length);
        frame.deleteRow(index);
        reference.removeAt(index);
      }
      if (step % 150 == 149) {
        _expectMatches(frame, reference);
        frame.compact();
        _expectMatches(frame, reference);
        expect(frame.physicalLength, equals(reference.length));
      }
    }
  });

  test('keeps untouched chunks and bounds rebuilt ones', () {
    final x = Column.ints('x');
    final frame = DataFrame.of([
      x.of([for (var i = 0; i < 100; i++) i])
    ], chunkSize: 10);
    expect(frame.physicalChunkCount, equals(10));

    // touch only the first and last chunks
    frame.deleteRow(0);
    frame.deleteRow(frame.length - 1);
    frame.compact();

    // 8 untouched chunks kept; 9 + 9 survivors from the edges stay apart
    // because untouched chunks sit between them
    expect(frame.physicalChunkCount, equals(10));
    expect(frame.physicalLength, equals(98));
    expect(frame.column(x).toList(), equals([for (var i = 1; i < 99; i++) i]));
  });

  test('merges small neighbouring chunks up to the chunk size', () {
    final x = Column.ints('x');
    final frame = DataFrame([x], chunkSize: 8);
    // many tiny chunks: every read flushes the pending buffer
    for (var i = 0; i < 20; i++) {
      frame.add((row) => row.set(x, i));
      expect(frame.length, equals(i + 1));
      frame.column(x).toList();
    }
    expect(frame.physicalChunkCount, equals(20));
    frame.compact();
    expect(frame.physicalChunkCount, equals(3));
    expect(frame.column(x).toList(), equals([for (var i = 0; i < 20; i++) i]));
  });

  test('compacting one frame leaves frames sharing its chunks alone', () {
    final x = Column.ints('x');
    final frame = DataFrame.of([
      x.of([1, 2, 3, 4])
    ], chunkSize: 2);
    final shared = frame.concat(DataFrame.of([
      x.of([5])
    ]));
    frame.deleteRow(1);
    frame.compact();
    expect(frame.column(x).toList(), equals([1, 3, 4]));
    expect(shared.column(x).toList(), equals([1, 2, 3, 4, 5]));
  });
}
