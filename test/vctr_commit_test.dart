@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/src/vectored_file.dart' show commitsOf;
import 'package:vectored/vectored.dart';

/// The commits in the header of [bytes], newest first.
List<(int, int)> commits(Uint8List bytes) =>
    commitsOf(Uint8List.sublistView(bytes, 32, 64));

void main() {
  final id = Column.ints('id');
  final name = Column.strings('name').nullable;

  DataFrame rows(int from, int count) => DataFrame.of([
        id.of([for (var i = 0; i < count; i++) from + i]),
        name.of([for (var i = 0; i < count; i++) i % 3 == 0 ? null : 'n$i']),
      ], chunkSize: 32);

  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('vctr_commit'));
  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // a mapped file stays until the mapping is collected
    }
  });

  test('a written file commits its whole length', () {
    final bytes = rows(0, 100).toVectored(blockRows: 64);
    expect(commits(bytes), [(bytes.length, 1)]);
  });

  test('commits take turns between the two slots', () {
    final path = '${dir.path}/turns.vctr';
    VectoredWriter.create(path, [id, name])
      ..add(rows(0, 50))
      ..close();
    var bytes = File(path).readAsBytesSync();
    expect(commits(bytes), [(bytes.length, 1)]);
    final first = bytes.sublist(32, 48);
    VectoredWriter.append(path)
      ..add(rows(50, 50))
      ..close();
    bytes = File(path).readAsBytesSync();
    expect(commits(bytes).first, (bytes.length, 2));
    expect(bytes.sublist(32, 48), first, reason: 'the older slot stays');
    VectoredWriter.append(path)
      ..add(rows(100, 50))
      ..close();
    bytes = File(path).readAsBytesSync();
    expect(commits(bytes).map((commit) => commit.$2), [3, 2]);
    expect(DataFrame.fromVectored(bytes, verify: true).values(id),
        [for (var i = 0; i < 150; i++) i]);
  });

  test('a damaged newest slot falls back to the other', () {
    final path = '${dir.path}/damaged.vctr';
    VectoredWriter.create(path, [id, name])
      ..add(rows(0, 40))
      ..close();
    VectoredWriter.append(path)
      ..add(rows(40, 40))
      ..close();
    final bytes = File(path).readAsBytesSync();
    // the trailer too, so readers cannot go by it
    bytes.fillRange(bytes.length - 8, bytes.length, 0);
    bytes[48 + 3] ^= 0xFF; // slot 2, half written
    expect(commits(bytes).map((commit) => commit.$2), [1]);
    expect(DataFrame.fromVectored(bytes, verify: true).values(id),
        [for (var i = 0; i < 80; i++) i]);
    File(path).writeAsBytesSync(bytes);
    VectoredWriter.append(path)
      ..add(rows(80, 10))
      ..close();
    expect(VectoredFile.open(path, verify: true).values(id),
        [for (var i = 0; i < 90; i++) i]);
  });

  test('readers start at the last commit, not the first block', () {
    final path = '${dir.path}/start.vctr';
    VectoredWriter.create(path, [id, name])
      ..add(rows(0, 40))
      ..close();
    final firstFooter = File(path).lengthSync() - 24 - (16 + 24 * 2);
    VectoredWriter.append(path)
      ..add(rows(40, 40))
      ..close();
    // still writing: blocks after the commit, and no trailer at the end
    final writer = VectoredWriter.append(path)..add(rows(80, 40));
    final bytes = File(path).readAsBytesSync();
    writer.close();
    // a reader walking from the first block would stop at this footer
    expect(ByteData.sublistView(bytes).getUint32(firstFooter, Endian.little),
        0x52544656);
    bytes.fillRange(firstFooter, firstFooter + 4, 0);
    expect(DataFrame.fromVectored(bytes, verify: true).values(id),
        [for (var i = 0; i < 120; i++) i]);
  });

  test('a commit naming more than a cut file holds falls back to the other',
      () {
    final path = '${dir.path}/fallback.vctr';
    VectoredWriter.create(path, [id, name])
      ..add(rows(0, 40))
      ..close();
    final firstFooter = File(path).lengthSync() - 24 - (16 + 24 * 2);
    VectoredWriter.append(path)
      ..add(rows(40, 40))
      ..close();
    final second = File(path).lengthSync();
    VectoredWriter.append(path)
      ..add(rows(80, 40))
      ..close();
    // the third commit, cut off: its slot names bytes that are not there
    final bytes = File(path).readAsBytesSync().sublist(0, second + 10);
    expect(commits(bytes).first.$1, greaterThan(bytes.length));
    bytes.fillRange(firstFooter, firstFooter + 4, 0);
    expect(DataFrame.fromVectored(bytes, verify: true).values(id),
        [for (var i = 0; i < 80; i++) i]);
  });

  test('version 1 files read, append and save as before', () {
    final path = '${dir.path}/old.vctr';
    final fixture = File('test/fixtures/v1.vctr').readAsBytesSync();
    File(path).writeAsBytesSync(fixture);
    expect(ByteData.sublistView(fixture).getUint16(4, Endian.little), 1);
    expect(
        VectoredFile.open(path).values(id), [for (var i = 0; i < 100; i++) i]);
    VectoredWriter.append(path)
      ..add(rows(100, 20))
      ..close();
    var bytes = File(path).readAsBytesSync();
    expect(bytes.sublist(0, fixture.length - 24 - 16),
        fixture.sublist(0, fixture.length - 24 - 16),
        reason: 'appending leaves a version 1 header as it was');
    final table = VectoredFile.open(path);
    table.deleteRow(0);
    table.saveChanges();
    bytes = File(path).readAsBytesSync();
    expect(DataFrame.fromVectored(bytes, verify: true).values(id),
        [for (var i = 1; i < 120; i++) i]);
  });
}
