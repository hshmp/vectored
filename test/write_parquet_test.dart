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
  test('every kind of column comes back as it went, across row groups', () {
    final id = Column.ints('id');
    final big = Column.longs('big').nullable;
    final f = Column.floats('f');
    final d = Column.doubles('d').nullable;
    final s = Column.strings('s').nullable;
    final b = Column.bools('b').nullable;
    final flag = Column.bools('flag');
    final raw = Column.bytes('raw').nullable;
    final day = Column.dates('day');
    final at = Column.dateTimes('at').nullable;
    final wait = Column.durations('wait');
    // chunks of 7 rows, so flags and levels run across chunk edges
    final frame = DataFrame([id, big, f, d, s, b, flag, raw, day, at, wait],
        chunkSize: 7);
    for (var i = 0; i < 3000; i++) {
      frame.add((r) => r
        ..set(id, i - 1500)
        ..set(big, i % 3 == 0 ? null : i * 3000000007)
        ..set(f, i / 4)
        ..set(d, i % 5 == 0 ? null : i / 3)
        ..set(s, i % 7 == 0 ? null : 'text-$i é' * (i % 3))
        ..set(b, i % 11 == 0 ? null : i.isEven)
        ..set(flag, i % 3 == 1)
        ..set(raw, i % 4 == 0 ? null : Uint8List.fromList([i & 255, 0, 255]))
        ..set(day, DateTime.utc(2000).add(Duration(days: i)))
        ..set(
            at,
            i % 9 == 0
                ? null
                : DateTime.utc(2024).add(Duration(microseconds: i * 1234567)))
        ..set(wait, Duration(milliseconds: i * 1500)));
    }
    frame.deleteRow(5); // deleted rows stay behind
    frame.deleteWhere(id.lt(-1400));
    for (final rows in [1, 100, 777, 1 << 20]) {
      expectSame(
          frame, DataFrame.fromParquet(frame.toParquet(rowGroupRows: rows)));
    }
  });

  test('long row groups split into pages', () {
    final n = Column.ints('n').nullable;
    final on = Column.bools('on');
    final frame = DataFrame([n, on], chunkSize: 1000);
    for (var i = 0; i < 150000; i++) {
      frame.add((r) => r
        ..set(n, i % 13 == 0 ? null : i)
        ..set(on, i % 5 == 0));
    }
    expectSame(frame, DataFrame.fromParquet(frame.toParquet()));
  });

  test('files read from Parquet and Arrow write back the same', () {
    for (final name in [
      'types_snappy.parquet',
      'types_v1.parquet',
      'duckdb_v1.parquet',
      'duckdb_v2.parquet',
    ]) {
      final frame = DataFrame.fromParquet(fixture(name));
      expectSame(frame, DataFrame.fromParquet(frame.toParquet()));
    }
    final arrow = DataFrame.fromArrow(fixture('types.arrow'));
    expectSame(arrow, DataFrame.fromParquet(arrow.toParquet()));
  });

  test('an empty table keeps its columns', () {
    final frame = DataFrame([Column.ints('a'), Column.strings('b').nullable]);
    final back = DataFrame.fromParquet(frame.toParquet());
    expect(back.schema.toString(), '{a: int, b: String?}');
    expect(back.length, 0);
    expect(() => frame.toParquet(rowGroupRows: 0), throwsRangeError);
  });

  test('a file written to disk reads back', () {
    final dir = Directory.systemTemp.createTempSync('vectored_parquet');
    addTearDown(() => dir.deleteSync(recursive: true));
    final name = Column.strings('name');
    final frame = DataFrame([name])
      ..add((r) => r.set(name, 'ada'))
      ..add((r) => r.set(name, 'grace'));
    final file = File('${dir.path}/people.parquet')
      ..writeAsBytesSync(frame.toParquet());
    expectSame(frame, DataFrame.fromParquet(file.readAsBytesSync()));
  }, testOn: 'vm');
}
