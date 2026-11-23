part of 'data_frame.dart';

// storage

const int _microsPerSecond = 1000000;
const int _microsPerMinute = 60 * _microsPerSecond;
const int _microsPerHour = 60 * _microsPerMinute;
const int _microsPerDay = 24 * _microsPerHour;

/// The stored int for a temporal [value] in a column of [kind]; stored
/// ints pass straight through.
int _encodeTime(ColumnKind kind, Object value) {
  if (value is int) return value;
  return switch (kind) {
    ColumnKind.dateTimes => (value as DateTime).microsecondsSinceEpoch,
    ColumnKind.dates => DateSeries.isDate(value as DateTime)
        ? DateSeries.encode(value)
        : throw ArgumentError.value(
            value,
            'value',
            'Dates have no time of day; compare with a date such as '
                'DateTime(2024, 3, 10), or use .date on a date-time'),
    ColumnKind.durations => (value as Duration).inMicroseconds,
    _ => throw StateError('Not a temporal kind'),
  };
}

/// The value read back for stored [raw] in a column of [kind].
Object _decodeTime(ColumnKind kind, int raw) => switch (kind) {
      ColumnKind.dateTimes => DateTimeSeries.decode(raw),
      ColumnKind.dates => DateSeries.decode(raw),
      ColumnKind.durations => DurationSeries.decode(raw),
      _ => throw StateError('Not a temporal kind'),
    };

/// [value] as it reads back once stored in a column of [kind], so a
/// computed value and a stored one compare equal.
Object? _normalizeTime(ColumnKind kind, Object? value) =>
    value == null || !kind.isTemporal
        ? value
        : _decodeTime(kind, _encodeTime(kind, value));

int _floorDiv(int a, int b) => (a - a % b) ~/ b;

// calendar arithmetic on day numbers, from Howard Hinnant's algorithms

/// Days since 1970-01-01 for a proleptic Gregorian date.
int _daysFromCivil(int year, int month, int day) {
  final y = month <= 2 ? year - 1 : year;
  final era = (y >= 0 ? y : y - 399) ~/ 400;
  final yoe = y - era * 400;
  final doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) ~/ 5 + day - 1;
  final doe = yoe * 365 + yoe ~/ 4 - yoe ~/ 100 + doy;
  return era * 146097 + doe - 719468;
}

/// The (year, month, day) of [days] since 1970-01-01.
(int, int, int) _civilFromDays(int days) {
  final z = days + 719468;
  final era = (z >= 0 ? z : z - 146096) ~/ 146097;
  final doe = z - era * 146097;
  final yoe = (doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365;
  final doy = doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100);
  final mp = (5 * doy + 2) ~/ 153;
  final day = doy - (153 * mp + 2) ~/ 5 + 1;
  final month = mp + (mp < 10 ? 3 : -9);
  return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, day);
}

int _daysInMonth(int year, int month) =>
    _daysFromCivil(
        month == 12 ? year + 1 : year, month == 12 ? 1 : month + 1, 1) -
    _daysFromCivil(year, month, 1);

/// A unit of calendar or clock time.
enum TimeUnit {
  microsecond(1),
  millisecond(1000),
  second(_microsPerSecond),
  minute(_microsPerMinute),
  hour(_microsPerHour),
  day(_microsPerDay),

  /// Weeks start on Monday.
  week(7 * _microsPerDay),
  month(null),
  quarter(null),
  year(null);

  final int? _micros;

  const TimeUnit(this._micros);

  bool get _isCalendar => index >= TimeUnit.day.index;
}

// expression nodes

/// Temporal values seen as their stored ints: microseconds for instants
/// and durations, days for dates.
final class _Raw<T> extends Expr<T> {
  final Expr<Object?> source;

  _Raw(this.source);

  @override
  String get name => source.name;

  @override
  ColumnKind get _kind => _storageKind(source._kind);

  @override
  bool get _nullable => source._nullable;

  @override
  Iterable<Column<Object?>> get _columns => source._columns;

  @override
  Series<Object?> _series(_FrameSegment chunk) => _untag(source._series(chunk));

  @override
  Object? _valueAt(_FrameSegment chunk, int row) {
    final value = source._valueAt(chunk, row);
    return value == null ? null : _encodeTime(source._kind, value);
  }

  @override
  bool operator ==(Object other) => other is _Raw && other.source == source;

  @override
  int get hashCode => Object.hash(_Raw, source);

  @override
  String toString() => 'raw($source)';
}

/// Whole numbers read as temporal values of [kind], in stored form.
final class _AsTime<T> extends Expr<T> {
  final Expr<Object?> inner;
  final ColumnKind kind;

  _AsTime(this.inner, this.kind);

  @override
  String get name => inner.name;

  @override
  ColumnKind get _kind => kind;

  @override
  bool get _nullable => inner._nullable;

  @override
  Iterable<Column<Object?>> get _columns => inner._columns;

  @override
  Series<Object?> _series(_FrameSegment chunk) {
    final series = inner._series(chunk);
    if (kind == ColumnKind.dates && series is LongSeries) {
      return _retag(
          kind,
          IntSeries(series.name,
              IntTensor.wrap(Int32List.fromList(_wholeValues(series))),
              nulls: series.nulls));
    }
    if (kind != ColumnKind.dates && series is IntSeries) {
      return _retag(
          kind,
          LongSeries(series.name,
              LongTensor.wrap(Int64List.fromList(_wholeValues(series))),
              nulls: series.nulls));
    }
    return _retag(kind, series);
  }

  @override
  Object? _valueAt(_FrameSegment chunk, int row) {
    final value = inner._valueAt(chunk, row);
    return value == null ? null : _decodeTime(kind, value as int);
  }

  @override
  bool operator ==(Object other) =>
      other is _AsTime && other.inner == inner && other.kind == kind;

  @override
  int get hashCode => Object.hash(_AsTime, inner, kind);

  @override
  String toString() => '$inner as ${kind.label}';
}

/// Microseconds since the epoch for an instant or date expression.
Expr<int?> _microsOf(Expr<Object?> source) => source._kind == ColumnKind.dates
    ? _Raw<int?>(source) * _microsPerDay
    : _Raw<int?>(source);

/// How a [ZonedTime] reads its instants.
sealed class _Zone {
  const _Zone();
}

final class _Utc extends _Zone {
  const _Utc();

  @override
  String toString() => 'utc';
}

final class _Offset extends _Zone {
  final int micros;

  const _Offset(this.micros);

  @override
  bool operator ==(Object other) => other is _Offset && other.micros == micros;

  @override
  int get hashCode => micros.hashCode;

  @override
  String toString() => 'offset $micros';
}

final class _Local extends _Zone {
  const _Local();

  @override
  String toString() => 'local';
}

/// A value computed from each row of a date, time or text expression.
///
/// [slow] works on the value as read in the zone; [fast], when given,
/// works on the stored microseconds (shifted into a fixed zone) and gives
/// the result in stored form, with no objects made per row.
final class _TimeMap<T> extends Expr<T> {
  final Expr<Object?> source;
  final String part;
  final ColumnKind kind;
  final _Zone zone;
  final Object? Function(Object value) slow;
  final int Function(int micros)? fast;
  final bool mayFail;

  // what the computation is, for equality: same part, same arguments
  final Object key;

  _TimeMap(this.source, this.part, this.kind, this.zone, this.slow,
      {this.fast, this.mayFail = false, Object? key})
      : key = key ?? part;

  @override
  String get name => '${source.name}_$part';

  @override
  ColumnKind get _kind => kind;

  @override
  bool get _nullable => source._nullable || mayFail;

  @override
  Iterable<Column<Object?>> get _columns => source._columns;

  bool get _datesIn => source._kind == ColumnKind.dates;

  int get _shift => switch (zone) {
        _Offset(:final micros) when !_datesIn => micros,
        _ => 0,
      };

  /// [value] as read in this zone.
  Object _inZone(Object value) {
    if (value is! DateTime || _datesIn) return value;
    return switch (zone) {
      _Utc() => value,
      _Offset(:final micros) => DateTime.fromMicrosecondsSinceEpoch(
          value.microsecondsSinceEpoch + micros,
          isUtc: true),
      _Local() => value.toLocal(),
    };
  }

  /// A computed instant in this zone's reckoning, as a true instant.
  Object? _fromZone(Object? value) {
    if (value is! DateTime || kind != ColumnKind.dateTimes) return value;
    if (zone case _Offset(:final micros) when !_datesIn) {
      return DateTime.fromMicrosecondsSinceEpoch(
          value.microsecondsSinceEpoch - micros,
          isUtc: true);
    }
    return value;
  }

  Object? _compute(Object? value) => value == null
      ? null
      : _normalizeTime(kind, _fromZone(slow(_inZone(value))));

  @override
  Object? _valueAt(_FrameSegment chunk, int row) =>
      _compute(source._valueAt(chunk, row));

  @override
  Series<Object?> _series(_FrameSegment chunk) {
    final series = source._series(chunk);
    final fast = this.fast;
    if (fast != null && zone is! _Local && source._kind.isTemporal) {
      return _fastSeries(series, fast);
    }
    return _seriesOf(name, kind, [
      for (var row = 0; row < series.length; row++)
        _compute(series.valueAt(row)),
    ]);
  }

  Series<Object?> _fastSeries(Series<Object?> series, int Function(int) fast) {
    final raw = _wholeValues(_untag(series));
    final nulls = series.nulls;
    final scale = _datesIn ? _microsPerDay : 1;
    final shift = _shift;
    final unshift = kind == ColumnKind.dateTimes ? shift : 0;
    final length = raw.length;
    if (_storageKind(kind) == ColumnKind.ints) {
      final out = Int32List(length);
      for (var i = 0; i < length; i++) {
        if (nulls != null && nulls[i]) continue;
        out[i] = fast(raw[i] * scale + shift);
      }
      return _retag(kind, IntSeries(name, IntTensor.wrap(out), nulls: nulls));
    }
    final out = Int64List(length);
    for (var i = 0; i < length; i++) {
      if (nulls != null && nulls[i]) continue;
      out[i] = fast(raw[i] * scale + shift) - unshift;
    }
    return _retag(kind, LongSeries(name, LongTensor.wrap(out), nulls: nulls));
  }

  @override
  bool operator ==(Object other) =>
      other is _TimeMap &&
      other.source == source &&
      other.key == key &&
      other.zone == zone &&
      other.kind == kind;

  @override
  int get hashCode => Object.hash(_TimeMap, source, key, zone, kind);

  @override
  String toString() => '$source.$part';
}

// fast parts of stored microseconds, in UTC

int _dayOf(int micros) => _floorDiv(micros, _microsPerDay);

int _yearOf(int micros) => _civilFromDays(_dayOf(micros)).$1;

int _monthOf(int micros) => _civilFromDays(_dayOf(micros)).$2;

int _weekdayOf(int days) => (days % 7 + 3) % 7 + 1;

int _startOfDays(TimeUnit unit, int days) {
  final (year, month, _) = _civilFromDays(days);
  return switch (unit) {
    TimeUnit.year => _daysFromCivil(year, 1, 1),
    TimeUnit.quarter => _daysFromCivil(year, (month - 1) ~/ 3 * 3 + 1, 1),
    TimeUnit.month => _daysFromCivil(year, month, 1),
    TimeUnit.week => days - (_weekdayOf(days) - 1),
    _ => days,
  };
}

int _addMonthsDays(int days, int months) {
  final (year, month, day) = _civilFromDays(days);
  final total = year * 12 + (month - 1) + months;
  final newYear = _floorDiv(total, 12);
  final newMonth = total % 12 + 1;
  final last = _daysInMonth(newYear, newMonth);
  return _daysFromCivil(newYear, newMonth, day < last ? day : last);
}

/// The parts of a date-time column or expression, read in one time zone.
///
/// Get one with `.local` (the device's time zone, daylight saving
/// included) or `.atOffset(...)` (a fixed offset from UTC). The same
/// parts are available on the expression itself, read in UTC. Dates have
/// no time zone, so their parts read the same in every zone.
///
/// ```dart
/// frame.groupBy([at.local.date]);
/// frame.filter(at.atOffset(const Duration(hours: 10)).hour.gte(9));
/// ```
final class ZonedTime {
  final Expr<DateTime?> _source;
  final _Zone _zone;

  const ZonedTime._(this._source, this._zone);

  Expr<int?> _part(String name, int Function(DateTime value) slow,
          int Function(int micros) fast) =>
      _TimeMap<int?>(_source, name, ColumnKind.longs, _zone,
          (value) => slow(value as DateTime),
          fast: fast);

  /// The year, such as 2024.
  Expr<int?> get year => _part('year', (v) => v.year, _yearOf);

  /// The quarter of the year, 1 to 4.
  Expr<int?> get quarter => _part('quarter', (v) => (v.month - 1) ~/ 3 + 1,
      (m) => (_monthOf(m) - 1) ~/ 3 + 1);

  /// The month, 1 (January) to 12 (December).
  Expr<int?> get month => _part('month', (v) => v.month, _monthOf);

  /// The day of the month, 1 to 31.
  Expr<int?> get day =>
      _part('day', (v) => v.day, (m) => _civilFromDays(_dayOf(m)).$3);

  /// The day of the week, 1 (Monday) to 7 (Sunday), as in [DateTime].
  Expr<int?> get weekday =>
      _part('weekday', (v) => v.weekday, (m) => _weekdayOf(_dayOf(m)));

  /// The day of the year, 1 to 366.
  Expr<int?> get dayOfYear => _part(
          'dayOfYear',
          (v) =>
              _daysFromCivil(v.year, v.month, v.day) -
              _daysFromCivil(v.year, 1, 1) +
              1, (m) {
        final days = _dayOf(m);
        return days - _daysFromCivil(_civilFromDays(days).$1, 1, 1) + 1;
      });

  /// The hour, 0 to 23.
  Expr<int?> get hour => _part(
      'hour', (v) => v.hour, (m) => (m % _microsPerDay) ~/ _microsPerHour);

  /// The minute, 0 to 59.
  Expr<int?> get minute => _part('minute', (v) => v.minute,
      (m) => (m % _microsPerHour) ~/ _microsPerMinute);

  /// The second, 0 to 59.
  Expr<int?> get second => _part('second', (v) => v.second,
      (m) => (m % _microsPerMinute) ~/ _microsPerSecond);

  /// The millisecond, 0 to 999.
  Expr<int?> get millisecond => _part('millisecond', (v) => v.millisecond,
      (m) => (m % _microsPerSecond) ~/ 1000);

  /// The calendar date, as seen in this zone.
  ///
  /// The natural key for grouping by day: `frame.groupBy([at.local.date])`.
  Expr<DateTime?> get date =>
      _TimeMap<DateTime?>(_source, 'date', ColumnKind.dates, _zone, (value) {
        final v = value as DateTime;
        return DateTime.utc(v.year, v.month, v.day);
      }, fast: _dayOf);

  /// The start of the [unit] each value falls in, as seen in this zone.
  ///
  /// Units of a day or longer give dates; shorter units give instants.
  /// Weeks start on Monday.
  ///
  /// ```dart
  /// frame.groupBy([at.startOf(TimeUnit.month)]); // one group per month
  /// ```
  Expr<DateTime?> startOf(TimeUnit unit) {
    if (unit._isCalendar) {
      return _TimeMap<DateTime?>(
          _source, 'startOf_${unit.name}', ColumnKind.dates, _zone, (value) {
        final v = value as DateTime;
        return DateSeries.decode(
            _startOfDays(unit, _daysFromCivil(v.year, v.month, v.day)));
      }, fast: (m) => _startOfDays(unit, _dayOf(m)));
    }
    final step = unit._micros!;
    return _TimeMap<DateTime?>(
        _source, 'startOf_${unit.name}', ColumnKind.dateTimes, _zone, (value) {
      final v = value as DateTime;
      if (unit == TimeUnit.hour) {
        // the hour as the clock shows it, which daylight saving can shift
        return v.isUtc
            ? DateTime.utc(v.year, v.month, v.day, v.hour)
            : DateTime(v.year, v.month, v.day, v.hour);
      }
      // minutes and finer: offsets are whole minutes, so plain
      // arithmetic on the instant is exact in every zone
      final micros = v.microsecondsSinceEpoch;
      return DateTime.fromMicrosecondsSinceEpoch(micros - micros % step,
          isUtc: v.isUtc);
    }, fast: (m) => m - m % step);
  }

  /// The same moment [months] calendar months later (or earlier, when
  /// negative), keeping the time of day; days past the end of the new
  /// month move back to its last day, so January 31 plus one month is
  /// the end of February.
  Expr<DateTime?> addMonths(int months) {
    final kind = _source._kind == ColumnKind.dates
        ? ColumnKind.dates
        : ColumnKind.dateTimes;
    return _TimeMap<DateTime?>(_source, 'addMonths', kind, _zone, (value) {
      final v = value as DateTime;
      final days =
          _addMonthsDays(_daysFromCivil(v.year, v.month, v.day), months);
      final (y, m, d) = _civilFromDays(days);
      return v.isUtc
          ? DateTime.utc(
              y, m, d, v.hour, v.minute, v.second, v.millisecond, v.microsecond)
          : DateTime(y, m, d, v.hour, v.minute, v.second, v.millisecond,
              v.microsecond);
    }, fast: (m) {
      final days = _dayOf(m);
      final moved = _addMonthsDays(days, months);
      return kind == ColumnKind.dates
          ? moved
          : moved * _microsPerDay + (m - days * _microsPerDay);
    }, key: ('addMonths', months));
  }

  /// The same moment [years] calendar years later; February 29 moves to
  /// February 28 in a year without one.
  Expr<DateTime?> addYears(int years) => addMonths(years * 12);

  /// The values written as text, by [pattern] (see [DateTimeFormat]), or
  /// in ISO 8601 when no pattern is given.
  ///
  /// ```dart
  /// at.local.format('EEE d MMM, HH:mm'); // Mon 11 Mar, 09:30
  /// ```
  Expr<String?> format([String? pattern]) {
    final dates = _source._kind == ColumnKind.dates;
    final format = pattern == null
        ? (dates ? DateTimeFormat._isoDate : DateTimeFormat.iso)
        : DateTimeFormat(pattern);
    final offset = switch (_zone) {
      _Offset(:final micros) => Duration(microseconds: micros),
      _ => null,
    };
    return _TimeMap<String?>(
        _source,
        'format',
        ColumnKind.strings,
        _zone,
        (value) => format.format(value as DateTime,
            offset: dates ? Duration.zero : offset),
        key: ('format', format.pattern));
  }
}

/// Dates and times: parts, rounding, arithmetic and formatting, read in
/// UTC. Use [local] or [atOffset] to read them in another time zone.
extension DateTimeExpressions on Expr<DateTime?> {
  ZonedTime get _utc => ZonedTime._(this, const _Utc());

  /// The parts of these values, read in the device's time zone.
  ZonedTime get local => ZonedTime._(this, const _Local());

  /// The parts of these values, read at a fixed [offset] from UTC.
  ZonedTime atOffset(Duration offset) =>
      ZonedTime._(this, _Offset(offset.inMicroseconds));

  /// The year, in UTC.
  Expr<int?> get year => _utc.year;

  /// The quarter of the year, 1 to 4, in UTC.
  Expr<int?> get quarter => _utc.quarter;

  /// The month, 1 to 12, in UTC.
  Expr<int?> get month => _utc.month;

  /// The day of the month, in UTC.
  Expr<int?> get day => _utc.day;

  /// The day of the week, 1 (Monday) to 7 (Sunday), in UTC.
  Expr<int?> get weekday => _utc.weekday;

  /// The day of the year, 1 to 366, in UTC.
  Expr<int?> get dayOfYear => _utc.dayOfYear;

  /// The hour, 0 to 23, in UTC.
  Expr<int?> get hour => _utc.hour;

  /// The minute, 0 to 59.
  Expr<int?> get minute => _utc.minute;

  /// The second, 0 to 59.
  Expr<int?> get second => _utc.second;

  /// The millisecond, 0 to 999.
  Expr<int?> get millisecond => _utc.millisecond;

  /// The calendar date, in UTC; see [ZonedTime.date].
  Expr<DateTime?> get date => _utc.date;

  /// The start of the [unit] each value falls in, in UTC; see
  /// [ZonedTime.startOf].
  Expr<DateTime?> startOf(TimeUnit unit) => _utc.startOf(unit);

  /// The same moment [months] months later, in UTC; see
  /// [ZonedTime.addMonths].
  Expr<DateTime?> addMonths(int months) => _utc.addMonths(months);

  /// The same moment [years] years later, in UTC.
  Expr<DateTime?> addYears(int years) => _utc.addYears(years);

  /// The values as text in UTC; see [ZonedTime.format].
  Expr<String?> format([String? pattern]) => _utc.format(pattern);

  /// Milliseconds since 1970-01-01 UTC, rounded down as in [DateTime].
  Expr<int?> get millisecondsSinceEpoch {
    final micros = _microsOf(this);
    return (micros - micros % 1000) ~/ 1000;
  }

  /// Microseconds since 1970-01-01 UTC, as in [DateTime].
  Expr<int?> get microsecondsSinceEpoch => _microsOf(this) + 0;

  /// The moment [duration] later: a [Duration] or a duration expression.
  ///
  /// A date plus whole days stays a date; anything finer gives an instant.
  Expr<DateTime?> operator +(Object duration) => _shiftBy(this, duration, 1);

  /// The moment [duration] earlier: a [Duration] or a duration expression.
  Expr<DateTime?> operator -(Object duration) => _shiftBy(this, duration, -1);

  /// How long after [other] each value is: a [DateTime] or a date-time
  /// expression of the same kind.
  ///
  /// ```dart
  /// final waited = servedAt.difference(orderedAt); // Expr<Duration?>
  /// ```
  Expr<Duration?> difference(Object other) {
    final Expr<int?> right = switch (other) {
      final DateTime value => _microsOf(this) - _microsOfValue(_kind, value),
      final Expr<DateTime?> expr when _sameTimeKind(this, expr) =>
        _microsOf(this) - _microsOf(expr),
      _ => throw ArgumentError.value('$other', 'other',
          'Expected a DateTime or a ${_kind.label} expression'),
    };
    return _AsTime<Duration?>(right, ColumnKind.durations);
  }
}

int _microsOfValue(ColumnKind kind, DateTime value) => kind == ColumnKind.dates
    ? _encodeTime(kind, value) * _microsPerDay
    : value.microsecondsSinceEpoch;

bool _sameTimeKind(Expr<Object?> a, Expr<Object?> b) {
  if (a._kind == b._kind) return true;
  throw ArgumentError.value(
      '$b',
      'other',
      'Cannot mix ${a._kind.label} and ${b._kind.label} values; '
          'use .date to turn date-times into dates');
}

Expr<DateTime?> _shiftBy(Expr<DateTime?> source, Object duration, int sign) {
  if (duration is Duration) {
    final micros = duration.inMicroseconds * sign;
    if (source._kind == ColumnKind.dates && micros % _microsPerDay == 0) {
      return _AsTime(
          _Raw<int?>(source) + micros ~/ _microsPerDay, ColumnKind.dates);
    }
    return _AsTime(_microsOf(source) + micros, ColumnKind.dateTimes);
  }
  if (duration is Expr<Duration?>) {
    final raw = _Raw<int?>(duration);
    return _AsTime(sign > 0 ? _microsOf(source) + raw : _microsOf(source) - raw,
        ColumnKind.dateTimes);
  }
  throw ArgumentError.value(
      duration, 'duration', 'Expected a Duration or a duration expression');
}

/// Arithmetic and totals for durations, as in [Duration].
extension DurationExpressions on Expr<Duration?> {
  Expr<int?> get _micros => _Raw<int?>(this);

  /// This plus [other], a [Duration] or a duration expression.
  Expr<Duration?> operator +(Object other) =>
      _AsTime(_micros + _durationMicros(other), ColumnKind.durations);

  /// This minus [other], a [Duration] or a duration expression.
  Expr<Duration?> operator -(Object other) =>
      _AsTime(_micros - _durationMicros(other), ColumnKind.durations);

  /// This [factor] times over.
  Expr<Duration?> operator *(int factor) =>
      _AsTime(_micros * factor, ColumnKind.durations);

  /// This split into [quotient] parts, rounded toward zero as in
  /// [Duration].
  Expr<Duration?> operator ~/(int quotient) =>
      _AsTime(_micros ~/ quotient, ColumnKind.durations);

  /// The negated duration.
  Expr<Duration?> operator -() => _AsTime(-_micros, ColumnKind.durations);

  /// The length without its sign.
  Expr<Duration?> abs() => _AsTime(_micros.abs(), ColumnKind.durations);

  /// Whole days, rounded toward zero as in [Duration.inDays].
  Expr<int?> get inDays => _micros ~/ _microsPerDay;

  /// Whole hours, rounded toward zero.
  Expr<int?> get inHours => _micros ~/ _microsPerHour;

  /// Whole minutes, rounded toward zero.
  Expr<int?> get inMinutes => _micros ~/ _microsPerMinute;

  /// Whole seconds, rounded toward zero.
  Expr<int?> get inSeconds => _micros ~/ _microsPerSecond;

  /// Whole milliseconds, rounded toward zero.
  Expr<int?> get inMilliseconds => _micros ~/ 1000;

  /// The length in microseconds.
  Expr<int?> get inMicroseconds => _micros + 0;

  /// The total length, exact to the microsecond.
  Agg<Duration> sum({String? as}) => Agg._(
        [_AggPart(_micros, Monoids.wholeSum, _Kernel.sum)],
        (results) => Duration(microseconds: results[0] as int),
        Column<Duration>._(as ?? '${name}_sum', ColumnKind.durations, false),
      );

  /// The average length, or `null` when there are none.
  Agg<Duration?> mean({String? as}) => Agg._(
        [_AggPart.over(_micros, Derived.mean, _Kernel.mean)],
        (results) {
          final mean = results[0] as double?;
          return mean == null ? null : Duration(microseconds: mean.round());
        },
        Column.durations(as ?? '${name}_mean').nullable,
      );
}

Object _durationMicros(Object other) => switch (other) {
      final Duration value => value.inMicroseconds,
      final Expr<Duration?> expr => _Raw<int?>(expr),
      _ => throw ArgumentError.value(
          other, 'other', 'Expected a Duration or a duration expression'),
    };

/// Whole numbers read as times and durations.
extension WholeTimeExpressions on Expr<int?> {
  /// These numbers as instants: [unit]s since 1970-01-01 UTC, such as
  /// Unix timestamps in seconds.
  ///
  /// ```dart
  /// final at = unixSeconds.toDateTime(TimeUnit.second);
  /// ```
  Expr<DateTime?> toDateTime(TimeUnit unit) =>
      _AsTime(this * _fixedMicros(unit), ColumnKind.dateTimes);

  /// These numbers as durations of [unit]s.
  Expr<Duration?> toDuration(TimeUnit unit) =>
      _AsTime(this * _fixedMicros(unit), ColumnKind.durations);
}

int _fixedMicros(TimeUnit unit) =>
    unit._micros ??
    (throw ArgumentError.value(
        unit, 'unit', 'Months, quarters and years have no fixed length'));

/// Text read as dates and times.
extension TextTimeExpressions on Expr<String?> {
  /// The text read as instants, trying each of [formats] in turn (see
  /// [DateTimeFormat]); with no formats, ISO 8601 such as
  /// `2024-03-10T09:30:00Z`.
  ///
  /// Text that fits no format gives a missing value instead of an error,
  /// so messy columns load in one pass; count what didn't fit with
  /// `frame.filter(text.isNotNull & parsed.isNull)`. Text without a UTC
  /// offset is read as UTC, or in the device's time zone when [local].
  ///
  /// Formats are never guessed: `03/04/2024` is March 4 or April 3
  /// depending on the format you give.
  Expr<DateTime?> toDateTime(
      {List<String> formats = const [], bool local = false}) {
    final parsers = _parsers(formats);
    return _TimeMap<DateTime?>(
        this, 'dateTime', ColumnKind.dateTimes, const _Utc(), (value) {
      for (final parser in parsers) {
        final fields = parser._parse(value as String);
        if (fields != null) return fields.instant(local: local);
      }
      return null;
    }, mayFail: true, key: ('dateTime', formats.join('|'), local));
  }

  /// The text read as calendar dates, trying each of [formats] in turn;
  /// with no formats, ISO 8601 such as `2024-03-10`.
  ///
  /// The date is taken as written: `2024-03-10T23:00-05:00` is March 10.
  /// Text that fits no format gives a missing value.
  Expr<DateTime?> toDate({List<String> formats = const []}) {
    final parsers = _parsers(formats);
    return _TimeMap<DateTime?>(this, 'date', ColumnKind.dates, const _Utc(),
        (value) {
      for (final parser in parsers) {
        final fields = parser._parse(value as String);
        if (fields != null) {
          return DateTime.utc(fields.year, fields.month, fields.day);
        }
      }
      return null;
    }, mayFail: true, key: ('date', formats.join('|')));
  }
}

List<DateTimeFormat> _parsers(List<String> formats) => formats.isEmpty
    ? [DateTimeFormat.iso]
    : [for (final format in formats) DateTimeFormat(format)];

// conditions

Condition _compareTime(Expr<Object?> left, _Compare op, Object right) {
  if (right is Expr<Object?> && right._kind.isTemporal) {
    _sameTimeKind(left, right);
    return _PairCompareCondition(_Raw<int?>(left), op, _Raw<int?>(right));
  }
  if (right is DateTime || right is Duration) {
    return _CompareCondition(
        _Raw<int?>(left), op, _encodeTime(left._kind, right));
  }
  throw ArgumentError.value(right, 'other',
      'Compare ${left._kind.label} values with the same kind of value');
}

/// Comparisons for dates and times, by moment for instants and by day for
/// dates. Each takes a [DateTime] or an expression of the same kind.
extension TimeConditions on Expr<DateTime?> {
  /// Rows after [other].
  Condition gt(Object other) => _compareTime(this, _Compare.gt, other);

  /// Rows at or after [other].
  Condition gte(Object other) => _compareTime(this, _Compare.gte, other);

  /// Rows before [other].
  Condition lt(Object other) => _compareTime(this, _Compare.lt, other);

  /// Rows at or before [other].
  Condition lte(Object other) => _compareTime(this, _Compare.lte, other);

  /// Rows after [other]; the same as [gt].
  Condition operator >(Object other) => gt(other);

  /// Rows at or after [other]; the same as [gte].
  Condition operator >=(Object other) => gte(other);

  /// Rows before [other]; the same as [lt].
  Condition operator <(Object other) => lt(other);

  /// Rows at or before [other]; the same as [lte].
  Condition operator <=(Object other) => lte(other);

  /// Rows after [other], as in [DateTime.isAfter].
  Condition isAfter(Object other) => gt(other);

  /// Rows before [other], as in [DateTime.isBefore].
  Condition isBefore(Object other) => lt(other);

  /// Rows from [start] to [end], inclusive.
  Condition between(DateTime start, DateTime end) => gte(start) & lte(end);
}

/// Comparisons for durations; each takes a [Duration] or a duration
/// expression.
extension DurationConditions on Expr<Duration?> {
  /// Rows longer than [other].
  Condition gt(Object other) => _compareTime(this, _Compare.gt, other);

  /// Rows at least [other].
  Condition gte(Object other) => _compareTime(this, _Compare.gte, other);

  /// Rows shorter than [other].
  Condition lt(Object other) => _compareTime(this, _Compare.lt, other);

  /// Rows at most [other].
  Condition lte(Object other) => _compareTime(this, _Compare.lte, other);

  /// Rows longer than [other]; the same as [gt].
  Condition operator >(Object other) => gt(other);

  /// Rows at least [other]; the same as [gte].
  Condition operator >=(Object other) => gte(other);

  /// Rows shorter than [other]; the same as [lt].
  Condition operator <(Object other) => lt(other);

  /// Rows at most [other]; the same as [lte].
  Condition operator <=(Object other) => lte(other);

  /// Rows from [shortest] to [longest], inclusive.
  Condition between(Duration shortest, Duration longest) =>
      gte(shortest) & lte(longest);
}

/// Formulas over date-time aggregations.
extension TimeAggArithmetic on Agg<DateTime?> {
  /// How long after [other]'s result this one is.
  ///
  /// ```dart
  /// final span = at.max().difference(at.min()); // Agg<Duration?>
  /// ```
  Agg<Duration?> difference(Agg<DateTime?> other) => zip(
        other,
        (a, b) => a == null || b == null ? null : a.difference(b),
        into: Column.durations('$_label - ${other._label}').nullable,
      );
}

// formatting and parsing

const _monthNames = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

const _weekdayNames = [
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

/// The fields of a parsed date or time, as written.
final class _Fields {
  int year = 1970;
  int month = 1;
  int day = 1;
  int hour = 0;
  int minute = 0;
  int second = 0;
  int micro = 0;
  int? offsetMicros;
  bool? pm;

  /// Whether the fields name a real date and time, such as no February 30.
  bool get valid {
    if (month < 1 || month > 12 || day < 1) return false;
    if (day > _daysInMonth(year, month)) return false;
    return hour < 24 && minute < 60 && second < 60;
  }

  DateTime instant({required bool local}) {
    final offset = offsetMicros;
    if (offset != null) {
      return DateTime.fromMicrosecondsSinceEpoch(
          DateTime.utc(year, month, day, hour, minute, second, 0, micro)
                  .microsecondsSinceEpoch -
              offset,
          isUtc: true);
    }
    return local
        ? DateTime(year, month, day, hour, minute, second, 0, micro)
        : DateTime.utc(year, month, day, hour, minute, second, 0, micro);
  }
}

sealed class _Token {
  const _Token();
}

final class _Literal extends _Token {
  final String text;

  const _Literal(this.text);
}

final class _Field extends _Token {
  final String letter;
  final int count;

  const _Field(this.letter, this.count);
}

/// Writes and reads dates and times as text, by a pattern of letters.
///
/// | Letters | Meaning | Example |
/// |---|---|---|
/// | `yyyy`, `yy` | year | 2024, 24 |
/// | `M`, `MM`, `MMM`, `MMMM` | month | 3, 03, Mar, March |
/// | `d`, `dd` | day of the month | 9, 09 |
/// | `EEE`, `EEEE` | day of the week | Sat, Saturday |
/// | `H`, `HH` | hour, 0 to 23 | 7, 07 |
/// | `h`, `hh`, `a` | hour 1 to 12, and AM/PM | 7, 07, PM |
/// | `m`, `mm` | minute | 5, 05 |
/// | `s`, `ss` | second | 5, 05 |
/// | `S` to `SSSSSSSSS` | fraction of a second | 123 |
/// | `Z`, `ZZ` | offset from UTC | +05:30, +0530 |
///
/// Put text in single quotes (`'T'`), and write `''` for a quote. Other
/// characters, such as `-`, `/`, `:` and spaces, stand for themselves.
///
/// Reading is forgiving where it is safe to be: one space matches any run
/// of spaces, names match in any case and in full or short form, single
/// letters take one or two digits, and fractions take any number of
/// digits. Two-letter years 70 to 99 are 1970 to 1999; 00 to 69 are 2000
/// to 2069. A value that doesn't exist, such as February 30, is rejected.
///
/// ```dart
/// final format = DateTimeFormat('dd/MM/yyyy HH:mm');
/// format.format(DateTime.utc(2024, 3, 9, 7, 5)); // 09/03/2024 07:05
/// format.tryParse('9/3/2024 7:05');              // null: dd needs 2 digits
/// ```
final class DateTimeFormat {
  /// The pattern this format was made from.
  final String pattern;

  final List<_Token> _tokens;

  DateTimeFormat._(this.pattern, this._tokens);

  /// A format for [pattern]; throws when it uses an unknown letter.
  factory DateTimeFormat(String pattern) =>
      DateTimeFormat._(pattern, _compile(pattern));

  /// ISO 8601: writes `2024-03-09T07:05:00Z`, with a fraction of a second
  /// only when there is one; reads dates, date-times with `T` or a space,
  /// optional seconds and fractions, and an optional `Z` or offset.
  static final DateTimeFormat iso = _IsoFormat();

  static final DateTimeFormat _isoDate = DateTimeFormat('yyyy-MM-dd');

  static const String _letters = 'yMdEHhmsSaZ';

  static List<_Token> _compile(String pattern) {
    final tokens = <_Token>[];
    var i = 0;
    final literal = StringBuffer();
    void flush() {
      if (literal.isEmpty) return;
      tokens.add(_Literal(literal.toString()));
      literal.clear();
    }

    while (i < pattern.length) {
      final char = pattern[i];
      if (char == "'") {
        // '' is a quote, inside quoted text or out of it
        if (i + 1 < pattern.length && pattern[i + 1] == "'") {
          literal.write("'");
          i += 2;
          continue;
        }
        var at = i + 1;
        while (true) {
          if (at >= pattern.length) {
            throw ArgumentError.value(pattern, 'pattern', 'Unclosed quote');
          }
          if (pattern[at] == "'") {
            if (at + 1 < pattern.length && pattern[at + 1] == "'") {
              literal.write("'");
              at += 2;
              continue;
            }
            break;
          }
          literal.write(pattern[at]);
          at++;
        }
        i = at + 1;
        continue;
      }
      final isLetter = RegExp('[A-Za-z]').hasMatch(char);
      if (!isLetter) {
        literal.write(char);
        i++;
        continue;
      }
      if (!_letters.contains(char)) {
        throw ArgumentError.value(pattern, 'pattern',
            "Unknown letter '$char'; quote literal text like 'T'");
      }
      var end = i;
      while (end < pattern.length && pattern[end] == char) {
        end++;
      }
      flush();
      tokens.add(_Field(char, end - i));
      i = end;
    }
    flush();
    return tokens;
  }

  /// [value] written by this format, using its own fields: UTC fields for
  /// a UTC value, local ones for a local value. [offset] is what `Z`
  /// writes; by default the value's own offset.
  String format(DateTime value, {Duration? offset}) {
    final out = StringBuffer();
    for (final token in _tokens) {
      switch (token) {
        case _Literal(:final text):
          out.write(text);
        case _Field(:final letter, :final count):
          out.write(_formatField(letter, count, value,
              offset ?? (value.isUtc ? Duration.zero : value.timeZoneOffset)));
      }
    }
    return out.toString();
  }

  static String _pad(int value, int width) {
    final text = value.abs().toString().padLeft(width, '0');
    return value < 0 ? '-$text' : text;
  }

  static String _formatField(
      String letter, int count, DateTime value, Duration offset) {
    switch (letter) {
      case 'y':
        return count == 2
            ? _pad(value.year % 100, 2)
            : _pad(value.year, count < 4 ? count : 4);
      case 'M':
        if (count >= 4) return _monthNames[value.month - 1];
        if (count == 3) return _monthNames[value.month - 1].substring(0, 3);
        return _pad(value.month, count);
      case 'd':
        return _pad(value.day, count);
      case 'E':
        final name = _weekdayNames[value.weekday - 1];
        return count >= 4 ? name : name.substring(0, 3);
      case 'H':
        return _pad(value.hour, count);
      case 'h':
        final hour = value.hour % 12;
        return _pad(hour == 0 ? 12 : hour, count);
      case 'a':
        return value.hour < 12 ? 'AM' : 'PM';
      case 'm':
        return _pad(value.minute, count);
      case 's':
        return _pad(value.second, count);
      case 'S':
        final micros = (value.millisecond * 1000 + value.microsecond)
            .toString()
            .padLeft(6, '0');
        return count <= 6
            ? micros.substring(0, count)
            : micros.padRight(count, '0');
      case 'Z':
        return _formatOffset(offset, colon: count == 1);
    }
    throw StateError('Unknown letter $letter');
  }

  static String _formatOffset(Duration offset, {required bool colon}) {
    if (offset == Duration.zero && colon) return 'Z';
    final minutes = offset.inMinutes.abs();
    final sign = offset.isNegative ? '-' : '+';
    final hh = (minutes ~/ 60).toString().padLeft(2, '0');
    final mm = (minutes % 60).toString().padLeft(2, '0');
    return colon ? '$sign$hh:$mm' : '$sign$hh$mm';
  }

  /// The instant [text] describes, or `null` when it doesn't fit this
  /// format or names a value that doesn't exist.
  ///
  /// Text with an offset gives that exact instant; text without one is
  /// read as UTC, or in the device's time zone when [local].
  DateTime? tryParse(String text, {bool local = false}) =>
      _parse(text)?.instant(local: local);

  /// Like [tryParse], but throws a [FormatException] when [text] doesn't
  /// fit.
  DateTime parse(String text, {bool local = false}) =>
      tryParse(text, local: local) ??
      (throw FormatException('Does not match $pattern', text));

  _Fields? _parse(String text) {
    final input = text.trim();
    final fields = _Fields();
    var at = 0;
    bool isDigit(int i) =>
        i < input.length &&
        input.codeUnitAt(i) >= 0x30 &&
        input.codeUnitAt(i) <= 0x39;
    int? number(int min, int max) {
      var end = at;
      while (end - at < max && isDigit(end)) {
        end++;
      }
      if (end - at < min) return null;
      final value = int.parse(input.substring(at, end));
      at = end;
      return value;
    }

    int? name(List<String> names) {
      final rest = input.substring(at).toLowerCase();
      for (var i = 0; i < names.length; i++) {
        final full = names[i].toLowerCase();
        if (rest.startsWith(full)) {
          at += full.length;
          return i + 1;
        }
      }
      for (var i = 0; i < names.length; i++) {
        if (rest.startsWith(names[i].substring(0, 3).toLowerCase())) {
          at += 3;
          return i + 1;
        }
      }
      return null;
    }

    for (final token in _tokens) {
      switch (token) {
        case _Literal(:final text):
          for (var i = 0; i < text.length; i++) {
            if (text[i] == ' ') {
              if (at >= input.length || input[at].trim().isNotEmpty) {
                return null;
              }
              while (at < input.length && input[at].trim().isEmpty) {
                at++;
              }
            } else {
              if (at >= input.length || input[at] != text[i]) return null;
              at++;
            }
          }
        case _Field(:final letter, :final count):
          final fixed = count >= 2 ? count : null;
          switch (letter) {
            case 'y':
              var sign = 1;
              if (count != 2 &&
                  at < input.length &&
                  (input[at] == '-' || input[at] == '+')) {
                sign = input[at] == '-' ? -1 : 1;
                at++;
              }
              final year =
                  count == 2 ? number(2, 2) : number(fixed ?? 1, fixed ?? 6);
              if (year == null) return null;
              fields.year = count == 2
                  ? (year < 70 ? 2000 + year : 1900 + year)
                  : sign * year;
            case 'M':
              final month = count >= 3
                  ? name(_monthNames)
                  : number(fixed ?? 1, fixed ?? 2);
              if (month == null) return null;
              fields.month = month;
            case 'd':
              final day = number(fixed ?? 1, fixed ?? 2);
              if (day == null) return null;
              fields.day = day;
            case 'E':
              if (name(_weekdayNames) == null) return null;
            case 'H' || 'h':
              final hour = number(fixed ?? 1, fixed ?? 2);
              if (hour == null) return null;
              if (letter == 'h' && (hour < 1 || hour > 12)) return null;
              fields.hour = hour;
            case 'a':
              final rest = input.substring(at).toLowerCase();
              if (rest.startsWith('am') || rest.startsWith('pm')) {
                fields.pm = rest.startsWith('pm');
                at += 2;
              } else {
                return null;
              }
            case 'm':
              final minute = number(fixed ?? 1, fixed ?? 2);
              if (minute == null) return null;
              fields.minute = minute;
            case 's':
              final second = number(fixed ?? 1, fixed ?? 2);
              if (second == null) return null;
              fields.second = second;
            case 'S':
              final start = at;
              if (number(1, 9) == null) return null;
              final digits = input.substring(start, at).padRight(6, '0');
              fields.micro = int.parse(digits.substring(0, 6));
            case 'Z':
              final offset = _parseOffset(input, at);
              if (offset == null) return null;
              fields.offsetMicros = offset.$1;
              at = offset.$2;
          }
      }
    }
    if (at != input.length) return null;
    if (fields.pm case final pm?) {
      fields.hour = fields.hour % 12 + (pm ? 12 : 0);
    }
    return fields.valid ? fields : null;
  }

  /// An offset at [at]: `Z`, `+05`, `+0530` or `+05:30`; returns the
  /// offset in microseconds and where it ends.
  static (int, int)? _parseOffset(String input, int at) {
    if (at < input.length && (input[at] == 'Z' || input[at] == 'z')) {
      return (0, at + 1);
    }
    final match =
        RegExp(r'([+-])(\d{2})(?::?(\d{2}))?').matchAsPrefix(input, at);
    if (match == null) return null;
    final hours = int.parse(match[2]!);
    final minutes = match[3] == null ? 0 : int.parse(match[3]!);
    if (hours > 23 || minutes > 59) return null;
    final sign = match[1] == '-' ? -1 : 1;
    return (
      sign * (hours * _microsPerHour + minutes * _microsPerMinute),
      match.end
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DateTimeFormat && other.pattern == pattern;

  @override
  int get hashCode => pattern.hashCode;

  @override
  String toString() => 'DateTimeFormat($pattern)';
}

final class _IsoFormat extends DateTimeFormat {
  static final RegExp _shape = RegExp(r'^([+-]?\d{4,6})-(\d{2})-(\d{2})'
      r'(?:[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:[.,](\d{1,9}))?)?)?'
      r'\s*([Zz]|[+-]\d{2}(?::?\d{2})?)?$');

  _IsoFormat() : super._('ISO 8601', const []);

  @override
  String format(DateTime value, {Duration? offset}) {
    final zone = offset ?? (value.isUtc ? Duration.zero : value.timeZoneOffset);
    final micros = value.millisecond * 1000 + value.microsecond;
    final fraction = micros == 0
        ? ''
        : micros % 1000 == 0
            ? '.${(micros ~/ 1000).toString().padLeft(3, '0')}'
            : '.${micros.toString().padLeft(6, '0')}';
    final year = value.year >= 0 && value.year <= 9999
        ? value.year.toString().padLeft(4, '0')
        : DateTimeFormat._pad(value.year, 6);
    String two(int n) => n.toString().padLeft(2, '0');
    return '$year-${two(value.month)}-${two(value.day)}'
        'T${two(value.hour)}:${two(value.minute)}:${two(value.second)}'
        '$fraction${DateTimeFormat._formatOffset(zone, colon: true)}';
  }

  @override
  _Fields? _parse(String text) {
    final match = _shape.firstMatch(text.trim());
    if (match == null) return null;
    final fields = _Fields()
      ..year = int.parse(match[1]!)
      ..month = int.parse(match[2]!)
      ..day = int.parse(match[3]!)
      ..hour = int.parse(match[4] ?? '0')
      ..minute = int.parse(match[5] ?? '0')
      ..second = int.parse(match[6] ?? '0')
      ..micro = int.parse((match[7] ?? '0').padRight(6, '0').substring(0, 6));
    if (match[8] case final zone?) {
      fields.offsetMicros = DateTimeFormat._parseOffset(zone, 0)?.$1;
      if (fields.offsetMicros == null) return null;
    }
    return fields.valid ? fields : null;
  }
}
