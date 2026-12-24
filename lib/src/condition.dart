// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';
import 'bitset.dart';
import 'parallel/native.dart' as native;
import 'series.dart';
import 'group_by.dart';
import 'join.dart';
import 'expr.dart';
import 'schema.dart';
import 'time.dart';
import 'tracker.dart';
import 'data_frame.dart';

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
  Expr<Object?> get _stored => resultKind.isTemporal ? Raw<int?>(this) : this;

  Object _storedValue(Object value) {
    // two returns, not a conditional: the WebAssembly compiler of Dart 3.6
    // mistypes one mixing an int with another object
    if (!resultKind.isTemporal) return value;
    final Object encoded = encodeTime(resultKind, value);
    return encoded;
  }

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
  Condition gt(Object other) => _compare(this, Compare.gt, other);

  /// Rows greater than or equal to [other].
  Condition gte(Object other) => _compare(this, Compare.gte, other);

  /// Rows less than [other].
  Condition lt(Object other) => _compare(this, Compare.lt, other);

  /// Rows less than or equal to [other].
  Condition lte(Object other) => _compare(this, Compare.lte, other);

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

Condition _compare(Expr<num?> left, Compare op, Object right) =>
    switch (right) {
      final num value => CompareCondition(left, op, value),
      final Expr<num?> other => PairCompareCondition(left, op, other),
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
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void validate(Schema schema);

  /// The columns this condition reads.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  Iterable<Column<Object?>> get columns;

  /// Returns the physical rows of [chunk] selected by this condition.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  Bitset evaluate(FrameSegment chunk);

  /// Whether no row of [chunk] can match, known from totals [frame]
  /// already keeps, without reading the chunk; `false` when unsure.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  bool matchesNone(DataFrame frame, FrameSegment chunk) => false;

  /// Whether a worker can evaluate this condition on its own, from just
  /// the chunk; not when it reads another table.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  bool get portable => true;

  /// This condition as a worker evaluates it: itself when [portable], a
  /// stand-in that reads native memory instead of another table, or
  /// `null` to stay on one core.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  Condition? get forWorkers => portable ? this : null;
}

final class _AndCondition extends Condition {
  final Condition left;
  final Condition right;

  @override
  bool matchesNone(DataFrame frame, FrameSegment chunk) =>
      left.matchesNone(frame, chunk) || right.matchesNone(frame, chunk);

  const _AndCondition(this.left, this.right);

  @override
  void validate(Schema schema) {
    left.validate(schema);
    right.validate(schema);
  }

  @override
  Iterable<Column<Object?>> get columns => [...left.columns, ...right.columns];

  @override
  Bitset evaluate(FrameSegment chunk) =>
      left.evaluate(chunk).and(right.evaluate(chunk));

  @override
  bool get portable => left.portable && right.portable;

  @override
  Condition? get forWorkers {
    final l = left.forWorkers;
    final r = right.forWorkers;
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
  bool matchesNone(DataFrame frame, FrameSegment chunk) =>
      left.matchesNone(frame, chunk) && right.matchesNone(frame, chunk);

  const _OrCondition(this.left, this.right);

  @override
  void validate(Schema schema) {
    left.validate(schema);
    right.validate(schema);
  }

  @override
  Iterable<Column<Object?>> get columns => [...left.columns, ...right.columns];

  @override
  Bitset evaluate(FrameSegment chunk) =>
      left.evaluate(chunk).or(right.evaluate(chunk));

  @override
  bool get portable => left.portable && right.portable;

  @override
  Condition? get forWorkers {
    final l = left.forWorkers;
    final r = right.forWorkers;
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
  void validate(Schema schema) => inner.validate(schema);

  @override
  Iterable<Column<Object?>> get columns => inner.columns;

  @override
  Bitset evaluate(FrameSegment chunk) => inner.evaluate(chunk).invert();

  @override
  bool get portable => inner.portable;

  @override
  Condition? get forWorkers {
    final i = inner.forWorkers;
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
  void validate(Schema schema) => column.validate(schema);

  @override
  Iterable<Column<Object?>> get columns => column.columns;

  @override
  Bitset evaluate(FrameSegment chunk) {
    final series = column.series(chunk);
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

enum Compare { gt, gte, lt, lte }

final class CompareCondition extends _ColumnCondition {
  final Compare op;
  final num value;

  const CompareCondition(super.column, this.op, this.value);

  /// Known when the column's minimum and maximum are tracked: the chunk's
  /// range of live values, or no values at all, rules every row out.
  @override
  bool matchesNone(DataFrame frame, FrameSegment chunk) {
    final source = column;
    if (source is! Column<Object?>) return false;
    final tracking = frame.tracking[source];
    if (tracking == null) return false;
    for (final tracker in tracking.trackers) {
      if (tracker is! ExtremeTracker || !tracker.warm || tracker.broken) {
        continue;
      }
      final ranges = tracker.ranges;
      if (ranges == null) return false;
      final range = ranges[chunk.id];
      if (range == null) return true; // no live values: none can match
      final (low, high) = range;
      return switch (op) {
        Compare.gt => high <= value,
        Compare.gte => high < value,
        Compare.lt => low >= value,
        Compare.lte => low > value,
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
      Compare.gt || Compare.lte => asDouble.floor(),
      // x >= 2.5 is x >= 3; x < 2.5 is x < 3
      Compare.gte || Compare.lt => asDouble.ceil(),
    };
  }

  void _markLongs(
      Int64List data, int offset, int length, int target, Bitset out) {
    switch (op) {
      case Compare.gt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] > target) out.set(i);
        }
      case Compare.gte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] >= target) out.set(i);
        }
      case Compare.lt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] < target) out.set(i);
        }
      case Compare.lte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] <= target) out.set(i);
        }
    }
  }

  void _markDoubles(Float64List data, int offset, int length, Bitset out) {
    final target = value.toDouble();
    switch (op) {
      case Compare.gt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] > target) out.set(i);
        }
      case Compare.gte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] >= target) out.set(i);
        }
      case Compare.lt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] < target) out.set(i);
        }
      case Compare.lte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] <= target) out.set(i);
        }
    }
  }

  // tight typed loops; op switch hoisted out of the row loop
  void _markInts(
      Int32List data, int offset, int length, int target, Bitset out) {
    switch (op) {
      case Compare.gt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] > target) out.set(i);
        }
      case Compare.gte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] >= target) out.set(i);
        }
      case Compare.lt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] < target) out.set(i);
        }
      case Compare.lte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] <= target) out.set(i);
        }
    }
  }

  void _markFloats(Float32List data, int offset, int length, Bitset out) {
    // compare at stored precision so gt(0.1) skips a stored 0.1
    final target = toFloat32(value);
    switch (op) {
      case Compare.gt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] > target) out.set(i);
        }
      case Compare.gte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] >= target) out.set(i);
        }
      case Compare.lt:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] < target) out.set(i);
        }
      case Compare.lte:
        for (var i = 0; i < length; i++) {
          if (data[offset + i] <= target) out.set(i);
        }
    }
  }

  bool _test(num left, num right) => switch (op) {
        Compare.gt => left > right,
        Compare.gte => left >= right,
        Compare.lt => left < right,
        Compare.lte => left <= right,
      };
}

final class _EqualCondition extends _ColumnCondition {
  final Object value;

  const _EqualCondition(super.column, this.value);

  @override
  void _mark(Series<dynamic> series, Bitset out) {
    // each case binds the value with its own type rather than narrowing
    // one shared local, which the WebAssembly compiler of Dart 3.6
    // miscompiles
    switch ((series, value)) {
      case (StringSeries(:final text), final String value):
        text.markEquals(value, out);
      // bytes match by content, not by which list holds them
      case (BytesSeries(:final packed), final Uint8List value):
        packed.markEqualBytes(value, out);
      case (IntSeries(:final tensor), final num value):
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var i = 0; i < tensor.length; i++) {
          if (data[offset + i] == value) out.set(i);
        }
      case (FloatSeries(:final tensor), final num value):
        final data = tensor.buffer;
        final offset = tensor.offset;
        final target = toFloat32(value);
        for (var i = 0; i < tensor.length; i++) {
          if (data[offset + i] == target) out.set(i);
        }
      case (LongSeries(:final tensor), final num value):
        final data = tensor.buffer;
        final offset = tensor.offset;
        for (var i = 0; i < tensor.length; i++) {
          if (data[offset + i] == value) out.set(i);
        }
      case (DoubleSeries(:final tensor), final num value):
        final data = tensor.buffer;
        final offset = tensor.offset;
        final target = value.toDouble();
        for (var i = 0; i < tensor.length; i++) {
          if (data[offset + i] == target) out.set(i);
        }
      case (BoolSeries(:final values), final bool value):
        out.or(values);
        if (!value) out.invert();
      case (ObjectSeries(), final value):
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
  Bitset evaluate(FrameSegment chunk) {
    final out = super.evaluate(chunk);
    if (!values.contains(null)) return out;
    return out.or(_NullCondition(column).evaluate(chunk));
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
        ? {for (final value in values) value is num ? toFloat32(value) : value}
        : values;
    _markEach(series, out, lookup.contains);
  }
}

/// Compares two numeric expressions row by row.
final class PairCompareCondition extends Condition {
  final Expr<num?> left;
  final Compare op;
  final Expr<num?> right;

  const PairCompareCondition(this.left, this.op, this.right);

  @override
  void validate(Schema schema) {
    left.validate(schema);
    right.validate(schema);
  }

  @override
  Iterable<Column<Object?>> get columns => [...left.columns, ...right.columns];

  @override
  Bitset evaluate(FrameSegment chunk) {
    final a = left.series(chunk);
    final b = right.series(chunk);
    final out = Bitset(a.length);
    final whole = Arithmetic.wholeKind(left.resultKind) &&
        Arithmetic.wholeKind(right.resultKind);
    final List<num> x = whole ? wholeValues(a) : decimalValues(a);
    final List<num> y = whole ? wholeValues(b) : decimalValues(b);
    switch (op) {
      case Compare.gt:
        for (var i = 0; i < x.length; i++) {
          if (x[i] > y[i]) out.set(i);
        }
      case Compare.gte:
        for (var i = 0; i < x.length; i++) {
          if (x[i] >= y[i]) out.set(i);
        }
      case Compare.lt:
        for (var i = 0; i < x.length; i++) {
          if (x[i] < y[i]) out.set(i);
        }
      case Compare.lte:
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
  void validate(Schema schema) => column.validate(schema);

  @override
  Iterable<Column<Object?>> get columns => column.columns;

  @override
  Bitset evaluate(FrameSegment chunk) {
    final series = column.series(chunk);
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
double toFloat32(num value) {
  _float32Scratch[0] = value.toDouble();
  return _float32Scratch[0];
}

final class FoundCondition extends Condition {
  final Expr<Object?> key;
  final DataFrame other;
  final Expr<Object?> otherKey;

  late GroupEncoder _encoder;
  late Bitset _present;
  int _known = 0;

  // whole-number keys spanning a small range: one byte per value from
  // [_low], set where the other table has it, in native memory where
  // there is any, so workers can read it too
  Uint8List? _dense;
  int _low = 0;

  FoundCondition(this.key, this.other, this.otherKey);

  @override
  void validate(Schema schema) {
    key.validate(schema);
    otherKey.validate(other.schema);
    checkKeyPairs([key], [otherKey]);
    // read the other table afresh each time, so later edits are seen
    _encoder = GroupEncoder([key]);
    final rows = KeyedRows.of(other, [otherKey], _encoder);
    _known = _encoder.groupCount;
    _encoder.freeze();
    _present = Bitset(_known);
    for (final id in rows.ids) {
      if (id >= 0) _present.set(id);
    }
    _dense = null;
    _textTable = null;
    _textKeys = null;
    final kind = key.resultKind;
    final whole = _encoder.encoders.single;
    if ((kind == ColumnKind.ints || kind == ColumnKind.longs) &&
        whole is WholeKeyEncoder) {
      _denseFrom(whole.values());
    }
  }

  /// Fills [_dense] from the values of the present ids, when they span at
  /// most a few bytes per value or the direct-lookup limit.
  void _denseFrom(List<Object?> values) {
    var low = 0;
    var high = -1;
    var count = 0;
    for (var id = 0; id < _known; id++) {
      final value = values[id];
      if (value is! int || !_present[id]) continue;
      if (count++ == 0) {
        low = high = value;
      } else if (value < low) {
        low = value;
      } else if (value > high) {
        high = value;
      }
    }
    final span = high - low + 1;
    if (span > WholeKeyEncoder.directLimit && span > 8 * count) return;
    final size = span < 1 ? 1 : span;
    final dense =
        native.nativeAvailable ? native.ownedUint8(size) : Uint8List(size);
    for (var id = 0; id < _known; id++) {
      final value = values[id];
      if (value is int && _present[id]) dense[value - low] = 1;
    }
    _dense = dense;
    _low = low;
  }

  // text keys: the encoder's table and key bytes in native memory, made
  // when workers first need them
  Int32List? _textTable;
  Uint8List? _textKeys;

  @override
  Condition? get forWorkers {
    final text = _encoder.encoders.single;
    final column = key;
    if (text is TextKeyEncoder && column is Column<Object?>) {
      if (!native.nativeAvailable) return null;
      var table = _textTable;
      if (table == null) {
        table =
            _textTable = native.ownedInt32(text.slotCount * 4, zeroed: false);
        text.writeTable(table);
      }
      final arenaLength = text.arenaLength;
      final keys = _textKeys ??= native
          .ownedUint8(arenaLength < 1 ? 1 : arenaLength, zeroed: false)
        ..setRange(0, arenaLength, text.arena);
      return _TextFoundCondition(column, native.addressOf(table)!,
          text.slotCount - 1, native.addressOf(keys)!, text.arenaLength);
    }
    final dense = _dense;
    final address = dense == null ? null : native.addressOf(dense);
    if (dense == null || address == null) return null;
    return _DenseFoundCondition(key, _low, dense.length, address);
  }

  @override
  Iterable<Column<Object?>> get columns => key.columns;

  // reads the other table, which stays with its own isolate
  @override
  bool get portable => false;

  @override
  Bitset evaluate(FrameSegment chunk) {
    if (_dense case final dense?) {
      return denseFound(key.series(chunk), dense, _low);
    }
    final ids = _encoder.encode(chunk, null);
    final out = Bitset(chunk.length);
    for (var row = 0; row < ids.length; row++) {
      final id = ids[row];
      if (id >= 0 && id < _known && _present[id]) out.set(row);
    }
    // the shared null id may be present; missing values never match
    if (key.series(chunk).nulls case final nulls?) out.andNot(nulls);
    return out;
  }
}

/// [FoundCondition] as a worker evaluates it: whole-number keys looked up
/// in [span] bytes at [address], one per value from [low], set where the
/// other table has the value.
final class _DenseFoundCondition extends Condition {
  final Expr<Object?> key;
  final int low;
  final int span;
  final int address;

  const _DenseFoundCondition(this.key, this.low, this.span, this.address);

  @override
  void validate(Schema schema) {}

  @override
  Iterable<Column<Object?>> get columns => key.columns;

  @override
  Bitset evaluate(FrameSegment chunk) =>
      denseFound(key.series(chunk), native.viewUint8(address, span), low);
}

/// [FoundCondition] on a text column as a worker evaluates it: the other
/// table's keys are those of the hash table at [table], [mask] + 1 slots
/// as `native.lookupText` reads them, with key bytes at [arena].
final class _TextFoundCondition extends Condition {
  final Column<Object?> key;
  final int table;
  final int mask;
  final int arena;
  final int arenaLength;

  const _TextFoundCondition(
      this.key, this.table, this.mask, this.arena, this.arenaLength);

  @override
  void validate(Schema schema) {}

  @override
  Iterable<Column<Object?>> get columns => [key];

  @override
  Bitset evaluate(FrameSegment chunk) {
    final series = key.series(chunk) as StringSeries;
    final text = series.text;
    final out = Bitset(series.length);
    native.foundText(
        native.addressOf(text.bytes)!,
        native.addressOf(text.offsets)!,
        series.length,
        0,
        table,
        mask,
        arena,
        arenaLength,
        out.words);
    if (series.nulls case final nulls?) out.andNot(nulls);
    return out;
  }
}
