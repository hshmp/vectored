import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

/// The median by sorting: the mean of the two middle values when even,
/// NaN sorting last.
double? sortedMedian(List<double> values) {
  if (values.isEmpty) return null;
  final sorted = [...values]..sort((a, b) {
      if (a.isNaN) return b.isNaN ? 0 : 1;
      if (b.isNaN) return -1;
      return a.compareTo(b);
    });
  final n = sorted.length;
  if (n.isOdd) return sorted[n ~/ 2];
  return sorted[n ~/ 2 - 1] / 2 + sorted[n ~/ 2] / 2;
}

Matcher sameAs(double? expected) => expected == null
    ? isNull
    : expected.isNaN
        ? isNaN
        : equals(expected);

void main() {
  test('matches sorting through random adds and removes', () {
    final random = Random(4);
    for (var trial = 0; trial < 30; trial++) {
      final median = RunningMedian();
      final values = <double>[];
      // few distinct values in some trials, so copies pile up
      final spread = trial.isEven ? 5 : 1000;
      for (var step = 0; step < 600; step++) {
        if (values.isNotEmpty && random.nextInt(5) < 2) {
          final value = values.removeAt(random.nextInt(values.length));
          expect(median.remove(value), isTrue);
        } else {
          final value = switch (random.nextInt(40)) {
            0 => double.nan,
            1 => -0.0,
            2 => double.infinity,
            _ => (random.nextInt(spread) - spread ~/ 2) / 4,
          };
          values.add(value);
          median.add(value);
        }
        expect(median.length, values.length);
        expect(median.median, sameAs(sortedMedian(values)), reason: '$values');
      }
    }
  });

  test('a sliding window: add the newest, remove the oldest', () {
    final random = Random(9);
    final median = RunningMedian();
    final window = <int>[];
    for (var step = 0; step < 5000; step++) {
      final value = random.nextInt(100);
      window.add(value);
      median.add(value);
      if (window.length > 31) median.remove(window.removeAt(0));
      expect(
          median.median, sortedMedian([for (final v in window) v.toDouble()]));
    }
  });

  test('empty, one value, and removing what is not there', () {
    final median = RunningMedian();
    expect(median.median, isNull);
    expect(median.remove(3), isFalse);
    median.add(3);
    expect(median.median, 3.0);
    expect(median.remove(4), isFalse);
    expect(median.median, 3.0);
    median.add(4);
    expect(median.median, 3.5);
    expect(median.remove(3), isTrue);
    expect(median.remove(4), isTrue);
    expect(median.isEmpty, isTrue);
    expect(median.median, isNull);
  });

  test('huge values average without overflowing', () {
    final median = RunningMedian()
      ..add(double.maxFinite)
      ..add(double.maxFinite);
    expect(median.median, double.maxFinite);
  });

  group('frames', frameTests);
}

/// Frame medians, checked against sorting the live values each time.
void frameTests() {
  final team = Column.strings('team');
  final score = Column.ints('score').nullable;
  final big = Column.longs('big');
  final ratio = Column.doubles('ratio').nullable;
  final level = Column.floats('level');

  List<ColumnData<Object?>> data(Random random, int rows) => [
        team.of([for (var i = 0; i < rows; i++) 't${random.nextInt(5)}']),
        score.of([
          for (var i = 0; i < rows; i++)
            random.nextInt(7) == 0 ? null : random.nextInt(50) - 20,
        ]),
        big.of([
          for (var i = 0; i < rows; i++)
            (random.nextBool() ? 1 : -1) * (1 << 60) + random.nextInt(9),
        ]),
        ratio.of([
          for (var i = 0; i < rows; i++)
            random.nextInt(9) == 0 ? null : random.nextDouble() * 10 - 5,
        ]),
        level.of([for (var i = 0; i < rows; i++) random.nextInt(9) / 4]),
      ];

  double? expected(DataFrame frame, Expr<num?> source) => sortedMedian([
        for (final value in frame.values(source))
          if (value != null) value.toDouble(),
      ]);

  test('one-off medians match sorting, deleted rows and nulls skipped', () {
    final random = Random(1);
    final frame = DataFrame.of(data(random, 3000), chunkSize: 128);
    frame.deleteWhere(score.lt(-15));
    for (final source in <Expr<num?>>[score, big, ratio, level, score * 2]) {
      expect(frame.median(source), expected(frame, source), reason: '$source');
      expect(frame.compute(source.median()), expected(frame, source));
    }
    // whole numbers past 2^53 compare exactly before the mean is taken
    final huge = DataFrame.of([
      big.of([(1 << 62) + 1, (1 << 62) + 3, (1 << 62) + 2]),
    ]);
    expect(huge.median(big), ((1 << 62) + 2).toDouble());
  });

  test('a tracked median follows adds, deletes, edits and copies', () {
    final random = Random(2);
    final frame = DataFrame.of(data(random, 500), chunkSize: 64);
    final tracked = [score.median(), ratio.median(), big.median()];
    for (final agg in tracked) {
      frame.track(agg);
      expect(frame.isTracked(agg), isTrue);
    }
    void check(DataFrame frame) {
      for (final source in <Expr<num?>>[score, ratio, big]) {
        expect(frame.median(source), expected(frame, source),
            reason: '$source');
      }
    }

    check(frame);
    for (var step = 0; step < 300; step++) {
      switch (random.nextInt(4)) {
        case 0:
          frame.add((row) => row
            ..set(team, 't9')
            ..set(score, random.nextInt(3) == 0 ? null : random.nextInt(60))
            ..set(big, random.nextInt(1000))
            ..set(ratio, random.nextDouble())
            ..set(level, 1.0));
        case 1:
          if (frame.length > 1) frame.deleteRow(random.nextInt(frame.length));
        case 2:
          frame.set(score, random.nextInt(frame.length),
              random.nextInt(4) == 0 ? null : random.nextInt(99) - 50);
        case 3:
          frame.set(ratio, random.nextInt(frame.length), random.nextDouble());
      }
      if (step % 25 == 0) check(frame);
    }
    check(frame);
    check(frame.sort([score.asc]));
    check(frame.filter(score.gt(0)));
    check(frame.concat(frame));
    frame.compact();
    check(frame);
    frame.untrack(score.median());
    expect(frame.isTracked(score.median()), isFalse);
    check(frame);
  });

  test('medians per group, one-off and live', () {
    final random = Random(3);
    final frame = DataFrame.of(data(random, 2000), chunkSize: 100);
    final scoreMedian = score.median();
    final ratioMedian = ratio.median(as: 'middle');
    Map<String, (double?, double?)> byTeam(DataFrame frame) => {
          for (final name in frame.values(team).toSet())
            name: (
              expected(frame.filter(team.eq(name)), score),
              expected(frame.filter(team.eq(name)), ratio),
            ),
        };
    Map<String, (double?, double?)> read(DataFrame grouped) => {
          for (var i = 0; i < grouped.length; i++)
            grouped.get(team, i): (
              grouped.get(scoreMedian.column, i),
              grouped.get(ratioMedian.column, i),
            ),
        };

    expect(read(frame.groupBy([team]).agg([scoreMedian, ratioMedian])),
        byTeam(frame));
    final live = frame.groupBy([team]).live([scoreMedian, ratioMedian]);
    for (var step = 0; step < 200; step++) {
      switch (random.nextInt(3)) {
        case 0:
          frame.deleteRow(random.nextInt(frame.length));
        case 1:
          frame.set(score, random.nextInt(frame.length), random.nextInt(9));
        case 2:
          frame.set(
              team, random.nextInt(frame.length), 't${random.nextInt(6)}');
      }
    }
    final now = read(live.toFrame());
    now.removeWhere((name, value) => value == (null, null));
    expect(now, byTeam(frame));
  });

  test('ranges refuse a median', () {
    final frame = DataFrame.of([
      score.of([1, 2, 3])
    ]);
    expect(() => frame.ranges(score.median()), throwsArgumentError);
  });
}
