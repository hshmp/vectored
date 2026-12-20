import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  late WorkerPool pool;
  setUpAll(() async => pool = await WorkerPool.start(4));
  tearDownAll(() => pool.close());

  final id = Column.ints('id');
  final note = Column.strings('note').nullable;
  final price = Column.doubles('price').nullable;
  final day = Column.dates('day');
  final columns = [id, note, price, day];

  /// Over 4MB of CSV, enough to be read on the pool, with quoted fields
  /// holding separators, doubled quotes and line breaks.
  String csv(int seed, {String newline = '\n', bool stray = false}) {
    final random = Random(seed);
    final out = StringBuffer('id,note,price,day$newline');
    for (var i = 0; i < 120000; i++) {
      final note = switch (random.nextInt(6)) {
        0 => '',
        1 => '"has, comma"',
        2 => '"say ""hi"""',
        3 => '"two${newline}lines"',
        4 when stray => 'stray"quote',
        _ => 'plain text $i',
      };
      final price =
          random.nextInt(8) == 0 ? '' : '${random.nextInt(100000) / 100}';
      out.write('$i,$note,$price,2024-0${1 + i % 9}-1${i % 9}$newline');
    }
    return '$out';
  }

  void expectSame(DataFrame a, DataFrame b) {
    expect(a.length, equals(b.length));
    for (final column in columns) {
      expect(a.values(column), equals(b.values(column)), reason: column.name);
    }
  }

  for (final newline in ['\n', '\r\n']) {
    test('pooled CSV reads exactly what one core reads, ${jsonEncode(newline)}',
        () {
      final bytes = utf8.encode(csv(1, newline: newline));
      expect(bytes.length, greaterThan(1 << 22));
      final one = DataFrame.fromCsv(bytes, columns);
      final pooled = DataFrame.fromCsv(bytes, columns, workers: pool);
      expectSame(pooled, one);
      expect(pooled.sum(price), equals(one.sum(price)));
    });
  }

  test('stray quotes in unquoted fields fall back to one core', () {
    final bytes = utf8.encode(csv(2, stray: true));
    expectSame(DataFrame.fromCsv(bytes, columns, workers: pool),
        DataFrame.fromCsv(bytes, columns));
  });

  test('errors name the same record as on one core', () {
    final text = csv(3);
    final at = text.indexOf('\n', text.length * 3 ~/ 4) + 1;
    final bytes = utf8.encode('${text.substring(0, at)}oops,x,1,2024-01-01\n'
        '${text.substring(at)}');
    String? message(WorkerPool? workers) {
      try {
        DataFrame.fromCsv(bytes, columns, workers: workers);
      } on FormatException catch (error) {
        return error.message;
      }
      return null;
    }

    expect(message(pool), allOf(isNotNull, equals(message(null))));
  });

  test('a file read whole is shared with the workers', () {
    final dir = Directory.systemTemp.createTempSync('csv');
    try {
      final file = File('${dir.path}/big.csv')..writeAsStringSync(csv(4));
      expectSame(
          DataFrame.fromCsv(file.readAsBytesSync(), columns, workers: pool),
          DataFrame.fromCsv(file.readAsBytesSync(), columns));
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
