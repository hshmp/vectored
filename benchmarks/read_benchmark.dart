// Times every reader on the files benchmarks/read_data.py writes:
//
//   python benchmarks/read_data.py <folder>
//   dart compile exe benchmarks/read_benchmark.dart -o read.exe
//   read.exe <folder>
import 'dart:io';
import 'dart:typed_data';

import 'package:vectored/vectored.dart';

void main(List<String> args) {
  final folder = args.single;
  Uint8List bytes(String name) => File('$folder/$name').readAsBytesSync();
  final columns = [
    Column.ints('id'),
    Column.doubles('value').nullable,
    Column.strings('word'),
    Column.bools('flag'),
    Column.dates('day'),
  ];
  final csv = bytes('data.csv');
  final ndjson = bytes('data.ndjson');
  final arrow = bytes('data.arrow');
  final zstd = bytes('data_zstd.parquet');
  final snappy = bytes('data_snappy.parquet');
  final vctr = DataFrame.fromArrow(arrow).toVectored();
  for (final (name, read) in [
    ('csv', () => DataFrame.fromCsv(csv, columns)),
    ('ndjson', () => DataFrame.fromJson(ndjson, columns)),
    ('arrow', () => DataFrame.fromArrow(arrow)),
    ('parquet zstd', () => DataFrame.fromParquet(zstd)),
    ('parquet snappy', () => DataFrame.fromParquet(snappy)),
    ('vctr', () => DataFrame.fromVectored(vctr)),
  ]) {
    var best = double.infinity;
    for (var k = 0; k < 4; k++) {
      final watch = Stopwatch()..start();
      read();
      final ms = watch.elapsedMicroseconds / 1000;
      if (ms < best) best = ms;
    }
    print(
        'vectored ${name.padRight(15)} ${best.toStringAsFixed(1).padLeft(7)} ms');
  }
}
