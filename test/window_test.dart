@TestOn('vm')
library;

import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final team = Column.strings('team');
  final value = Column.ints('value');
  final time = Column.dateTimes('time');

  final start = DateTime.utc(2026, 1, 1);

  double? quantileOf(List<int> values, double fraction) {
    if (values.isEmpty) return null;
    final sorted = [...values]..sort();
    final position = (sorted.length - 1) * fraction;
    final below = position.floor();
    final share = position - below;
    if (share == 0 || below == sorted.length - 1) {
      return sorted[below].toDouble();
    }
    final a = sorted[below].toDouble(), b = sorted[below + 1].toDouble();
    if (a == b) return a;
    if (share == 0.5) return a / 2 + b / 2;
    return a * (1 - share) + b * share;
  }

  /// Checks everything kept current against the rows [kept] alone.
  void checkAgainst(
    DataFrame frame,
    List<(String, int)> kept, {
    required LiveGroupBy live,
    required SortedIndex<int?> index,
    required RangeTotals<int> ranges,
  }) {
    final values = [for (final (_, v) in kept) v];
    expect(frame.length, kept.length);
    expect(frame.values(value), values);
    expect(frame.values(team), [for (final (t, _) in kept) t]);
    expect(frame.sum(value), values.fold(0, (a, b) => a + b));
    expect(frame.count(value), values.length);
    expect(frame.min(value), values.isEmpty ? null : values.reduce(min));
    expect(frame.max(value), values.isEmpty ? null : values.reduce(max));
    expect(frame.median(value), quantileOf(values, 0.5));
    expect(frame.quantile(value, 0.9), quantileOf(values, 0.9));

    // live groups: sums per team
    final want = <String, int>{};
    for (final (t, v) in kept) {
      want[t] = (want[t] ?? 0) + v;
    }
    final grouped = live.toFrame();
    final got = <String, int>{};
    for (var i = 0; i < grouped.length; i++) {
      final sum = grouped.get(value.sum().column, i);
      final count = grouped.get(Agg.count().column, i);
      if (count != 0) got[grouped.get(team, i)!] = sum;
    }
    expect(got, want);

    // the lowest three by the index
    final lowest = ([...values]..sort()).take(3).toList();
    expect(index.lowest(3).materialize().values(value), lowest);

    // ranges over every live row
    if (values.isNotEmpty) {
      expect(ranges.over(0, values.length - 1), frame.sum(value));
    }
  }

  test('keepLast keeps the newest rows and everything follows', () {
    final random = Random(3);
    final frame = DataFrame([team, value], chunkSize: 32)
      ..track(value.median())
      ..track(value.quantile(0.9));
    final live = frame.groupBy([team]).live([Agg.count(), value.sum()]);
    final index = frame.index<int?>(value);
    final ranges = frame.ranges(value.sum());
    frame.keepLast(100);

    final all = <(String, int)>[];
    for (var step = 0; step < 3000; step++) {
      final row = ('t${random.nextInt(4)}', random.nextInt(1000) - 300);
      all.add(row);
      frame.add((r) => r
        ..set(team, row.$1)
        ..set(value, row.$2));
      if (step % 97 == 0 || step == 2999) {
        final kept = all.length > 100 ? all.sublist(all.length - 100) : all;
        checkAgainst(frame, kept, live: live, index: index, ranges: ranges);
        // memory stays in proportion to the window
        expect(frame.physicalLength, lessThanOrEqualTo(100 + 2 * 32));
      }
    }
  });

  test('keepLast trims at once, and deletes inside the window count', () {
    final frame = DataFrame.of([
      team.of([for (var i = 0; i < 50; i++) 'a']),
      value.of([for (var i = 0; i < 50; i++) i]),
    ], chunkSize: 8);
    frame.keepLast(10);
    expect(frame.values(value), [for (var i = 40; i < 50; i++) i]);
    frame.deleteRow(0); // 40 leaves early
    for (var i = 50; i < 53; i++) {
      frame.add((r) => r
        ..set(team, 'a')
        ..set(value, i));
    }
    expect(frame.values(value), [for (var i = 43; i < 53; i++) i]);
    frame.keepAll();
    frame.add((r) => r
      ..set(team, 'a')
      ..set(value, 53));
    expect(frame.length, 11);
  });

  test('keepWithin keeps the latest span of time', () {
    final random = Random(5);
    final frame = DataFrame([team, value, time], chunkSize: 16)
      ..track(value.quantile(0.5));
    final live = frame.groupBy([team]).live([Agg.count(), value.sum()]);
    final index = frame.index<int?>(value);
    final ranges = frame.ranges(value.sum());
    const span = Duration(minutes: 10);
    frame.keepWithin(span, by: time);

    final all = <(String, int, DateTime)>[];
    var now = start;
    for (var step = 0; step < 2000; step++) {
      now = now.add(Duration(seconds: random.nextInt(30)));
      final row = ('t${random.nextInt(3)}', random.nextInt(100), now);
      all.add(row);
      frame.add((r) => r
        ..set(team, row.$1)
        ..set(value, row.$2)
        ..set(time, row.$3));
      if (step % 50 == 0 || step == 1999) {
        final cutoff = now.subtract(span);
        final kept = [
          for (final (t, v, at) in all)
            if (!at.isBefore(cutoff)) (t, v),
        ];
        checkAgainst(frame, kept, live: live, index: index, ranges: ranges);
      }
    }
  });

  test('rows already older than the window never join it', () {
    final frame = DataFrame([value, time]);
    frame.keepWithin(const Duration(minutes: 1), by: time);
    void add(int v, int seconds) => frame.add((r) => r
      ..set(value, v)
      ..set(time, start.add(Duration(seconds: seconds))));
    add(1, 0);
    add(2, 100);
    expect(frame.values(value), [2]); // the first fell out
    add(3, 30); // too old on arrival
    add(4, 90); // a little late, still inside
    expect(frame.values(value), [2, 4]);
  });

  test('windows refuse bad sizes and columns', () {
    final frame = DataFrame([value, time]);
    expect(() => frame.keepLast(-1), throwsRangeError);
    expect(() => frame.keepWithin(const Duration(seconds: -1), by: time),
        throwsArgumentError);
    expect(
        () => frame.keepWithin(const Duration(seconds: 1),
            by: Column.dateTimes('other')),
        throwsArgumentError);
  });

  test('a windowed table checkpoints to its .vctr file and reopens', () {
    final folder = Directory.systemTemp.createTempSync('vectored_window');
    addTearDown(() => folder.deleteSync(recursive: true));
    final path = '${folder.path}/feed.vctr';
    final first = DataFrame.of([
      team.of(['a', 'b']),
      value.of([1, 2]),
    ], chunkSize: 4);
    File(path).writeAsBytesSync(first.toVectored());

    final feed = VectoredFile.open(path)..keepLast(5);
    for (var i = 3; i <= 20; i++) {
      feed.add((r) => r
        ..set(team, i.isEven ? 'a' : 'b')
        ..set(value, i));
      if (i % 6 == 0) feed.saveChanges(); // a checkpoint now and then
    }
    feed.saveChanges();
    final reopened = VectoredFile.open(path);
    expect(reopened.values(value), [16, 17, 18, 19, 20]);
    expect(reopened.sum(value), feed.sum(value));
  }, testOn: 'vm');
}
