@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/src/io/zstd.dart';
import 'package:vectored/vectored.dart';

Uint8List bytesOf(String text) => utf8.encode(text);

Uint8List fixture(String name) => File('test/fixtures/$name').readAsBytesSync();

/// The value of each column of the fixture files in row [i], as written
/// by test/fixtures/make_fixtures.py.
Map<String, Object?> fixtureRow(int i) => {
      'i8': i % 200 - 100,
      'i16': i * 10 - 15000,
      'i32': i % 7 == 0 ? null : i * 7919 - 10000000,
      'i64': i * 3000000007 - (1 << 40),
      'u8': i % 256,
      'u16': i * 20 % 65536,
      'u32': i * 1431655 % (1 << 32),
      'f32': i / 4,
      'f64': i % 5 == 0 ? null : i / 3,
      'flag': i % 11 == 0 ? null : i % 3 == 0,
      'text': i % 13 == 0 ? null : (i.isOdd ? 'row-$i-long-tail' : 'r$i'),
      'cat': const ['red', 'green', 'blue'][i % 3],
      'day': DateTime.utc(2000).add(Duration(days: i)),
      'at_us': DateTime.utc(2024).add(Duration(microseconds: i * 1234567)),
      'at_ns': DateTime.utc(2024).add(Duration(microseconds: i * 1234567)),
      'at_ms_tz': DateTime.utc(2024).add(Duration(seconds: i)),
      'wait': Duration(milliseconds: i * 1500),
      'clock': Duration(seconds: i % 86400),
    };

const fixtureRows = 1200;

/// Checks that [frame] holds the fixture values of its columns, read
/// with the kinds in [kinds].
void expectFixture(DataFrame frame, Map<String, ColumnKind> kinds) {
  expect(frame.length, equals(fixtureRows));
  for (final MapEntry(key: name, value: kind) in kinds.entries) {
    final column = frame.schema[name];
    expect(column, isNotNull, reason: name);
    expect(column!.kind, equals(kind), reason: name);
    final values = frame.values(column);
    for (var i = 0; i < fixtureRows; i++) {
      expect(values[i], equals(fixtureRow(i)[name]), reason: '$name row $i');
    }
  }
}

const fixtureKinds = {
  'i8': ColumnKind.ints,
  'i16': ColumnKind.ints,
  'i32': ColumnKind.ints,
  'i64': ColumnKind.longs,
  'u8': ColumnKind.ints,
  'u16': ColumnKind.ints,
  'u32': ColumnKind.longs,
  'f32': ColumnKind.floats,
  'f64': ColumnKind.doubles,
  'flag': ColumnKind.bools,
  'text': ColumnKind.strings,
  'cat': ColumnKind.strings,
  'day': ColumnKind.dates,
  'at_us': ColumnKind.dateTimes,
  'at_ns': ColumnKind.dateTimes,
  'at_ms_tz': ColumnKind.dateTimes,
  'wait': ColumnKind.durations,
  'clock': ColumnKind.durations,
};

void main() {
  group('csv', () {
    final id = Column.ints('id');
    final name = Column.strings('name');
    final note = Column.strings('note').nullable;
    final price = Column.doubles('price').nullable;

    test('reads quoted fields, doubled quotes, line breaks and CRLF', () {
      final frame = DataFrame.fromCsv(
          bytesOf('﻿id,name,note\r\n'
              '1,plain,"has, comma"\r\n'
              '2,"quote ""inside""","two\nlines"\r\n'
              '3,"",\r\n'
              '4,last,end'),
          [id, name, note]);
      expect(frame.values(id), equals([1, 2, 3, 4]));
      expect(
          frame.values(name), equals(['plain', 'quote "inside"', '', 'last']));
      // an empty unquoted field is missing; a quoted one is empty text
      expect(frame.values(note),
          equals(['has, comma', 'two\nlines', null, 'end']));
    });

    test('finds columns by header name and skips the rest', () {
      final frame = DataFrame.fromCsv(
          bytesOf('skip,price,id,extra\nx,1.5,7,y\nz,,8,w\n'), [id, price]);
      expect(frame.schema.names, equals(['id', 'price']));
      expect(frame.values(id), equals([7, 8]));
      expect(frame.values(price), equals([1.5, null]));
    });

    test('reads without a header, with another separator and markers', () {
      final frame = DataFrame.fromCsv(
          bytesOf('1;NA;a\n2;2.25;b\n\n3;-1e3;c\n'), [id, price, name],
          header: false, separator: ';', missing: {'NA', ''});
      expect(frame.values(id), equals([1, 2, 3]));
      expect(frame.values(price), equals([null, 2.25, -1000.0]));
      expect(frame.values(name), equals(['a', 'b', 'c']));
    });

    test('parses every kind of value', () {
      final long = Column.longs('long');
      final flag = Column.bools('flag');
      final day = Column.dates('day');
      final at = Column.dateTimes('at');
      final wait = Column.durations('wait');
      final small = Column.floats('small');
      final frame = DataFrame.fromCsv(
          bytesOf('long,flag,day,at,wait,small\n'
              '9007199254740993,true,2024-02-29,2024-03-01T12:30:00Z,5,0.5\n'
              '-9223372036854775808,FALSE,1969-12-31,2024-03-01 12:30:15.25+02:00,'
              '-7,NaN\n'
              '0,1,2000-01-01,2024-03-01,0,inf\n'),
          [long, flag, day, at, wait, small]);
      expect(frame.values(long),
          equals([9007199254740993, -9223372036854775808, 0]));
      expect(frame.values(flag), equals([true, false, true]));
      expect(
          frame.values(day),
          equals([
            DateTime.utc(2024, 2, 29),
            DateTime.utc(1969, 12, 31),
            DateTime.utc(2000)
          ]));
      expect(
          frame.values(at),
          equals([
            DateTime.utc(2024, 3, 1, 12, 30),
            DateTime.utc(2024, 3, 1, 10, 30, 15, 250),
            DateTime.utc(2024, 3, 1),
          ]));
      expect(
          frame.values(wait),
          equals([
            const Duration(microseconds: 5),
            const Duration(microseconds: -7),
            Duration.zero
          ]));
      expect(frame.values(small)[0], equals(0.5));
      expect(frame.values(small)[1].isNaN, isTrue);
      expect(frame.values(small)[2], equals(double.infinity));
    });

    test('bad input names its record and column', () {
      Matcher failsWith(String text) => throwsA(isA<FormatException>()
          .having((error) => error.message, 'message', contains(text)));
      expect(() => DataFrame.fromCsv(bytesOf('id\n1\nx2\n'), [id]),
          failsWith('Record 3, column id: "x2" is not a whole number'));
      expect(() => DataFrame.fromCsv(bytesOf('id\n3000000000\n'), [id]),
          failsWith('use Column.longs'));
      expect(() => DataFrame.fromCsv(bytesOf('id\n\n1\n,\n'), [id]),
          failsWith('does not allow missing values'));
      expect(() => DataFrame.fromCsv(bytesOf('name\n"open\n'), [name]),
          failsWith('never closes'));
      expect(() => DataFrame.fromCsv(bytesOf('id,name\n1\n'), [id, name]),
          failsWith('Record 2 has 1 fields; 2 are needed'));
      expect(() => DataFrame.fromCsv(bytesOf('a,b\n1,2\n'), [id]),
          failsWith('no column "id"; it has a, b'));
      expect(() => DataFrame.fromCsv(bytesOf('x\n'), [id], separator: '"'),
          throwsArgumentError);
    });

    test('large files fill chunks and keep running totals', () {
      final random = Random(7);
      final prices = [
        for (var i = 0; i < 5000; i++)
          random.nextInt(10) == 0 ? null : random.nextInt(1000) / 8
      ];
      final text = StringBuffer('id,price,name\n');
      for (var i = 0; i < prices.length; i++) {
        text.write('$i,${prices[i] ?? ''},"row ${i % 13}"\n');
      }
      final frame = DataFrame.fromCsv(bytesOf('$text'), [id, price, name],
          chunkSize: 512);
      expect(frame.length, equals(5000));
      expect(frame.values(price), equals(prices));
      expect(frame.values(name)[4999], equals('row ${4999 % 13}'));
      expect(frame.sum(price),
          closeTo(prices.whereType<double>().fold(0.0, (a, b) => a + b), 1e-6));
    });

    test('decimals round exactly like double.parse', () {
      final random = Random(5);
      final texts = <String>[];
      final bits = ByteData(8);
      for (var i = 0; i < 100000; i++) {
        switch (random.nextInt(4)) {
          case 0:
            // any finite double, printed as briefly as it round-trips
            bits.setUint32(0, random.nextInt(1 << 32));
            bits.setUint32(4, random.nextInt(1 << 32));
            final value = bits.getFloat64(0);
            texts.add(value.isFinite ? '$value' : '1.5');
          case 1:
            texts.add('${random.nextInt(1 << 30)}${random.nextInt(1 << 30)}.'
                '${random.nextInt(1 << 30)}e${random.nextInt(640) - 330}');
          case 2:
            texts.add('0.${[
              for (var d = 0; d < random.nextInt(25) + 1; d++)
                random.nextInt(10)
            ].join()}');
          default:
            texts.add('${random.nextBool() ? '-' : ''}'
                '${random.nextInt(100000)}.${random.nextInt(1000)}');
        }
      }
      final x = Column.doubles('x');
      final read =
          DataFrame.fromCsv(bytesOf('x\n${texts.join('\n')}\n'), [x]).values(x);
      for (var i = 0; i < texts.length; i++) {
        expect(read[i], equals(double.parse(texts[i])), reason: texts[i]);
      }
    });
  });

  group('json', () {
    final name = Column.strings('name');
    final age = Column.ints('age').nullable;
    final score = Column.doubles('score').nullable;
    final active = Column.bools('active').nullable;
    final joined = Column.dates('joined').nullable;

    test('reads an array of records, skipping keys it was not asked for', () {
      final frame = DataFrame.fromJson(
          bytesOf('[{"name": "ada", "age": 36, "tags": ["a", {"x": [1]}], '
              '"score": 1.5, "active": true, "joined": "2024-01-02"},\n'
              ' {"age": null, "name": "grace", "extra": {"deep": "}"}},\n'
              ' {"name": "linus", "score": -2e3, "active": false}]'),
          [name, age, score, active, joined]);
      expect(frame.values(name), equals(['ada', 'grace', 'linus']));
      expect(frame.values(age), equals([36, null, null]));
      expect(frame.values(score), equals([1.5, null, -2000.0]));
      expect(frame.values(active), equals([true, null, false]));
      expect(
          frame.values(joined), equals([DateTime.utc(2024, 1, 2), null, null]));
    });

    test('reads JSON Lines and resolves every escape', () {
      final frame = DataFrame.fromJson(
          bytesOf(r'{"name": "tab\tand \"quote\" \\ \/"}'
              '\n'
              r'{"name": "é中😀"}'
              '\n'
              r'{"name": "escaped key"}'
              '\n'
              '{"name": "plain ü"}\n'),
          [name]);
      expect(
          frame.values(name),
          equals([
            'tab\tand "quote" \\ /',
            'é中\u{1F600}',
            'escaped key',
            'plain ü',
          ]));
    });

    test('empty input and empty arrays make empty tables', () {
      expect(DataFrame.fromJson(bytesOf('[]'), [name]).length, equals(0));
      expect(DataFrame.fromJson(bytesOf('  \n'), [name]).length, equals(0));
    });

    test('bad input names its record and column', () {
      Matcher failsWith(String text) => throwsA(isA<FormatException>()
          .having((error) => error.message, 'message', contains(text)));
      expect(
          () => DataFrame.fromJson(
              bytesOf('[{"name": "a"}, {"age": 1}]'), [name]),
          failsWith('Record 2: No key "name"'));
      expect(
          () => DataFrame.fromJson(
              bytesOf('{"name": "a", "age": 1.5}'), [name, age]),
          failsWith('Record 1: Column age: "1.5" is not a whole number'));
      expect(() => DataFrame.fromJson(bytesOf('{"name": 3}'), [name]),
          failsWith('Expected text, found the number "3"'));
      expect(() => DataFrame.fromJson(bytesOf('{"name": ["a"]}'), [name]),
          failsWith('found a nested array'));
      expect(
          () =>
              DataFrame.fromJson(bytesOf('{"name": "a", "name": "b"}'), [name]),
          failsWith('Key "name" repeats'));
      expect(() => DataFrame.fromJson(bytesOf('[{"name": "a"}'), [name]),
          failsWith('Expected "," or "]"'));
      expect(() => DataFrame.fromJson(bytesOf('{"name": "a}'), [name]),
          failsWith('never ends'));
    });

    test('large inputs match what dart:convert reads', () {
      final random = Random(11);
      final records = [
        for (var i = 0; i < 3000; i++)
          {
            'name': 'person ${random.nextInt(500)} é"',
            if (random.nextInt(5) > 0) 'age': random.nextInt(90),
            'score': random.nextInt(4) == 0 ? null : random.nextDouble() * 100,
          }
      ];
      final frame = DataFrame.fromJson(
          bytesOf(jsonEncode(records)), [name, age, score],
          chunkSize: 256);
      expect(frame.values(name), equals([for (final r in records) r['name']]));
      expect(frame.values(age), equals([for (final r in records) r['age']]));
      expect(
          frame.values(score), equals([for (final r in records) r['score']]));
    });
  });

  group('arrow', () {
    for (final name in [
      'types.arrow',
      'types_compat.arrow',
      'types.arrows',
      'types_lz4.arrow',
      'types_zstd.arrow',
    ]) {
      test('reads every column of $name', () {
        expectFixture(DataFrame.fromArrow(fixture(name)), fixtureKinds);
      });
    }

    test('reads chosen columns, widening where asked', () {
      final frame = DataFrame.fromArrow(fixture('types.arrow'), columns: [
        Column.longs('i32').nullable,
        Column.doubles('f32').nullable,
        Column.strings('cat').nullable,
      ]);
      expect(frame.schema.names, equals(['i32', 'f32', 'cat']));
      expect(frame.values(Column.longs('i32').nullable)[1],
          equals(7919 - 10000000));
      expect(frame.values(Column.doubles('f32').nullable)[3], equals(0.75));
    });

    test('refuses what it cannot read', () {
      Matcher failsWith(String text) => throwsA(isA<FormatException>()
          .having((error) => error.message, 'message', contains(text)));
      expect(
          () => DataFrame.fromArrow(fixture('types.arrow'),
              columns: [Column.ints('i64')]),
          failsWith('holds long, not int'));
      expect(
          () => DataFrame.fromArrow(fixture('types.arrow'),
              columns: [Column.ints('nope')]),
          failsWith('no column "nope"'));
      expect(
          () => DataFrame.fromArrow(fixture('types.arrow'),
              columns: [Column.ints('i32')]),
          failsWith('does not allow missing values'));
    });
  });

  group('parquet', () {
    for (final codec in ['uncompressed', 'snappy', 'gzip', 'lz4', 'zstd']) {
      test('reads every column written by Polars with $codec', () {
        expectFixture(DataFrame.fromParquet(fixture('types_$codec.parquet')),
            fixtureKinds);
      });
    }

    test('reads Polars pages of the first version', () {
      expectFixture(
          DataFrame.fromParquet(fixture('types_v1.parquet')), fixtureKinds);
    });

    // DuckDB keeps no Arrow schema, so its durations are whole numbers
    for (final version in ['v1', 'v2']) {
      test('reads every column written by DuckDB, pages $version', () {
        final frame = DataFrame.fromParquet(fixture('duckdb_$version.parquet'));
        expectFixture(frame, {...fixtureKinds}..remove('wait'));
        final wait = frame.values(Column.longs('wait').nullable);
        for (var i = 0; i < fixtureRows; i++) {
          expect(wait[i], equals(i * 1500));
        }
      });
    }

    test('reads chosen columns and refuses what is not Parquet', () {
      final frame = DataFrame.fromParquet(fixture('types_snappy.parquet'),
          columns: [
            Column.strings('text').nullable,
            Column.longs('i16').nullable
          ]);
      expect(frame.schema.names, equals(['text', 'i16']));
      expect(frame.values(Column.longs('i16').nullable)[2], equals(-14980));
      expect(() => DataFrame.fromParquet(fixture('types.arrow')),
          throwsFormatException);
    });

    test('damaged files are refused, never read past their bytes', () {
      // decoding loops skip bounds checks, so a bad length in a damaged
      // file must be caught before it is used: a stray read would crash
      // the test rather than throw
      final random = Random(5);
      final nested = [
        Column.bytes('blob').nullable,
        Column.bytes('big'),
        Column.bytes('hash'),
        Column.strings('address.city').nullable,
        Column.ints('address.zip').nullable,
        Column.doubles('address.geo.lat').nullable,
      ];
      final files = <(Uint8List, void Function(Uint8List))>[
        for (final name in [
          'types_uncompressed',
          'types_snappy',
          'types_zstd',
          'types_lz4',
          'types_gzip',
          'types_v1',
          'duckdb_v1',
          'duckdb_v2',
        ])
          (fixture('$name.parquet'), DataFrame.fromParquet),
        for (final name in ['nested', 'nested_v2'])
          (
            fixture('$name.parquet'),
            (bytes) => DataFrame.fromParquet(bytes, columns: nested)
          ),
        for (final name in ['types', 'types_zstd'])
          (fixture('$name.arrow'), DataFrame.fromArrow),
        (
          fixture('nested.arrow'),
          (bytes) => DataFrame.fromArrow(bytes,
              columns: [...nested, Column.bytes('view').nullable])
        ),
      ];
      for (var round = 0; round < 2600; round++) {
        final (file, read) = files[round % files.length];
        final bytes = Uint8List.fromList(file);
        for (var k = 0; k <= random.nextInt(4); k++) {
          bytes[4 + random.nextInt(bytes.length - 12)] = random.nextInt(256);
        }
        try {
          read(bytes);
        } on Object {
          // refusing is right; reading something is fine too
        }
      }
    });
  });

  group('more types', () {
    final price = Column.doubles('price').nullable;
    final units = Column.longs('units');
    final huge = Column.doubles('huge');
    final half = Column.floats('half');
    final level = Column.ints('level');
    DataFrame read(String name, List<Column<Object?>> columns) {
      final bytes = fixture(name);
      return name.endsWith('.arrow')
          ? DataFrame.fromArrow(bytes, columns: columns)
          : DataFrame.fromParquet(bytes, columns: columns);
    }

    for (final name in [
      'more.arrow',
      'more_zstd.arrow',
      'more.parquet',
      'more_ints.parquet',
    ]) {
      test('$name: decimals when asked, half floats, number dictionaries', () {
        final frame = read(name, [price, units, huge, half, level]);
        expect(frame.length, 300);
        for (var i = 0; i < 300; i++) {
          expect(
              frame.get(price, i), i % 6 == 0 ? null : (i * 125 - 9000) / 100);
          expect(frame.get(units, i), i * 1000000000000 - 7);
          expect(frame.get(huge, i), double.parse('${i}e30') + 0.125,
              reason: 'row $i');
          expect(frame.get(half, i), i / 8 - 10);
          expect(frame.get(level, i), [10, 20, 30, -5][i % 4]);
        }
        // whole decimals read as doubles too
        expect(
            read(name, [Column.doubles('units')])
                .get(Column.doubles('units'), 3),
            3e12 - 7);
      });

      test('$name: decimals are only read when asked, and longs stay exact',
          () {
        Matcher failsWith(String text) => throwsA(isA<FormatException>()
            .having((error) => error.message, 'message', contains(text)));
        expect(
            () => name.endsWith('.arrow')
                ? DataFrame.fromArrow(fixture(name))
                : DataFrame.fromParquet(fixture(name)),
            failsWith('price (list it as Column.doubles or Column.longs)'));
        expect(() => read(name, [Column.longs('price').nullable]),
            failsWith('a fraction'));
        expect(
            () => read(name, [Column.longs('huge')]), failsWith('a fraction'));
        expect(() => read(name, [Column.ints('price').nullable]),
            failsWith('price'));
      });
    }
  });

  group('bytes and structs', () {
    Uint8List blob(int i) => Uint8List.fromList([
          for (var r = 0; r < i % 4; r++) ...[i % 256, i * 7 % 256, 0],
        ]);
    final blobs = Column.bytes('blob').nullable;
    final big = Column.bytes('big');
    final hash = Column.bytes('hash');
    final view = Column.bytes('view').nullable;
    final city = Column.strings('address.city').nullable;
    final zip = Column.ints('address.zip').nullable;
    final lat = Column.doubles('address.geo.lat').nullable;
    final lon = Column.doubles('address.geo.lon').nullable;
    DataFrame read(String name, [List<Column<Object?>>? columns]) {
      final bytes = fixture(name);
      return name.endsWith('.arrow')
          ? DataFrame.fromArrow(bytes, columns: columns)
          : DataFrame.fromParquet(bytes, columns: columns);
    }

    for (final name in [
      'nested.arrow',
      'nested_zstd.arrow',
      'nested.parquet',
      'nested_v2.parquet',
    ]) {
      final arrow = name.endsWith('.arrow');
      test('$name: binary columns read as bytes, structs as dotted columns',
          () {
        final frame = read(name, [
          blobs, big, hash, city, zip, lat, lon, //
          if (arrow) view,
        ]);
        expect(frame.length, 260);
        for (var i = 0; i < 260; i++) {
          expect(frame.get(blobs, i), i % 5 == 0 ? null : blob(i));
          expect(frame.get(big, i), blob(i + 1));
          expect(frame.get(hash, i), [i % 256, 255, i ~/ 256, 7]);
          if (arrow) {
            expect(frame.get(view, i),
                i % 4 == 0 ? null : [for (var r = 0; r < 5; r++) ...blob(i)]);
          }
          // a missing struct leaves every field inside it missing
          final gone = i % 7 == 0;
          expect(frame.get(city, i), gone ? null : 'city-${i % 9}');
          expect(frame.get(zip, i), gone || i % 3 == 0 ? null : i * 11,
              reason: 'row $i');
          final noGeo = gone || i % 10 == 0;
          expect(frame.get(lat, i), noGeo ? null : i / 4);
          expect(frame.get(lon, i), noGeo ? null : -i / 8);
        }
      });

      test('$name: structs are listed by their fields; lists are refused', () {
        expect(
            () => read(name),
            throwsA(isA<FormatException>().having((error) => error.message,
                'message', allOf(contains('tags'), isNot(contains('city'))))));
        expect(
            () => read(name, [Column.strings('address')]),
            throwsA(isA<FormatException>().having((error) => error.message,
                'message', contains('address.city'))));
      });
    }
  });

  group('zstandard', () {
    /// The bytes test/fixtures/make_fixtures.py compressed.
    Uint8List zstdInput(String kind, int size) {
      var x = 12345;
      final out = BytesBuilder();
      final words = [
        'alpha', 'beta', 'gamma', 'delta', 'vectored', 'column', '\n', //
      ];
      while (out.length < size) {
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF;
        if (kind == 'text') {
          out.add(utf8.encode(words[x % words.length]));
          out.add(utf8.encode(x % 3 == 0 ? ' ${x % 1000} ' : ' '));
        } else if (kind == 'random') {
          out.addByte(x >> 16 & 0xFF);
        } else {
          out.add(List.filled(x % 300 + 1, x % 7 + 65));
        }
      }
      return Uint8List.sublistView(out.takeBytes(), 0, size);
    }

    for (final (kind, size) in [
      ('text', 400000),
      ('random', 50000),
      ('runs', 200000)
    ]) {
      for (final level in [1, 9, 22]) {
        test('decodes $kind compressed at level $level', () {
          expect(unzstd(fixture('${kind}_$level.zst')),
              equals(zstdInput(kind, size)));
        });
      }
    }

    test('refuses what is not Zstandard', () {
      expect(() => unzstd(Uint8List.fromList([1, 2, 3, 4, 5])),
          throwsFormatException);
    });
  });
}
