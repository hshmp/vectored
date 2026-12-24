@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

Uint8List fixture(String name) => File('test/fixtures/$name').readAsBytesSync();

void expectSame(DataFrame a, DataFrame b) {
  expect(b.schema.toString(), a.schema.toString());
  expect(b.length, a.length);
  for (final column in a.schema) {
    expect(b.values(column), a.values(column), reason: column.name);
  }
}

void main() {
  test('every kind of column comes back as it went, across batches', () {
    final id = Column.ints('id');
    final big = Column.longs('big');
    final f = Column.floats('f');
    final d = Column.doubles('d').nullable;
    final s = Column.strings('s').nullable;
    final b = Column.bools('b').nullable;
    final day = Column.dates('day');
    final at = Column.dateTimes('at');
    final wait = Column.durations('wait');
    final frame =
        DataFrame([id, big, f, d, s, b, day, at, wait], chunkSize: 1000);
    for (var i = 0; i < 3000; i++) {
      frame.add((r) => r
        ..set(id, i)
        ..set(big, i * 3000000007)
        ..set(f, i / 4)
        ..set(d, i % 5 == 0 ? null : i / 3)
        ..set(s, i % 7 == 0 ? null : 'text-$i' * (i % 3))
        ..set(b, i % 11 == 0 ? null : i.isEven)
        ..set(day, DateTime.utc(2000).add(Duration(days: i)))
        ..set(at, DateTime.utc(2024).add(Duration(microseconds: i * 1234567)))
        ..set(wait, Duration(milliseconds: i * 1500)));
    }
    frame.deleteRow(5); // deleted rows stay behind
    for (final rows in [1, 777, 1200, 65536]) {
      expectSame(frame, DataFrame.fromArrow(frame.toArrow(batchRows: rows)));
    }
  });

  test('files read from Arrow and Parquet write back the same', () {
    for (final name in ['types.arrow', 'types_zstd.arrow']) {
      final frame = DataFrame.fromArrow(fixture(name));
      expectSame(frame, DataFrame.fromArrow(frame.toArrow()));
    }
    final parquet = DataFrame.fromParquet(fixture('types_snappy.parquet'));
    expectSame(parquet, DataFrame.fromArrow(parquet.toArrow()));
  });

  test('an empty table keeps its columns', () {
    final frame = DataFrame([Column.ints('a'), Column.strings('b').nullable]);
    final back = DataFrame.fromArrow(frame.toArrow());
    expect(back.schema.toString(), '{a: int, b: String?}');
    expect(back.length, 0);
    expect(() => frame.toArrow(batchRows: 0), throwsRangeError);
  });
}
