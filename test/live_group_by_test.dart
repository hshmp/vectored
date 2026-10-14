import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

final team = Column.strings('team').nullable;
final level = Column.ints('level');
final pay = Column.doubles('pay').nullable;
final hours = Column.ints('hours');
final who = Column.strings('who');

final sumOfSquares = CommGroup<num, num, num>.of(
  identity: 0,
  lift: (x) => x * x,
  combine: (a, b) => a + b,
  inverse: (a) => -a,
  result: (s) => s,
);

final joined = Monoid<String, String, String>.of(
  identity: '',
  lift: (x) => '$x;',
  combine: (a, b) => '$a$b',
  result: (s) => s,
);

/// Rows of [frame] keyed by their key columns, so results can be compared
/// whatever order the groups appear in.
Map<String, Map<String, Object?>> _byKey(
        DataFrame frame, List<Column<Object?>> keys) =>
    {
      for (var i = 0; i < frame.length; i++)
        keys.map((key) => '${frame.rowAt(i)[key.name]}').join('|'):
            frame.rowAt(i),
    };

void main() {
  test('matches a fresh groupBy through random edits and compaction', () {
    final random = Random(8);
    final frame = DataFrame([team, level, pay, hours, who], chunkSize: 32);
    void addRow(int i) => frame.add((r) => r
      ..set(team, random.nextInt(6) == 0 ? null : 't${random.nextInt(5)}')
      ..set(level, random.nextInt(3))
      ..set(pay, random.nextInt(5) == 0 ? null : random.nextInt(9) * 0.5)
      ..set(hours, random.nextInt(40))
      ..set(who, 'p$i'));
    for (var i = 0; i < 200; i++) {
      addRow(i);
    }

    List<Agg<Object?>> aggs() => [
          Agg.count(),
          Agg.sum(hours),
          Agg.sum(pay),
          Agg.mean(pay),
          Agg.min(hours),
          Agg.max(pay),
          Agg.first(who),
          Agg.last(pay),
          Agg.fold(hours, sumOfSquares, Column.longs('sq')),
          Agg.fold(who, joined, Column.strings('names')),
        ];
    final groupings = [
      [team],
      [team, level],
    ];
    final lives = [
      for (final keys in groupings) frame.groupBy(keys).live(aggs()),
    ];

    var next = 200;
    for (var step = 0; step < 900; step++) {
      if (frame.length == 0 || random.nextInt(5) < 2) {
        addRow(next++);
      } else {
        frame.deleteRow(random.nextInt(frame.length));
      }
      if (step % 300 == 299) frame.compact();
      if (step % 60 == 0 || step == 899) {
        for (var g = 0; g < groupings.length; g++) {
          final keys = groupings[g];
          final expected = _byKey(frame.groupBy(keys).agg(aggs()), keys);
          final actual = _byKey(lives[g].toFrame(), keys);
          expect(actual.keys.toSet(), equals(expected.keys.toSet()),
              reason: 'groups at step $step');
          for (final key in expected.keys) {
            final want = expected[key]!;
            final got = actual[key]!;
            for (final name in want.keys) {
              final w = want[name];
              final a = got[name];
              if (w is double && a is double) {
                expect(a, closeTo(w, 1e-9), reason: '$key $name at $step');
              } else {
                expect(a, equals(w), reason: '$key $name at $step');
              }
            }
          }
          expect(lives[g].length, equals(expected.length));
        }
      }
    }
  });

  test('groups vanish when emptied and return when refilled', () {
    final frame = DataFrame.of([
      team.of(['a', 'b', 'a']),
      hours.of([1, 2, 3]),
    ]);
    final total = Agg.sum(hours);
    final live = frame.groupBy([team]).live([total]);
    frame.deleteRow(1);
    expect(live.toFrame().column(team).toList(), equals(['a']));
    expect(live.length, equals(1));

    frame.add((r) => r
      ..set(team, 'b')
      ..set(hours, 10));
    final result = live.toFrame();
    expect(result.column(team).toList(), equals(['a', 'b']));
    expect(result.column(total.column).toList(), equals([4, 10]));
  });

  test('close stops updates; removing a used column drops it', () {
    final frame = DataFrame.of([
      team.of(['a']),
      hours.of([1]),
    ]);
    final closed = frame.groupBy([team]).live([Agg.count()]);
    closed.close();
    frame.add((r) => r
      ..set(team, 'a')
      ..set(hours, 2));
    expect(closed.toFrame, throwsStateError);
    expect(() => closed.length, throwsStateError);

    final total = Agg.sum(hours);
    final live = frame.groupBy([team]).live([total]);
    expect(live.toFrame().column(total.column).toList(), equals([3]));
    frame.removeColumn(hours);
    // the dropped result no longer follows edits
    frame.add((r) => r.set(team, 'z'));
    expect(frame.length, equals(3));
  });

  test('rejects bad requests', () {
    final frame = DataFrame.of([
      team.of(['a']),
      hours.of([1]),
    ]);
    expect(() => frame.groupBy([team]).live([]), throwsArgumentError);
    expect(() => frame.groupBy([team]).live([Agg.sum(Column.ints('nope'))]),
        throwsArgumentError);
    expect(() => frame.groupBy([team]).live([Agg.count(), Agg.count()]),
        throwsArgumentError);
    final shared = DataFrame.fromSeries({
      hours: Series.fromInts('hours', [1])
    });
    expect(() => shared.groupBy([hours]).live([Agg.count()]), throwsStateError);
  });
}
