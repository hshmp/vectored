part of 'data_frame.dart';

/// Row conditions on any column or expression, used by [DataFrame.filter],
/// [DataFrame.view] and [DataFrame.mask]:
///
/// ```dart
/// frame.filter(age.gt(30) & name.contains('a'));
/// ```
///
/// Every condition except [isNull] skips rows that hold no value.
extension Conditions<T> on Expr<T> {
  /// Rows equal to [value]; `eq(null)` is the same as [isNull].
  Condition eq(T value) =>
      value == null ? isNull : _EqualCondition(_stored, _storedValue(value));

  /// Rows that hold a value other than [value].
  Condition neq(T value) => value == null
      ? isNotNull
      : ~_EqualCondition(_stored, _storedValue(value)) & isNotNull;

  /// Rows whose value is one of [values]; include `null` to keep nulls.
  Condition isIn(Iterable<T> values) => _InCondition(_stored,
      {for (final value in values) value == null ? null : _storedValue(value)});

  // dates and times match on their stored ints, on the typed paths
  Expr<Object?> get _stored => _kind.isTemporal ? _Raw<int?>(this) : this;

  Object _storedValue(Object value) =>
      _kind.isTemporal ? _encodeTime(_kind, value) : value;

  /// Rows that hold no value.
  Condition get isNull => _NullCondition(this);

  /// Rows that hold a value.
  Condition get isNotNull => ~_NullCondition(this);

  /// Rows whose value passes [test]; the slow but flexible escape hatch.
  ///
  /// [test] only sees rows that hold a value.
  Condition satisfies(bool Function(T value) test) =>
      _TestCondition(this, (value) => test(value as T));
}

/// Comparisons for numeric columns and expressions.
///
/// Each takes a number or another numeric expression, so `price.gt(cost)`
/// keeps the rows sold at a profit. The operators read the same way, but
/// bracket them when combining, since `&` binds tighter than `>` in Dart:
/// `(age > 30) & (score < 5)`.
extension NumberConditions on Expr<num?> {
  /// Rows greater than [other].
  Condition gt(Object other) => _compare(this, _Compare.gt, other);

  /// Rows greater than or equal to [other].
  Condition gte(Object other) => _compare(this, _Compare.gte, other);

  /// Rows less than [other].
  Condition lt(Object other) => _compare(this, _Compare.lt, other);

  /// Rows less than or equal to [other].
  Condition lte(Object other) => _compare(this, _Compare.lte, other);

  /// Rows greater than [other]; the same as [gt].
  Condition operator >(Object other) => gt(other);

  /// Rows greater than or equal to [other]; the same as [gte].
  Condition operator >=(Object other) => gte(other);

  /// Rows less than [other]; the same as [lt].
  Condition operator <(Object other) => lt(other);

  /// Rows less than or equal to [other]; the same as [lte].
  Condition operator <=(Object other) => lte(other);

  /// Rows from [low] to [high], inclusive.
  Condition between(num low, num high) => gte(low) & lte(high);
}

Condition _compare(Expr<num?> left, _Compare op, Object right) =>
    switch (right) {
      final num value => _CompareCondition(left, op, value),
      final Expr<num?> other => _PairCompareCondition(left, op, other),
      _ => throw ArgumentError.value(
          right, 'other', 'Compare with a number or a numeric expression'),
    };

/// Matching for text columns.
extension TextConditions on Column<String?> {
  /// Rows whose text contains [pattern].
  ///
  /// Pass a [String] for a fast literal search or a [RegExp] for a pattern,
  /// just like [String.contains].
  Condition contains(Pattern pattern) =>
      _TextCondition(this, _TextOp.contains, pattern);

  /// Rows whose text starts with [prefix].
  Condition startsWith(String prefix) =>
      _TextCondition(this, _TextOp.startsWith, prefix);

  /// Rows whose text ends with [suffix].
  Condition endsWith(String suffix) =>
      _TextCondition(this, _TextOp.endsWith, suffix);
}

/// Tests for boolean columns.
extension FlagConditions on Column<bool?> {
  /// Rows that are `true`.
  Condition get isTrue => _FlagCondition(this, true);

  /// Rows that are `false`.
  Condition get isFalse => _FlagCondition(this, false);
}

/// A row selection, built from a column's conditions such as
/// [NumberConditions.gt] or [TextConditions.contains].
///
/// Combine conditions with `&` (and), `|` (or) and `~` (not). `~` selects
/// every row the condition did not, including rows without a value.
sealed class Condition {
  const Condition();

  /// Rows selected by both this and [other].
  Condition operator &(Condition other) => _AndCondition(this, other);

  /// Rows selected by either this or [other].
  Condition operator |(Condition other) => _OrCondition(this, other);

  /// Rows not selected by this condition.
  Condition operator ~() => _NotCondition(this);

  /// Throws when a referenced column is missing from [frame].
  void _validate(Schema schema);

  /// The columns this condition reads.
  Iterable<Column<Object?>> get _columns;

  /// Returns the physical rows of [chunk] selected by this condition.
  Bitset _evaluate(_FrameSegment chunk);

  /// Whether no row of [chunk] can match, known from totals [frame]
  /// already keeps, without reading the chunk; `false` when unsure.
  bool _matchesNone(DataFrame frame, _FrameSegment chunk) => false;

  /// Whether a worker can evaluate this condition on its own, from just
  /// the chunk; not when it reads another table.
  bool get _portable => true;

  /// This condition as a worker evaluates it: itself when [_portable], a
  /// stand-in that reads native memory instead of another table, or
  /// `null` to stay on one core.
  Condition? get _forWorkers => _portable ? this : null;
}

final class _AndCondition extends Condition {
  final Condition left;
  final Condition right;

  @override
  bool _matchesNone(DataFrame frame, _FrameSegment chunk) =>
      left._matchesNone(frame, chunk) || right._matchesNone(frame, chunk);

  const _AndCondition(this.left, this.right);

  @override
  void _validate(Schema schema) {
    left._validate(schema);
    right._validate(schema);
  }

  @override
  Iterable<Column<Object?>> get _columns =>
      [...left._columns, ...right._columns];

  @override
  Bitset _evaluate(_FrameSegment chunk) =>
      left._evaluate(chunk).and(right._evaluate(chunk));

  @override
  bool get _portable => left._portable && right._portable;

  @override
  Condition? get _forWorkers {
    final l = left._forWorkers;
    final r = right._forWorkers;
    if (l == null || r == null) return null;
    return identical(l, left) && identical(r, right)
        ? this
        : _AndCondition(l, r);
  }
}

final class _OrCondition extends Condition {
  final Condition left;
  final Condition right;

  @override
  bool _matchesNone(DataFrame frame, _FrameSegment chunk) =>
      left._matchesNone(frame, chunk) && right._matchesNone(frame, chunk);

  const _OrCondition(this.left, this.right);

  @override
  void _validate(Schema schema) {
    left._validate(schema);
    right._validate(schema);
  }

  @override
  Iterable<Column<Object?>> get _columns =>
      [...left._columns, ...right._columns];

  @override
  Bitset _evaluate(_FrameSegment chunk) =>
      left._evaluate(chunk).or(right._evaluate(chunk));

  @override
  bool get _portable => left._portable && right._portable;

  @override
  Condition? get _forWorkers {
    final l = left._forWorkers;
    final r = right._forWorkers;
    if (l == null || r == null) return null;
    return identical(l, left) && identical(r, right)
        ? this
        : _OrCondition(l, r);
  }
}

final class _NotCondition extends Condition {
  final Condition inner;

  const _NotCondition(this.inner);

  @override
  void _validate(Schema schema) => inner._validate(schema);

  @override
  Iterable<Column<Object?>> get _columns => inner._columns;

  @override
  Bitset _evaluate(_FrameSegment chunk) => inner._evaluate(chunk).invert();

  @override
  bool get _portable => inner._portable;

  @override
  Condition? get _forWorkers {
    final i = inner._forWorkers;
    if (i == null) return null;
    return identical(i, inner) ? this : _NotCondition(i);
  }
}

/// A condition on one column's or expression's values; null rows never
/// match.
sealed class _ColumnCondition extends Condition {
  final Expr<Object?> column;

  const _ColumnCondition(this.column);

  @override
  void _validate(Schema schema) => column._validate(schema);

  @override
  Iterable<Column<Object?>> get _columns => column._columns;

  @override
  Bitset _evaluate(_FrameSegment chunk) {
    final series = column._series(chunk);
    final out = Bitset(series.length);
    _mark(series, out);
    final nulls = series.nulls;
    if (nulls != null) out.andNot(nulls);
    return out;
  }

  /// Sets [out] for rows of [series] that match.
  void _mark(Series<dynamic> series, Bitset out);

  /// Tests each non-null value; used for untyped columns.
  void _markEach(
      Series<dynamic> series, Bitset out, bool Function(Object value) test) {
    for (var row = 0; row < series.length; row++) {
      final value = series.valueAt(row);
      if (value != null && test(value)) out.set(row);
    }
  }

  Never _wrongType(String expected) => throw ArgumentError.value(
      column.name, 'column', 'Column is not $expected');
}

enum _TextOp { contains, startsWith, endsWith }

final class _TextCondition extends _ColumnCondition {
  final _TextOp op;
  final Pattern pattern;

  const _TextCondition(super.column, this.op, this.pattern);

  @override
  void _mark(Series<dynamic> series, Bitset out) {
    switch (series) {
      case StringSeries(:final text):
        final pattern = this.pattern;
        switch (op) {
          case _TextOp.contains when pattern is String:
            text.markContains(pattern, out);
          case _TextOp.contains:
            for (var row = 0; row < series.length; row++) {
              if (series[row].contains(pattern)) out.set(row);
            }
          case _TextOp.startsWith:
            text.markStartsWith(pattern as String, out);
          case _TextOp.endsWith:
            text.markEndsWith(pattern as String, out);
        }
      case ObjectSeries():
        _markEach(series, out, (value) {
          if (value is! String) _wrongType('text');
          return _test(value);
        });
      default:
        _wrongType('text');
    }
  }

  bool _test(String value) => switch (op) {
        _TextOp.contains => value.contains(pattern),
        _TextOp.startsWith => value.startsWith(pattern as String),
        _TextOp.endsWith => value.endsWith(pattern as String),
      };
}

enum _Compare { gt, gte, lt, lte }

final class _CompareCondition extends _ColumnCondition {
  final _Compare op;
  final num value;

  const _CompareCondition(super.column, this.op, this.value);

  /// Known when the column's minimum and maximum are tracked: the chunk's
  /// range of live values, or no values at all, rules every row out.
  @override
  bool _matchesNone(DataFrame frame, _FrameSegment chunk) {
    final source = column;
    if (source is! Column<Object?>) return false;
    final tracking = frame._tracking[source];
    if (tracking == null) return false;
    for (final tracker in tracking._trackers) {
      if (tracker is! _ExtremeTracker || !tracker.warm || tracker.broken) {
        continue;
      }
      final ranges = tracker._ranges;
      if (ranges == null) return false;
      final range = ranges[chunk.id];
      if (range == null) return true; // no live values: none can match
      final (low, high) = range;
      return switch (op) {
        _Compare.gt => high <= value,
        _Compare.gte => high < value,
        _Compare.lt => low >= value,
        _Compare.lte => low > value,
      };
    }
    return false;
  }

  @override
  void _mark(Series<dynamic> series, Bitset out) {
    final intTarget = _intTarget();
    switch (series) {
      case IntSeries(:final tensor) when intTarget != null:
        _markInts(tensor.buffer, tensor.offset, tensor.length, intTarget, out);
      case FloatSeries(:final tensor):
        _markFloats(tensor.buffer, tensor.offset, tensor.length, out);
      case LongSeries(:final tensor) when intTarget != null:
        _markLongs(tensor.buffer, tensor.offset, tensor.length, intTarget, out);
      case DoubleSeries(:final tensor):
        _markDoubles(tensor.buffer, tensor.offset, tensor.length, out);
      // int columns with a non-finite threshold; rare, so generic
      case ObjectSeries() || IntSeries() || LongSeries():
        _markEach(series, out, (value) {
          if (value is! num) _wrongType('numeric');
          return _test(value, this.value);
        });
      default:
        _wrongType('numeric');
    }
  }

  /// Returns an int threshold that selects the same whole numbers, so int
  /// columns compare int to int; `null` for NaN, infinity or huge values.
  int? _intTarget() {
    final value = this.value;
    if (value is int) return value;
    final asDouble = value.toDouble();
    if (!asDouble.isFinite || asDouble.abs() > 9e18) return null;
    return switch (op) {
      // x > 2.5 is x > 2; x <= 2.5 is x <= 2
      _Compare.gt || _Compare.lte => asDouble.floor(),
      // x >= 2.5 is x >= 3; x < 2.5 is x < 3
      _Compare.gte || _Compare.lt => asDouble.ceil(),
    };
  }

  void _markLongs(
      Int64List data, int offset, int length, int target, Bitset out) {
    switch (op) {
      case _Compare.gt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] > target) out.set(i);
        }
      case _Compare.gte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] >= target) out.set(i);
        }
      case _Compare.lt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] < target) out.set(i);
        }
      case _Compare.lte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] <= target) out.set(i);
        }
    }
  }

  void _markDoubles(Float64List data, int offset, int length, Bitset out) {
    final target = value.toDouble();
    switch (op) {
      case _Compare.gt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] > target) out.set(i);
        }
      case _Compare.gte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] >= target) out.set(i);
        }
      case _Compare.lt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] < target) out.set(i);
        }
      case _Compare.lte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] <= target) out.set(i);
        }
    }
  }

  // tight typed loops; op switch hoisted out of the row loop
  void _markInts(
      Int32List data, int offset, int length, int target, Bitset out) {
    switch (op) {
      case _Compare.gt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] > target) out.set(i);
        }
      case _Compare.gte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] >= target) out.set(i);
        }
      case _Compare.lt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] < target) out.set(i);
        }
      case _Compare.lte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] <= target) out.set(i);
        }
    }
  }

  void _markFloats(Float32List data, int offset, int length, Bitset out) {
    // compare at stored precision so gt(0.1) skips a stored 0.1
    final target = _toFloat32(value);
    switch (op) {
      case _Compare.gt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] > target) out.set(i);
        }
      case _Compare.gte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] >= target) out.set(i);
        }
      case _Compare.lt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] < target) out.set(i);
        }
      case _Compare.lte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] <= target) out.set(i);
        }
    }
  }

  bool _test(num left, num right) => switch (op) {
        _Compare.gt => left > right,
        _Compare.gte => left >= right,
        _Compare.lt => left < right,
        _Compare.lte => left <= right,
      };
}

final class _EqualCondition extends _ColumnCondition {
  final Object value;

  const _EqualCondition(super.column, this.value);

  @override
  void _mark(Series<dynamic> series, Bitset out) {
    final value = this.value;
    switch (series) {
      case StringSeries(:final text) when value is String:
        text.markEquals(value, out);
      // bytes match by content, not by which list holds them
      case BytesSeries(:final packed) when value is Uint8List:
        packed.markEqualBytes(value, out);
      case IntSeries(:final tensor) when value is num:
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var i = 0; i < tensor.length; i++) {
          if (data[offset + i] == value) out.set(i);
        }
      case FloatSeries(:final tensor) when value is num:
        final data = tensor.buffer;
        final offset = tensor.offset;
        final target = _toFloat32(value);
        for (var i = 0; i < tensor.length; i++) {
          if (data[offset + i] == target) out.set(i);
        }
      case LongSeries(:final tensor) when value is num:
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var i = 0; i < tensor.length; i++) {
          if (data[offset + i] == value) out.set(i);
        }
      case DoubleSeries(:final tensor) when value is num:
        final data = tensor.buffer;
        final offset = tensor.offset;
        final target = value.toDouble();
        for (var i = 0; i < tensor.length; i++) {
          if (data[offset + i] == target) out.set(i);
        }
      case BoolSeries(:final values) when value is bool:
        out.or(values);
        if (!value) out.invert();
      case ObjectSeries():
        _markEach(series, out, (stored) => stored == value);
      default:
      // mismatched types never compare equal
    }
  }
}

final class _InCondition extends _ColumnCondition {
  final Set<Object?> values;

  const _InCondition(super.column, this.values);

  @override
  Bitset _evaluate(_FrameSegment chunk) {
    final out = super._evaluate(chunk);
    if (!values.contains(null)) return out;
    return out.or(_NullCondition(column)._evaluate(chunk));
  }

  @override
  void _mark(Series<dynamic> series, Bitset out) {
    if (series is BytesSeries) {
      for (final value in values) {
        if (value is Uint8List) series.packed.markEqualBytes(value, out);
      }
      return;
    }
    // floats compare at stored precision
    final lookup = series is FloatSeries
        ? {for (final value in values) value is num ? _toFloat32(value) : value}
        : values;
    _markEach(series, out, lookup.contains);
  }
}

/// Compares two numeric expressions row by row.
final class _PairCompareCondition extends Condition {
  final Expr<num?> left;
  final _Compare op;
  final Expr<num?> right;

  const _PairCompareCondition(this.left, this.op, this.right);

  @override
  void _validate(Schema schema) {
    left._validate(schema);
    right._validate(schema);
  }

  @override
  Iterable<Column<Object?>> get _columns =>
      [...left._columns, ...right._columns];

  @override
  Bitset _evaluate(_FrameSegment chunk) {
    final a = left._series(chunk);
    final b = right._series(chunk);
    final out = Bitset(a.length);
    final whole = _Arithmetic._wholeKind(left._kind) &&
        _Arithmetic._wholeKind(right._kind);
    final List<num> x = whole ? _wholeValues(a) : _decimalValues(a);
    final List<num> y = whole ? _wholeValues(b) : _decimalValues(b);
    switch (op) {
      case _Compare.gt:
        for (var i = 0; i < x.length; i++) {
          if (x[i] > y[i]) out.set(i);
        }
      case _Compare.gte:
        for (var i = 0; i < x.length; i++) {
          if (x[i] >= y[i]) out.set(i);
        }
      case _Compare.lt:
        for (var i = 0; i < x.length; i++) {
          if (x[i] < y[i]) out.set(i);
        }
      case _Compare.lte:
        for (var i = 0; i < x.length; i++) {
          if (x[i] <= y[i]) out.set(i);
        }
    }
    if (a.nulls case final nulls?) out.andNot(nulls);
    if (b.nulls case final nulls?) out.andNot(nulls);
    return out;
  }
}

final class _NullCondition extends Condition {
  final Expr<Object?> column;

  const _NullCondition(this.column);

  @override
  void _validate(Schema schema) => column._validate(schema);

  @override
  Iterable<Column<Object?>> get _columns => column._columns;

  @override
  Bitset _evaluate(_FrameSegment chunk) {
    final series = column._series(chunk);
    final nulls = series.nulls;
    if (nulls != null) return nulls.copy();
    final out = Bitset(series.length);
    if (series is ObjectSeries) {
      for (var row = 0; row < series.length; row++) {
        if (series.isNull(row)) out.set(row);
      }
    }
    return out;
  }
}

final class _FlagCondition extends _ColumnCondition {
  final bool expected;

  const _FlagCondition(super.column, this.expected);

  @override
  void _mark(Series<dynamic> series, Bitset out) {
    switch (series) {
      case BoolSeries(:final values):
        out.or(values);
        if (!expected) out.invert();
      case ObjectSeries():
        _markEach(series, out, (value) {
          if (value is! bool) _wrongType('boolean');
          return value == expected;
        });
      default:
        _wrongType('boolean');
    }
  }
}

final class _TestCondition extends _ColumnCondition {
  final bool Function(Object value) test;

  const _TestCondition(super.column, this.test);

  @override
  void _mark(Series<dynamic> series, Bitset out) =>
      _markEach(series, out, test);
}

final _float32Scratch = Float32List(1);

/// Rounds [value] to the nearest float32, the precision of [FloatSeries].
double _toFloat32(num value) {
  _float32Scratch[0] = value.toDouble();
  return _float32Scratch[0];
}
