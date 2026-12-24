@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/src/io/read_tuning.dart';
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

  group('json', () {
    final name = Column.strings('name');
    final age = Column.ints('age').nullable;
    final score = Column.doubles('score').nullable;

    List<Map<String, Object?>> records(int seed) {
      final random = Random(seed);
      return [
        for (var i = 0; i < 90000; i++)
          {
            'name': 'person $i "quoted" \u00e9 {not a record}\n',
            if (random.nextInt(5) > 0) 'age': random.nextInt(90),
            'score': random.nextInt(4) == 0 ? null : random.nextDouble() * 100,
            if (i % 7 == 0)
              'nested': {
                'a': [
                  1,
                  {'b': 2}
                ]
              },
          }
      ];
    }

    test('pooled JSON Lines read exactly what one core reads', () {
      final lines = records(5).map(jsonEncode).join('\n');
      final bytes = utf8.encode(lines);
      expect(bytes.length, greaterThan(1 << 22));
      final one = DataFrame.fromJson(bytes, [name, age, score]);
      final pooled =
          DataFrame.fromJson(bytes, [name, age, score], workers: pool);
      expect(pooled.length, equals(90000));
      for (final column in [name, age, score]) {
        expect(pooled.values(column), equals(one.values(column)));
      }
    });

    test('arrays and pretty printing read the same on the pool', () {
      final data = records(6);
      for (final text in [
        jsonEncode(data),
        const JsonEncoder.withIndent('  ').convert(data.take(30000).toList()),
        [
          for (final record in data.take(30000))
            const JsonEncoder.withIndent(' ').convert(record)
        ].join('\n'),
      ]) {
        final bytes = utf8.encode(text);
        final one = DataFrame.fromJson(bytes, [name, age, score]);
        final pooled =
            DataFrame.fromJson(bytes, [name, age, score], workers: pool);
        expect(pooled.values(name), equals(one.values(name)));
        expect(pooled.values(age), equals(one.values(age)));
      }
    });
  });

  test('pooled Parquet reads exactly what one core reads', () {
    final threshold = poolReadThreshold;
    poolReadThreshold = 0; // the fixtures are small
    try {
      for (final name in [
        'types_uncompressed.parquet',
        'types_snappy.parquet',
        'types_gzip.parquet',
        'types_lz4.parquet',
        'types_zstd.parquet',
        'types_v1.parquet',
        'duckdb_v1.parquet',
        'duckdb_v2.parquet',
      ]) {
        final bytes = File('test/fixtures/$name').readAsBytesSync();
        final one = DataFrame.fromParquet(bytes);
        final pooled = DataFrame.fromParquet(bytes, workers: pool);
        expect(pooled.length, equals(one.length), reason: name);
        for (final column in one.schema) {
          expect(pooled.values(column), equals(one.values(column)),
              reason: '$name ${column.name}');
        }
      }
    } finally {
      poolReadThreshold = threshold;
    }
  });
}
