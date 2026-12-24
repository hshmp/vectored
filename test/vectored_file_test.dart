@TestOn('vm')
library;

import 'dart:io';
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
    for (final Column<num?> number in [id, big, small, price]) {
      expect(read.sum(number), equals(original.sum(number)),
          reason: number.name);
      expect(read.min<num?>(number), equals(original.min<num?>(number)),
          reason: number.name);
      expect(read.max<num?>(number), equals(original.max<num?>(number)),
          reason: number.name);
      expect(read.count(number), equals(original.count(number)),
          reason: number.name);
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
    expect(read.sum(price), closeTo(original.sum(price), 1e-6));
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

  test('maps files in place, and edits never reach them', () {
    final dir = Directory.systemTemp.createTempSync('vctr');
    try {
      final path = '${dir.path}/table.vctr';
      final original = sample(30000, chunkSize: 512);
      File(path).writeAsBytesSync(original.toVectored(blockRows: 4096));
      final mapped = VectoredFile.open(path, verify: true);
      expectSame(mapped, original);
      expect(mapped.sum(id), equals(original.sum(id)));
      mapped.set(id, 0, -1);
      mapped.deleteRow(1);
      expect(mapped.values(id).take(2), equals([-1, 2]));
      // the file still holds what was written
      expectSame(VectoredFile.open(path), original);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  group('saving changes', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('vctr'));
    tearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // a mapped file stays until the mapping is collected
      }
    });

    /// [frame]'s rows as plain values, for comparing tables.
    List<List<Object?>> rowsOf(DataFrame frame) => [
          for (final column in all) frame.values(column),
        ];

    test('appends only what changed, and reads back the same table', () {
      final path = '${dir.path}/saved.vctr';
      File(path).writeAsBytesSync(
          sample(6000, chunkSize: 256).toVectored(blockRows: 1024));
      final before = File(path).lengthSync();
      final table = VectoredFile.open(path);
      final random = Random(8);
      // edit a few cells, delete rows across chunks, add rows
      // edits in the first two chunks; deletes everywhere
      for (var i = 0; i < 20; i++) {
        table.set(price, random.nextInt(500), i * 1.5);
      }
      for (var i = 0; i < 300; i++) {
        table.deleteRow(random.nextInt(table.length));
      }
      table.add((row) => row
        ..set(id, -1)
        ..set(small, 0.25)
        ..set(day, DateTime.utc(2030))
        ..set(wait, Duration.zero));
      table.saveChanges();
      // far smaller than writing the table again
      expect(File(path).lengthSync() - before, lessThan(before ~/ 2));

      final read = VectoredFile.open(path, verify: true);
      expect(rowsOf(read), equals(rowsOf(table)));
      expect(read.length, equals(table.length));
      for (final Column<num?> number in [id, big, small, price]) {
        expect(read.sum(number), equals(table.sum(number)),
            reason: number.name);
        expect(read.min<num?>(number), equals(table.min<num?>(number)),
            reason: number.name);
        expect(read.max<num?>(number), equals(table.max<num?>(number)),
            reason: number.name);
      }
      // bytes read whole agree with the mapping
      expect(rowsOf(DataFrame.fromVectored(File(path).readAsBytesSync())),
          equals(rowsOf(table)));
    });

    test('saving again appends again, and compact rewrites without the rest',
        () {
      final path = '${dir.path}/twice.vctr';
      File(path).writeAsBytesSync(sample(4000, chunkSize: 128).toVectored());
      final table = VectoredFile.open(path);
      final random = Random(9);
      for (var round = 0; round < 3; round++) {
        for (var i = 0; i < 50; i++) {
          table.deleteRow(random.nextInt(table.length));
        }
        table.set(id, random.nextInt(table.length), 10000 + round);
        table.saveChanges();
        expect(rowsOf(VectoredFile.open(path, verify: true)),
            equals(rowsOf(table)),
            reason: 'round $round');
      }
      // nothing changed: saving writes only a footer
      final size = File(path).lengthSync();
      table.saveChanges();
      expect(File(path).lengthSync() - size, lessThan(4096));

      // compact a copy, since this process still maps the original
      final copy = '${dir.path}/copy.vctr';
      File(path).copySync(copy);
      VectoredFile.compact(copy);
      expect(File(copy).lengthSync(), lessThan(File(path).lengthSync()));
      final compacted =
          DataFrame.fromVectored(File(copy).readAsBytesSync(), verify: true);
      expect(rowsOf(compacted), equals(rowsOf(table)));
      expect(compacted.deletedCount, equals(0));
    });

    test('followers and appending writers see past saved changes', () {
      final path = '${dir.path}/mixed.vctr';
      final writer = VectoredWriter.create(path, all, chunkSize: 256);
      writer.add(sample(1000, chunkSize: 256, seed: 1));
      writer.close();
      final follower = VectoredFile.follow(path);
      expect(follower.frame.length, equals(1000));

      final table = VectoredFile.open(path);
      table.deleteRow(0);
      table.set(id, 5, -5);
      table.saveChanges();
      // a follower reads blocks in order, so saved changes pass it by
      expect(follower.refresh(), equals(0));

      final more = sample(500, chunkSize: 256, seed: 2);
      VectoredWriter.append(path)
        ..add(more)
        ..close();
      expect(follower.refresh(), equals(500));
      // the manifest keeps the saved changes and the appended rows
      final read = VectoredFile.open(path, verify: true);
      expect(read.length, equals(1499));
      expect(read.values(id).take(6).toList(), equals([1, 2, 3, 4, 5, -5]));
      expect(read.values(name).skip(999).toList(), equals(more.values(name)));
    });

    test('only tables opened from a file save, and only with the same columns',
        () {
      expect(() => sample(10).saveChanges(), throwsStateError);
      final path = '${dir.path}/columns.vctr';
      File(path).writeAsBytesSync(sample(100).toVectored());
      final table = VectoredFile.open(path)..addColumn(Column.ints('extra'), 1);
      expect(table.saveChanges, throwsStateError);
    });
  });

  group('streaming', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('vctr'));
    tearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // a mapped file stays until the mapping is collected
      }
    });

    test('a stream builds the table from bytes as they arrive', () {
      final original = sample(9000, chunkSize: 256);
      final bytes = original.toVectored(blockRows: 1000);
      final random = Random(5);
      final stream = VectoredStream();
      var at = 0;
      var seen = 0;
      while (at < bytes.length) {
        final next = min(bytes.length, at + 1 + random.nextInt(9000));
        stream.add(Uint8List.sublistView(bytes, at, next));
        at = next;
        if (stream.hasFrame) {
          expect(stream.frame.length, greaterThanOrEqualTo(seen));
          seen = stream.frame.length;
        }
      }
      expect(stream.isFinished, isTrue);
      expectSame(stream.frame, original);
      expect(stream.frame.sum(id), equals(original.sum(id)));
    });

    test('a follower keeps up with a writer, indexes and totals included', () {
      final path = '${dir.path}/live.vctr';
      final writer = VectoredWriter.create(path, all, chunkSize: 256);
      final follower = VectoredFile.follow(path);
      expect(follower.hasFrame, isTrue);
      expect(follower.frame.length, equals(0));
      final byId = follower.frame.index(id);
      final batches = [
        for (var b = 0; b < 4; b++) sample(1500, chunkSize: 256, seed: b)
      ];
      var total = 0;
      for (final batch in batches) {
        writer.add(batch, blockRows: 700);
        total += batch.length;
        expect(follower.refresh(), equals(batch.length));
        expect(follower.frame.length, equals(total));
        expect(byId.highest(1).column(id).single, equals(1499));
      }
      expect(follower.refresh(), equals(0));
      writer.close();
      expect(follower.refresh(), equals(0));
      final whole =
          DataFrame.fromVectored(File(path).readAsBytesSync(), verify: true);
      expect(whole.length, equals(total));
      expect(whole.sum(id), equals(4 * (1499 * 1500 ~/ 2)));
      expect(follower.frame.sum(id), equals(whole.sum(id)));
      expect(follower.frame.values(name), equals(whole.values(name)));
    });

    test('half-written blocks wait until they are whole', () {
      final path = '${dir.path}/half.vctr';
      VectoredWriter.create(path, all).close();
      final finished = File(path).readAsBytesSync();
      final block = sample(500).toVectored();
      final header = ByteData.sublistView(block).getUint32(8, Endian.little);
      final footer = ByteData.sublistView(block)
          .getUint64(block.length - 24, Endian.little);
      final body = Uint8List.sublistView(block, header, footer);
      // the file without its footer, then half a block
      final head = ByteData.sublistView(finished).getUint32(8, Endian.little);
      File(path).writeAsBytesSync(Uint8List.sublistView(finished, 0, head));
      final follower = VectoredFile.follow(path);
      File(path).writeAsBytesSync(
          Uint8List.sublistView(body, 0, body.length ~/ 2),
          mode: FileMode.append);
      expect(follower.refresh(), equals(0));
      // the rest arrives: whole now, but zeros first, as a file grows
      final grown = Uint8List.fromList([
        ...Uint8List.sublistView(finished, 0, head),
        ...Uint8List(body.length)
      ]);
      File(path).writeAsBytesSync(grown);
      expect(follower.refresh(), equals(0));
      File(path).writeAsBytesSync(
          [...Uint8List.sublistView(finished, 0, head), ...body]);
      expect(follower.refresh(), equals(500));
    });

    test('append carries on after the last whole block, past a crash', () {
      final path = '${dir.path}/crash.vctr';
      final first = sample(2000, seed: 1);
      final second = sample(1200, seed: 2);
      final writer = VectoredWriter.create(path, all);
      writer.add(first, blockRows: 512);
      // a crash: no footer, and half a block at the end
      final torn = sample(300, seed: 3).toVectored();
      final header = ByteData.sublistView(torn).getUint32(8, Endian.little);
      File(path).writeAsBytesSync(
          Uint8List.sublistView(torn, header, header + 500),
          mode: FileMode.append);
      expect(DataFrame.fromVectored(File(path).readAsBytesSync()).length,
          equals(2000));
      final resumed = VectoredWriter.append(path);
      resumed.add(second);
      resumed.close();
      final read = VectoredFile.open(path, verify: true);
      expect(read.length, equals(3200));
      expect(read.values(name),
          equals([...first.values(name), ...second.values(name)]));
      expect(read.sum(id), equals(first.sum(id) + second.sum(id)));
      // and once more, appending to a finished file
      VectoredWriter.append(path)
        ..add(first)
        ..close();
      expect(VectoredFile.open(path, verify: true).length, equals(5200));
    });
  });
}
