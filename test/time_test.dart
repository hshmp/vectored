import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final at = Column.dateTimes('at').nullable;
  final day = Column.dates('day');
  final took = Column.durations('took').nullable;
  final tag = Column.strings('tag');

  // instants from 1600 to 2400, so negative epochs and leap rules are hit
  DateTime randomInstant(Random random) => DateTime.fromMicrosecondsSinceEpoch(
      (random.nextDouble() * 25e15 - 11.7e15).round(),
      isUtc: true);

  DataFrame frameOf(List<DateTime?> instants, {int chunkSize = 16}) =>
      DataFrame.of([at.of(instants)], chunkSize: chunkSize);

  group('storage', () {
    test('values keep their instant, date or length and read back typed', () {
      final local = DateTime(2024, 3, 10, 9, 30);
      final frame = DataFrame.of([
        at.of([local, null, DateTime.utc(1969, 12, 31, 23, 59, 59, 999, 999)]),
        day.of(
            [DateTime(2024, 3, 10), DateTime.utc(1900, 2, 28), DateTime(2400)]),
        took.of([
          const Duration(minutes: 90),
          null,
          -const Duration(microseconds: 1)
        ]),
        tag.of(['a', 'b', 'c']),
      ]);
      expect(frame.schema.toString(),
          equals('{at: DateTime?, day: Date, took: Duration?, tag: String}'));
      final DateTime? first = frame.get(at, 0);
      expect(first, equals(local.toUtc()));
      expect(first!.isUtc, isTrue);
      expect(frame.get(at, 1), isNull);
      expect(frame.get(at, 2)!.microsecondsSinceEpoch, equals(-1));
      expect(
          frame.column(day).toList(),
          equals([
            DateTime.utc(2024, 3, 10),
            DateTime.utc(1900, 2, 28),
            DateTime.utc(2400),
          ]));
      expect(frame.get(took, 2), equals(-const Duration(microseconds: 1)));
      expect(frame.rowAt(0)['took'], equals(const Duration(minutes: 90)));
    });

    test('a date with a time of day is rejected, not cut short', () {
      final frame = DataFrame([day]);
      expect(() => frame.add((r) => r.set(day, DateTime(2024, 3, 10, 12))),
          throwsArgumentError);
      expect(frame.length, equals(0));
      expect(
          () => DataFrame.of([
                day.of([DateTime.utc(2024, 1, 1, 0, 0, 1)])
              ]),
          throwsArgumentError);
    });

    test('types survive filter, sort, compact, concat and views', () {
      final random = Random(1);
      final values = [for (var i = 0; i < 100; i++) randomInstant(random)];
      final frame = DataFrame.of([
        at.of(values),
        took.of([for (var i = 0; i < 100; i++) Duration(seconds: i - 50)]),
      ], chunkSize: 8);
      for (var i = 0; i < 30; i++) {
        frame.deleteRow(random.nextInt(frame.length));
      }
      final live = frame.values(at);
      frame.compact();
      expect(frame.values(at), equals(live));
      expect(frame.filter(at.isNotNull).values(at), equals(live));
      final sorted = [...live.whereType<DateTime>()]..sort();
      expect(frame.sort([at.asc]).values(at), equals(sorted));
      expect(
          frame.top(3, [at.desc]).values(at), equals(sorted.reversed.take(3)));
      expect(frame.concat(frame).values(at), equals([...live, ...live]));
      expect(frame.view(took.gt(Duration.zero)).materialize().values(took),
          everyElement(isA<Duration>()));
      expect(frame.toSeries(at), isA<DateTimeSeries>());
    });
  });

  group('parts and rounding', () {
    final random = Random(2);
    final instants = [for (var i = 0; i < 400; i++) randomInstant(random)];
    final frame = frameOf(instants);

    int dayOfYear(DateTime v) =>
        DateTime.utc(v.year, v.month, v.day)
            .difference(DateTime.utc(v.year))
            .inDays +
        1;

    void checkParts(ZonedTime? zone, DateTime Function(DateTime) view) {
      final parts = {
        'year': (zone?.year ?? at.year, (DateTime v) => v.year),
        'quarter': (
          zone?.quarter ?? at.quarter,
          (DateTime v) => (v.month - 1) ~/ 3 + 1
        ),
        'month': (zone?.month ?? at.month, (DateTime v) => v.month),
        'day': (zone?.day ?? at.day, (DateTime v) => v.day),
        'weekday': (zone?.weekday ?? at.weekday, (DateTime v) => v.weekday),
        'dayOfYear': (zone?.dayOfYear ?? at.dayOfYear, dayOfYear),
        'hour': (zone?.hour ?? at.hour, (DateTime v) => v.hour),
        'minute': (zone?.minute ?? at.minute, (DateTime v) => v.minute),
        'second': (zone?.second ?? at.second, (DateTime v) => v.second),
        'millisecond': (
          zone?.millisecond ?? at.millisecond,
          (DateTime v) => v.millisecond
        ),
      };
      for (final MapEntry(key: name, value: (expr, reference))
          in parts.entries) {
        expect(frame.values(expr),
            equals([for (final v in instants) reference(view(v))]),
            reason: '$zone $name');
      }
      expect(
          frame.values(zone?.date ?? at.date),
          equals([
            for (final v in instants)
              DateTime.utc(view(v).year, view(v).month, view(v).day)
          ]),
          reason: '$zone date');
    }

    test('UTC parts match DateTime', () => checkParts(null, (v) => v));

    test('fixed offsets read the shifted clock', () {
      const offset = Duration(hours: -9, minutes: -30);
      checkParts(
          at.atOffset(offset),
          (v) => DateTime.fromMicrosecondsSinceEpoch(
              v.microsecondsSinceEpoch + offset.inMicroseconds,
              isUtc: true));
    });

    test('local time reads the device clock', () {
      final recent = [
        for (final v in instants)
          if (v.year > 1971 && v.year < 2037) v
      ];
      final localFrame = frameOf(recent);
      expect(localFrame.values(at.local.hour),
          equals([for (final v in recent) v.toLocal().hour]));
      expect(
          localFrame.values(at.local.date),
          equals([
            for (final v in recent)
              DateTime.utc(v.toLocal().year, v.toLocal().month, v.toLocal().day)
          ]));
    });

    test('startOf rounds down to each unit', () {
      DateTime reference(TimeUnit unit, DateTime v) => switch (unit) {
            TimeUnit.year => DateTime.utc(v.year),
            TimeUnit.quarter =>
              DateTime.utc(v.year, (v.month - 1) ~/ 3 * 3 + 1),
            TimeUnit.month => DateTime.utc(v.year, v.month),
            TimeUnit.week =>
              DateTime.utc(v.year, v.month, v.day - (v.weekday - 1)),
            TimeUnit.day => DateTime.utc(v.year, v.month, v.day),
            TimeUnit.hour => DateTime.utc(v.year, v.month, v.day, v.hour),
            TimeUnit.minute =>
              DateTime.utc(v.year, v.month, v.day, v.hour, v.minute),
            TimeUnit.second =>
              DateTime.utc(v.year, v.month, v.day, v.hour, v.minute, v.second),
            TimeUnit.millisecond => DateTime.utc(v.year, v.month, v.day, v.hour,
                v.minute, v.second, v.millisecond),
            TimeUnit.microsecond => v,
          };
      for (final unit in TimeUnit.values) {
        expect(frame.values(at.startOf(unit)),
            equals([for (final v in instants) reference(unit, v)]),
            reason: '$unit');
      }
      // in local time, a whole-hour start is a real local hour
      final recent = frameOf([DateTime.utc(2024, 7, 1, 12, 34, 56)]);
      final start = recent.values(at.local.startOf(TimeUnit.hour)).single!;
      expect(start.toLocal().minute, equals(0));
      expect(start.toLocal().hour,
          equals(DateTime.utc(2024, 7, 1, 12, 34, 56).toLocal().hour));
    });

    test('addMonths keeps the clock and clamps to the month end', () {
      final cases = DataFrame.of([
        at.of([
          DateTime.utc(2024, 1, 31, 8),
          DateTime.utc(2023, 1, 31),
          DateTime.utc(2024, 2, 29, 23, 59),
          DateTime.utc(-1, 12, 15),
        ]),
      ]);
      expect(
          cases.values(at.addMonths(1)),
          equals([
            DateTime.utc(2024, 2, 29, 8),
            DateTime.utc(2023, 2, 28),
            DateTime.utc(2024, 3, 29, 23, 59),
            DateTime.utc(0, 1, 15),
          ]));
      expect(cases.values(at.addYears(1))[2],
          equals(DateTime.utc(2025, 2, 28, 23, 59)));
      expect(cases.values(at.addMonths(-13))[0],
          equals(DateTime.utc(2022, 12, 31, 8)));
    });

    test('dates have parts but no time zone', () {
      final dates = DataFrame.of([
        day.of([DateTime(2024, 3, 10), DateTime(1999, 12, 31)])
      ]);
      expect(dates.values(day.weekday), equals([7, 5]));
      expect(dates.values(day.atOffset(const Duration(hours: 12)).day),
          equals([10, 31]));
      expect(dates.values(day.startOf(TimeUnit.month)),
          equals([DateTime.utc(2024, 3), DateTime.utc(1999, 12)]));
      expect(dates.values(day.addMonths(2)),
          equals([DateTime.utc(2024, 5, 10), DateTime.utc(2000, 2, 29)]));
    });
  });

  group('arithmetic', () {
    test('instants and durations add, subtract and differ like Dart', () {
      final random = Random(3);
      final instants = [for (var i = 0; i < 100; i++) randomInstant(random)];
      final lengths = [
        for (var i = 0; i < 100; i++)
          i % 9 == 0
              ? null
              : Duration(
                  microseconds: random.nextInt(1 << 30) * 1024 - (1 << 39))
      ];
      final frame = DataFrame.of([at.of(instants), took.of(lengths)]);
      final anchor = DateTime.utc(2000, 1, 1, 12);
      expect(
          frame.values(at + const Duration(days: 1, hours: 3)),
          equals([
            for (final v in instants) v.add(const Duration(days: 1, hours: 3))
          ]));
      expect(
          frame.values(at - took),
          equals([
            for (var i = 0; i < 100; i++)
              lengths[i] == null ? null : instants[i].subtract(lengths[i]!)
          ]));
      expect(frame.values(at.difference(anchor)),
          equals([for (final v in instants) v.difference(anchor)]));
      expect(
          frame.values(took * 3 + const Duration(seconds: 1)),
          equals([
            for (final d in lengths)
              d == null ? null : d * 3 + const Duration(seconds: 1)
          ]));
      expect(frame.values(-took),
          equals([for (final d in lengths) d == null ? null : -d]));
      for (final (expr, reference) in [
        (took.inDays, (Duration d) => d.inDays),
        (took.inHours, (Duration d) => d.inHours),
        (took.inMinutes, (Duration d) => d.inMinutes),
        (took.inSeconds, (Duration d) => d.inSeconds),
        (took.inMilliseconds, (Duration d) => d.inMilliseconds),
        (took.inMicroseconds, (Duration d) => d.inMicroseconds),
      ]) {
        expect(frame.values(expr),
            equals([for (final d in lengths) d == null ? null : reference(d)]));
      }
      expect(frame.values(at.millisecondsSinceEpoch),
          equals([for (final v in instants) v.millisecondsSinceEpoch]));
    });

    test('dates plus whole days stay dates; finer steps give instants', () {
      final dates = DataFrame.of([
        day.of([DateTime(2024, 2, 28)])
      ]);
      final next = day + const Duration(days: 2);
      expect(dates.values(next), equals([DateTime.utc(2024, 3, 1)]));
      expect(next.column.kind, equals(ColumnKind.dates));
      final later = day + const Duration(hours: 36);
      expect(dates.values(later), equals([DateTime.utc(2024, 2, 29, 12)]));
      expect(later.column.kind, equals(ColumnKind.dateTimes));
      expect(dates.values(day.difference(DateTime(2024, 1, 1))),
          equals([const Duration(days: 58)]));
    });

    test('whole numbers become instants and durations', () {
      final seconds = Column.longs('seconds');
      final frame = DataFrame.of([
        seconds.of([0, 1700000000, -1])
      ]);
      expect(
          frame.values(seconds.toDateTime(TimeUnit.second)),
          equals([
            DateTime.utc(1970),
            DateTime.fromMillisecondsSinceEpoch(1700000000000, isUtc: true),
            DateTime.utc(1969, 12, 31, 23, 59, 59),
          ]));
      expect(frame.values(seconds.toDuration(TimeUnit.minute))[1],
          equals(const Duration(minutes: 1700000000)));
      expect(() => seconds.toDateTime(TimeUnit.month), throwsArgumentError);
    });

    test('mismatched kinds fail when the expression is built', () {
      expect(() => at + 5, throwsArgumentError);
      expect(() => at.difference(day), throwsArgumentError);
      expect(() => took + at, throwsArgumentError);
    });
  });

  group('filters and aggregations', () {
    test('comparisons match DateTime ordering', () {
      final random = Random(4);
      final instants = [
        for (var i = 0; i < 300; i++) i % 7 == 0 ? null : randomInstant(random)
      ];
      final frame = frameOf(instants);
      final pivot = DateTime.utc(2000);
      final end = DateTime.utc(2100);
      int count(bool Function(DateTime v) test) =>
          instants.whereType<DateTime>().where(test).length;
      expect(frame.filter(at > pivot).length,
          equals(count((v) => v.isAfter(pivot))));
      expect(frame.filter(at.isBefore(pivot)).length,
          equals(count((v) => v.isBefore(pivot))));
      expect(frame.filter(at.between(pivot, end)).length,
          equals(count((v) => !v.isBefore(pivot) && !v.isAfter(end))));
      expect(frame.filter(at.year.eq(2000)).length,
          equals(count((v) => v.year == 2000)));
      // a local DateTime finds the same instant
      final target = instants[1]!;
      expect(frame.filter(at.eq(target.toLocal())).length, equals(1));
      expect(frame.filter(at.isIn([target.toLocal(), null])).length,
          equals(1 + instants.where((v) => v == null).length));
      expect(frame.filter(at.satisfies((v) => v!.isUtc)).length,
          equals(count((_) => true)));
    });

    test('dates compare with dates and refuse times of day', () {
      final dates = DataFrame.of([
        day.of([
          DateTime(2024, 3, 9),
          DateTime(2024, 3, 10),
          DateTime(2024, 3, 11)
        ])
      ]);
      expect(dates.filter(day >= DateTime(2024, 3, 10)).length, equals(2));
      expect(dates.filter(day.eq(DateTime(2024, 3, 10))).length, equals(1));
      expect(() => day > DateTime(2024, 3, 10, 12), throwsArgumentError);
      expect(() => day.eq(DateTime(2024, 3, 10, 0, 1)), throwsArgumentError);
      expect(() => day > at, throwsArgumentError);
    });

    test('min, max, sums and means stay live through edits', () {
      final random = Random(5);
      final rows = <(DateTime?, Duration?)>[
        for (var i = 0; i < 80; i++)
          (
            i % 6 == 0 ? null : randomInstant(random),
            i % 5 == 0 ? null : Duration(seconds: random.nextInt(10000) - 2000)
          )
      ];
      final frame = DataFrame([at, took], chunkSize: 8);
      void add((DateTime?, Duration?) row) => frame.add((r) => r
        ..set(at, row.$1)
        ..set(took, row.$2));
      rows.forEach(add);
      final earliest = at.min();
      final latest = at.max();
      final span = latest.difference(earliest);
      final total = took.sum();
      final average = took.mean();
      for (final agg in [earliest, latest, total, average]) {
        frame.track(agg);
        expect(frame.isTracked(agg), isTrue);
      }

      for (var step = 0; step < 200; step++) {
        if (random.nextBool()) {
          final row =
              (randomInstant(random), Duration(seconds: random.nextInt(500)));
          add(row);
          rows.add(row);
        } else if (rows.isNotEmpty) {
          final at = random.nextInt(rows.length);
          frame.deleteRow(at);
          rows.removeAt(at);
        }
        if (step % 25 != 0) continue;
        final times = rows.map((r) => r.$1).whereType<DateTime>().toList()
          ..sort();
        final lengths = rows.map((r) => r.$2).whereType<Duration>().toList();
        final sum = lengths.fold(Duration.zero, (a, b) => a + b);
        expect(frame.compute(earliest), equals(times.firstOrNull));
        expect(frame.compute(latest), equals(times.lastOrNull));
        expect(frame.compute(span),
            equals(times.isEmpty ? null : times.last.difference(times.first)));
        expect(frame.compute(total), equals(sum));
        expect(
            frame.compute(average),
            equals(lengths.isEmpty
                ? null
                : Duration(
                    microseconds:
                        (sum.inMicroseconds / lengths.length).round())));
      }
    });

    test('group by day, month or hour, plain and live', () {
      final random = Random(6);
      final rows = <(DateTime?, Duration?)>[
        for (var i = 0; i < 200; i++)
          (
            i % 11 == 0
                ? null
                : DateTime.utc(2024, 1, 1)
                    .add(Duration(minutes: random.nextInt(60 * 24 * 90))),
            Duration(minutes: random.nextInt(120))
          )
      ];
      final frame = DataFrame([at, took], chunkSize: 32);
      for (final row in rows) {
        frame.add((r) => r
          ..set(at, row.$1)
          ..set(took, row.$2));
      }
      final month = at.startOf(TimeUnit.month);
      final total = took.sum();
      final live = frame.groupBy([at.date]).live([Agg.count(), total]);

      void verify(DataFrame result, Expr<DateTime?> key,
          DateTime? Function(DateTime v) bucket) {
        final expected = <DateTime?, (int, Duration)>{};
        for (final (time, length) in rows) {
          final k = time == null ? null : bucket(time);
          final (n, sum) = expected[k] ?? (0, Duration.zero);
          expected[k] = (n + 1, sum + length!);
        }
        expect(result.length, equals(expected.length));
        for (var i = 0; i < result.length; i++) {
          final k = result.get(key.column, i);
          expect(result.get(Agg.count().column, i), equals(expected[k]!.$1));
          expect(result.get(total.column, i), equals(expected[k]!.$2));
        }
      }

      DateTime dateOf(DateTime v) => DateTime.utc(v.year, v.month, v.day);
      verify(frame.groupBy([month]).agg([Agg.count(), total]), month,
          (v) => DateTime.utc(v.year, v.month));
      verify(
          frame.groupBy([at.date]).agg([Agg.count(), total]), at.date, dateOf);
      for (var i = 0; i < 50; i++) {
        final at = random.nextInt(rows.length);
        frame.deleteRow(at);
        rows.removeAt(at);
      }
      verify(live.toFrame(), at.date, dateOf);
      final byHour = frame.groupBy([at.hour]).count();
      expect(byHour.values(at.hour.column).whereType<int>(),
          everyElement(inInclusiveRange(0, 23)));
    });

    test('sorted indexes answer time ranges', () {
      final random = Random(7);
      final instants = [for (var i = 0; i < 200; i++) randomInstant(random)];
      final frame = frameOf(instants);
      final index = frame.index(at);
      final from = DateTime.utc(1900);
      final to = DateTime.utc(2000);
      final expected = instants
          .where((v) => !v.isBefore(from) && !v.isAfter(to))
          .toList()
        ..sort();
      expect(
          index.between(from, to).materialize().values(at), equals(expected));
      final byDay = frame.index(at.date);
      expect(
          byDay.highest(1).materialize().values(at.date).single,
          equals(DateTime.utc(
              instants.reduce((a, b) => a.isAfter(b) ? a : b).year,
              instants.reduce((a, b) => a.isAfter(b) ? a : b).month,
              instants.reduce((a, b) => a.isAfter(b) ? a : b).day)));
    });

    test('orElse and where take matching values only', () {
      final frame = frameOf([DateTime.utc(2024), null]);
      final epoch = DateTime.utc(1970);
      expect(
          frame.values(at.orElse(epoch)), equals([DateTime.utc(2024), epoch]));
      expect(frame.values(at.where(at.year.gt(2000), otherwise: epoch)),
          equals([DateTime.utc(2024), epoch]));
      expect(() => day.orElse(DateTime(2024, 1, 1, 9)), throwsArgumentError);
      expect(() => at.where(at.isNull, otherwise: const Duration(days: 1)),
          throwsArgumentError);
    });
  });

  group('formatting and parsing', () {
    final sample = DateTime.utc(2024, 3, 9, 7, 5, 4, 32, 1);

    test('patterns write every field', () {
      String f(String pattern) => DateTimeFormat(pattern).format(sample);
      expect(f('yyyy-MM-dd HH:mm:ss'), equals('2024-03-09 07:05:04'));
      expect(f('d/M/yy'), equals('9/3/24'));
      expect(f('EEE d MMM yyyy'), equals('Sat 9 Mar 2024'));
      expect(f('EEEE, MMMM d'), equals('Saturday, March 9'));
      expect(f('h:mm a'), equals('7:05 AM'));
      expect(
          f("yyyy-MM-dd'T'HH:mm:ss.SSSZ"), equals('2024-03-09T07:05:04.032Z'));
      expect(f('ss.SSSSSS'), equals('04.032001'));
      expect(f("HH 'o''clock'"), equals("07 o'clock"));
      expect(
          DateTimeFormat('HH:mm Z')
              .format(sample, offset: const Duration(hours: 5, minutes: 30)),
          equals('07:05 +05:30'));
      expect(DateTimeFormat.iso.format(sample),
          equals('2024-03-09T07:05:04.032001Z'));
      expect(DateTimeFormat.iso.format(DateTime.utc(2024)),
          equals('2024-01-01T00:00:00Z'));
      expect(() => DateTimeFormat('yyyy-QQ'), throwsArgumentError);
    });

    test('formatted text parses back to the same instant', () {
      final random = Random(8);
      final patterns = [
        "yyyy-MM-dd'T'HH:mm:ss.SSSSSSZ",
        'dd/MM/yyyy HH:mm:ss.SSSSSS ZZ',
        'EEEE MMMM d yyyy h:mm:ss.SSSSSS a Z',
      ];
      for (var i = 0; i < 200; i++) {
        final value = DateTime.fromMicrosecondsSinceEpoch(
            (random.nextDouble() * 6e15).round(),
            isUtc: true);
        for (final pattern in patterns) {
          final format = DateTimeFormat(pattern);
          expect(format.parse(format.format(value)), equals(value),
              reason: pattern);
        }
        expect(DateTimeFormat.iso.parse(DateTimeFormat.iso.format(value)),
            equals(value));
      }
    });

    test('reading is forgiving where safe and strict where not', () {
      final format = DateTimeFormat('d MMM yyyy h:mm a');
      expect(format.tryParse('9   mar 2024 7:05 pm'),
          equals(DateTime.utc(2024, 3, 9, 19, 5)));
      expect(format.tryParse('9 MARCH 2024 12:00 AM'),
          equals(DateTime.utc(2024, 3, 9)));
      expect(format.tryParse('30 Feb 2024 7:05 PM'), isNull);
      expect(format.tryParse('9 Mar 2024 13:05 PM'), isNull);
      expect(format.tryParse('9 Mar 2024 7:05 PM extra'), isNull);
      expect(DateTimeFormat('dd/MM/yy').tryParse('09/03/69'),
          equals(DateTime.utc(2069, 3, 9)));
      expect(DateTimeFormat('dd/MM/yy').tryParse('09/03/70'),
          equals(DateTime.utc(1970, 3, 9)));
      expect(DateTimeFormat('yyyyMMdd').tryParse('20240309'),
          equals(DateTime.utc(2024, 3, 9)));
      expect(DateTimeFormat('HH:mm Z').tryParse('07:05 +0530'),
          equals(DateTime.utc(1970, 1, 1, 1, 35)));
      expect(() => DateTimeFormat('yyyy').parse('24x'), throwsFormatException);
      expect(
          DateTimeFormat('yyyy-MM-dd HH:mm')
              .tryParse('2024-03-09 07:05', local: true),
          equals(DateTime(2024, 3, 9, 7, 5)));
      for (final (text, expected) in [
        ('2024-03-09', DateTime.utc(2024, 3, 9)),
        ('2024-03-09T07:05', DateTime.utc(2024, 3, 9, 7, 5)),
        ('2024-03-09 07:05:04.5', DateTime.utc(2024, 3, 9, 7, 5, 4, 500)),
        ('2024-03-09T07:05:04+02:00', DateTime.utc(2024, 3, 9, 5, 5, 4)),
        (
          '2024-03-09T07:05:04.123456789Z',
          DateTime.utc(2024, 3, 9, 7, 5, 4, 123, 456)
        ),
      ]) {
        expect(DateTimeFormat.iso.tryParse(text), equals(expected),
            reason: text);
      }
      expect(DateTimeFormat.iso.tryParse('2024-13-01'), isNull);
      expect(DateTimeFormat.iso.tryParse('9 Mar 2024'), isNull);
    });

    test('messy text columns parse through several formats in one pass', () {
      final raw = Column.strings('raw').nullable;
      final frame = DataFrame.of([
        raw.of([
          '2024-03-10',
          '10/03/2024',
          'Mar 10, 2024 5:30 PM',
          'not a date',
          null,
          '2024-03-10T23:30:00-05:00',
        ]),
      ]);
      final parsed = raw.toDateTime(formats: [
        'yyyy-MM-dd',
        'dd/MM/yyyy',
        'MMM d, yyyy h:mm a',
        "yyyy-MM-dd'T'HH:mm:ssZ"
      ]);
      expect(
          frame.values(parsed),
          equals([
            DateTime.utc(2024, 3, 10),
            DateTime.utc(2024, 3, 10),
            DateTime.utc(2024, 3, 10, 17, 30),
            null,
            null,
            DateTime.utc(2024, 3, 11, 4, 30),
          ]));
      // the rows that had text but didn't fit
      expect(frame.filter(raw.isNotNull & parsed.isNull).values(raw),
          equals(['not a date']));
      // dates are taken as written, whatever the offset
      expect(
          frame.values(
              raw.toDate(formats: ['yyyy-MM-dd', "yyyy-MM-dd'T'HH:mm:ssZ"])),
          equals([
            DateTime.utc(2024, 3, 10),
            null,
            null,
            null,
            null,
            DateTime.utc(2024, 3, 10)
          ]));
      expect(frame.values(raw.toDateTime())[5],
          equals(DateTime.utc(2024, 3, 11, 4, 30)));
      // and back to text, in any zone
      final stored =
          frame.addColumnFrom(Column.dateTimes('stored').nullable, parsed);
      expect(frame.values(stored.format('yyyy-MM-dd HH:mm'))[2],
          equals('2024-03-10 17:30'));
      expect(
          frame.values(
              stored.atOffset(const Duration(hours: -5)).format('HH:mm Z'))[5],
          equals('23:30 -05:00'));
      expect(frame.values(stored.format())[0], equals('2024-03-10T00:00:00Z'));
      expect(
          frame.values(stored.local.format('yyyy-MM-dd HH:mm'))[2],
          equals(DateTimeFormat('yyyy-MM-dd HH:mm')
              .format(DateTime.utc(2024, 3, 10, 17, 30).toLocal())));
    });
  });
}
