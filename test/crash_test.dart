@TestOn('vm')
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

// A crash leaves a file holding some first part of what was being
// written. These tests cut files at every byte a write passes through and
// check what a reader makes of each: the table as it was before, or as it
// is after, never anything in between and never an error.

void main() {
  final id = Column.ints('id');
  final price = Column.doubles('price').nullable;
  final name = Column.strings('name').nullable;
  final all = [id, price, name];

  DataFrame sample(int rows, {int from = 0, int chunkSize = 32}) {
    final random = Random(from + 1);
    return DataFrame.of([
      id.of([for (var i = 0; i < rows; i++) from + i]),
      price.of([
        for (var i = 0; i < rows; i++)
          random.nextInt(5) == 0 ? null : random.nextDouble() * 100
      ]),
      name.of([
        for (var i = 0; i < rows; i++)
          random.nextInt(7) == 0 ? null : 'name ${random.nextInt(40)}'
      ]),
    ], chunkSize: chunkSize);
  }

  List<List<Object?>> rowsOf(DataFrame frame) =>
      [for (final column in all) frame.values(column)];

  /// The table in the first [length] bytes of [bytes], read as a reader
  /// would after a crash, checksums checked.
  List<List<Object?>> cutAt(Uint8List bytes, int length) => rowsOf(
      DataFrame.fromVectored(Uint8List.fromList(bytes.sublist(0, length)),
          verify: true));

  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('vctr_crash'));
  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // a mapped file stays until the mapping is collected
    }
  });

  test('a save cut short at any byte reads as before the save', () {
    final path = '${dir.path}/saved.vctr';
    File(path).writeAsBytesSync(sample(300).toVectored(blockRows: 64));
    final old = File(path).readAsBytesSync();
    final table = VectoredFile.open(path);
    final before = rowsOf(table);
    final random = Random(3);
    for (var i = 0; i < 10; i++) {
      table.set(price, random.nextInt(table.length), i * 1.5);
    }
    for (var i = 0; i < 40; i++) {
      table.deleteRow(random.nextInt(table.length));
    }
    table.add((row) => row
      ..set(id, -1)
      ..set(name, 'late'));
    table.saveChanges();
    final after = rowsOf(table);
    final saved = File(path).readAsBytesSync();

    // saving appends, then commits: only the commit slots change
    expect(saved.sublist(0, 32), old.sublist(0, 32));
    expect(saved.sublist(64, old.length), old.sublist(64));
    // a crash before the commit leaves the old slots
    final crashed = Uint8List.fromList(saved)
      ..setRange(32, 64, old.sublist(32, 64));
    for (var length = old.length; length < saved.length; length++) {
      expect(cutAt(crashed, length), before, reason: 'cut at $length');
      // the commit cannot be written before what it names, but a reader
      // given one naming more than the file holds goes by the other
      expect(cutAt(saved, length), before, reason: 'committed, cut at $length');
    }
    // a footer written in full counts even before its commit
    expect(cutAt(crashed, saved.length), after);
    expect(cutAt(saved, saved.length), after);
  });

  test('a save cut short can be saved again', () {
    final path = '${dir.path}/base.vctr';
    File(path).writeAsBytesSync(sample(200).toVectored(blockRows: 64));
    final old = File(path).readAsBytesSync();
    final table = VectoredFile.open(path);
    table.deleteRow(7);
    table.set(price, 3, 99.5);
    table.saveChanges();
    final saved = File(path).readAsBytesSync();
    final step = max(1, (saved.length - old.length) ~/ 12);
    for (var length = old.length; length < saved.length; length += step) {
      final cut = '${dir.path}/cut$length.vctr';
      File(cut).writeAsBytesSync(saved.sublist(0, length));
      final reopened = VectoredFile.open(cut);
      expect(rowsOf(reopened), rowsOf(sample(200)), reason: 'cut at $length');
      reopened.deleteRow(0);
      reopened.saveChanges();
      expect(rowsOf(VectoredFile.open(cut, verify: true)),
          rowsOf(sample(200)..deleteRow(0)),
          reason: 'saved again after a cut at $length');
    }
  });

  test('a writer cut short at any byte reads as its whole blocks', () {
    final path = '${dir.path}/written.vctr';
    final writer = VectoredWriter.create(path, all);
    final opened = File(path).lengthSync();
    final first = sample(150);
    final second = sample(90, from: 150);
    writer.add(first, blockRows: 40);
    writer.add(second, blockRows: 40);
    writer.close();
    final bytes = File(path).readAsBytesSync();
    final everything = rowsOf(DataFrame.fromVectored(bytes));
    final seen = <int>{};
    for (var length = opened; length <= bytes.length; length++) {
      final rows = cutAt(bytes, length);
      final count = rows.first.length;
      // the first rows of what was written, a whole number of blocks
      expect(rows, [for (final values in everything) values.sublist(0, count)],
          reason: 'cut at $length');
      seen.add(count);
    }
    // blocks hold whole chunks: two of 32 rows for 40 asked
    expect(seen, {0, 64, 128, 150, 214, 240});
  });

  test('a block whose end never reached the disk is left out', () {
    // disks may write the start of a block, its length included, but not
    // the rest: the length then covers bytes that are not the block's
    final path = '${dir.path}/torn.vctr';
    final writer = VectoredWriter.create(path, all);
    writer.add(sample(100), blockRows: 50);
    final whole = File(path).lengthSync();
    writer.add(sample(50, from: 100), blockRows: 50);
    final bytes = File(path).readAsBytesSync();
    writer.close();
    for (final fill in [0x00, 0xFF]) {
      final torn = Uint8List.fromList(bytes);
      torn.fillRange(whole + 64, torn.length, fill);
      expect(rowsOf(DataFrame.fromVectored(torn, verify: true)),
          rowsOf(sample(100)),
          reason: 'filled with $fill');
      final cut = '${dir.path}/torn$fill.vctr';
      File(cut).writeAsBytesSync(torn);
      VectoredWriter.append(cut)
        ..add(sample(10, from: 500))
        ..close();
      expect(VectoredFile.open(cut, verify: true).values(id), [
        for (var i = 0; i < 100; i++) i,
        for (var i = 0; i < 10; i++) 500 + i
      ]);
    }
  });
}
