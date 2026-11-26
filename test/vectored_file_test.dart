import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final id = Column.ints('id');
  final big = Column.longs('big').nullable;
  final small = Column.floats('small');
  final price = Column.doubles('price').nullable;
  final name = Column.strings('name').nullable;
  final flag = Column.bools('flag').nullable;
  final day = Column.dates('day');
  final at = Column.dateTimes('at').nullable;
  final wait = Column.durations('wait');
  final all = [id, big, small, price, name, flag, day, at, wait];

  DataFrame sample(int rows, {int chunkSize = 1024, int seed = 1}) {
    final random = Random(seed);
    T? sometimes<T>(T value) => random.nextInt(6) == 0 ? null : value;
    return DataFrame.of([
      id.of([for (var i = 0; i < rows; i++) i]),
      big.of([for (var i = 0; i < rows; i++) sometimes(i * 3000000007)]),
      small.of([for (var i = 0; i < rows; i++) i / 4]),
      price.of([
        for (var i = 0; i < rows; i++) sometimes(random.nextDouble() * 100)
      ]),
      name.of([
        for (var i = 0; i < rows; i++)
          sometimes('name ${random.nextInt(50)}${'é' * (i % 3)}')
      ]),
      flag.of([for (var i = 0; i < rows; i++) sometimes(random.nextBool())]),
      day.of([
        for (var i = 0; i < rows; i++)
          DateTime.utc(2000).add(Duration(days: i % 9000))
      ]),
      at.of([
        for (var i = 0; i < rows; i++)
          sometimes(DateTime.utc(2024).add(Duration(microseconds: i * 7919)))
      ]),
      wait.of([for (var i = 0; i < rows; i++) Duration(milliseconds: i)]),
    ], chunkSize: chunkSize);
  }

  void expectSame(DataFrame read, DataFrame original) {
    expect(read.schema.names, equals(original.schema.names));
    expect(read.length, equals(original.length));
    for (final column in all) {
      expect(read.values(column), equals(original.values(column)),
          reason: column.name);
    }
  }

  test('round-trips every kind of column, missing values and text', () {
    for (final (rows, chunkSize, blockRows) in [
      (0, 1024, 65536),
      (1, 64, 65536),
      (5000, 1024, 65536),
      (5000, 64, 300),
      (20000, 512, 4096),
    ]) {
      final original = sample(rows, chunkSize: chunkSize);
      final read = DataFrame.fromVectored(
          original.toVectored(blockRows: blockRows),
          verify: true);
      expectSame(read, original);
    }
  });

  test('writes only live rows', () {
    final original = sample(3000, chunkSize: 256);
    final random = Random(3);
    for (var i = 0; i < 700; i++) {
      original.deleteRow(random.nextInt(original.length));
    }
    for (var i = 0; i < 256; i++) {
      original.deleteRow(0); // the whole first chunk
    }
    expectSame(DataFrame.fromVectored(original.toVectored()), original);
  });

  test('tracked columns come back tracked, totals counted and following edits',
      () {
    final original = sample(10000, chunkSize: 512);
    final bytes = original.toVectored(blockRows: 2048);
    final read = DataFrame.fromVectored(bytes);
    for (final column in [id, big, small, price]) {
      final number = column as Column<num?>;
      expect(read.sum(number), equals(original.sum(number)),
          reason: column.name);
      expect(read.min<num?>(number), equals(original.min<num?>(number)),
          reason: column.name);
      expect(read.max<num?>(number), equals(original.max<num?>(number)),
          reason: column.name);
      expect(read.count(column), equals(original.count(column)),
          reason: column.name);
    }
    // the loaded totals keep following the table
    read.deleteRow(0);
    read.set(price, 5, 1e6);
    read.add((row) => row
      ..set(id, -5)
      ..set(small, 0.5)
      ..set(day, DateTime.utc(2001))
      ..set(wait, Duration.zero));
    original.deleteRow(0);
    original.set(price, 5, 1e6);
    original.add((row) => row
      ..set(id, -5)
      ..set(small, 0.5)
      ..set(day, DateTime.utc(2001))
      ..set(wait, Duration.zero));
    expect(read.sum(price), closeTo(original.sum(price)!, 1e-6));
    expect(read.max(price), equals(1e6));
    expect(read.min(id), equals(-5));
    expect(read.sum(id), equals(original.sum(id)));

    // untracked columns stay untracked
    final plain = DataFrame.of([
      id.of([1, 2, 3])
    ], tracked: const []);
    expect(DataFrame.fromVectored(plain.toVectored()).sum(id), equals(6));
  });

  test('reads a file still being written, without its footer', () {
    final original = sample(5000, chunkSize: 256);
    final bytes = original.toVectored(blockRows: 1000);
    final footer =
        ByteData.sublistView(bytes).getUint64(bytes.length - 24, Endian.little);
    final unfinished = Uint8List.sublistView(bytes, 0, footer);
    expectSame(DataFrame.fromVectored(unfinished), original);
    // a half-written last block is left for later
    final half = Uint8List.sublistView(bytes, 0, footer - 100);
    expect(DataFrame.fromVectored(half).length, lessThan(original.length));
  });

  test('checksums catch damaged blocks when asked', () {
    final bytes = sample(2000).toVectored();
    bytes[bytes.length ~/ 2] ^= 0xFF;
    expect(
        () => DataFrame.fromVectored(bytes, verify: true),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', contains('checksum'))));
    expect(() => DataFrame.fromVectored(Uint8List(10)), throwsFormatException);
  });
}
