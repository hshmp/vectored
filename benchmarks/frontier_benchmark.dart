/// Joins, set logic, grouping and live workloads on 1M rows, matching
/// benchmarks/frontier_python.py row for row. Prints `library|operation|ms`.
///
/// `frontier 1` runs on one core; `frontier all` gives every table a
/// [WorkerPool] with one worker per CPU core. Each mode runs in its own
/// process, and runs the whole suite once untimed first, so the heap has
/// reached its working size and garbage collection settles before timing.
///
/// Run the whole comparison with benchmarks/run_frontier.ps1.
library;

import 'dart:io';
import 'dart:math';

import 'package:vectored/vectored.dart';

const n = 1000000;
const keys = 100000;

double timed(void Function() run, [int trials = 7]) {
  // two warm-up runs, so memory has grown and code is compiled
  run();
  run();
  final samples = <double>[];
  for (var i = 0; i < trials; i++) {
    final sw = Stopwatch()..start();
    run();
    samples.add(sw.elapsedMicroseconds / 1000);
  }
  samples.sort();
  return samples[trials ~/ 2];
}

Future<void> main(List<String> args) async {
  final mode = args.isEmpty ? '1' : args.single;
  if (mode != '1' && mode != 'all') {
    stderr.writeln('usage: frontier [1|all]');
    exit(64);
  }
  final workers = mode == 'all'
      ? await WorkerPool.start(Platform.numberOfProcessors)
      : null;
  final lib = workers == null ? 'vectored (1 core)' : 'vectored (all cores)';
  try {
    suite(workers, (op, ms) {});
    suite(workers, (op, ms) => print('$lib|$op|${ms.toStringAsFixed(3)}'));
  } finally {
    await workers?.close();
  }
}

void suite(WorkerPool? workers, void Function(String op, double ms) report) {
  final id = Column.ints('id');
  final value = Column.doubles('value');
  final label = Column.strings('label');
  final word = Column.strings('word');
  final facts = DataFrame.of([
    id.of([for (var i = 0; i < n; i++) (i * 7919) % keys]),
    value.of([for (var i = 0; i < n; i++) i / 3]),
  ], workers: workers);
  final dims = DataFrame.of([
    id.of([for (var i = 0; i < keys; i++) i]),
    label.of([for (var i = 0; i < keys; i++) 'L$i']),
  ], workers: workers);
  final many = DataFrame.of([
    id.of([for (var i = 0; i < 2 * keys; i++) i % keys]),
    label.of([for (var i = 0; i < 2 * keys; i++) 'M$i']),
  ], workers: workers);
  final half = DataFrame.of([
    id.of([for (var i = 0; i < keys; i += 2) i])
  ], workers: workers);
  final words = DataFrame.of([
    word.of([for (var i = 0; i < n; i++) 'customer-${(i * 7919) % keys}']),
  ], workers: workers);
  final halfWords = DataFrame.of([
    word.of([for (var i = 0; i < keys; i += 2) 'customer-$i']),
  ], workers: workers);
  report(
      'join every-left-row 1M x 100k', timed(() => facts.join(dims, on: [id])));
  report('join only-matches 1M x 50k',
      timed(() => facts.join(half, on: [id], keep: Keep.onlyMatches)));
  report('join only-matches 1M x 100k with text',
      timed(() => facts.join(dims, on: [id], keep: Keep.onlyMatches)));
  report('join 1M x 200k -> 2M rows', timed(() => facts.join(many, on: [id])));
  report('join every-key 1M x 100k',
      timed(() => facts.join(dims, on: [id], keep: Keep.everyKey)));
  report('join only-matches on text keys 1M x 50k',
      timed(() => words.join(halfWords, on: [word], keep: Keep.onlyMatches)));
  report('foundIn filter 1M', timed(() => facts.filter(id.foundIn(half))));
  report('not foundIn filter 1M', timed(() => facts.filter(~id.foundIn(half))));
  report('compare filter 1M (keeps half)',
      timed(() => facts.filter(value.gt(n / 6))));
  report('distinct on id 1M', timed(() => facts.distinct(on: [id])));
  report('distinct whole rows 1M', timed(() => facts.distinct()));
  report('group by id sum 1M (100k groups)',
      timed(() => facts.groupBy([id]).agg([value.sum()])));
  final ranges = facts.ranges(value.sum());
  ranges.all;
  report('sum over rows 250k..750k', timed(() => ranges.over(250000, 750000)));
  report('sort 1M text keys', timed(() => words.sort([word.asc])));
  // edit one cell, then read sum and max
  final random = Random(1);
  facts.sum(value);
  facts.max(value);
  final ms = timed(() {
    for (var i = 0; i < 200; i++) {
      facts.set(value, random.nextInt(n), random.nextDouble() * 100);
      facts.sum(value);
      facts.max(value);
    }
  }, 3);
  report('edit a cell then read sum+max (per edit)', ms / 200);
}
