// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;
import 'dart:typed_data';
import 'bitset.dart';
import 'running_quantile.dart';
import 'double_tensor.dart';
import 'int_tensor.dart';
import 'long_tensor.dart';
import 'series.dart';
import 'condition.dart';
import 'group_by.dart';
import 'derived.dart';
import 'quantile.dart';
import 'monoid.dart';
import 'schema.dart';
import 'sort.dart';
import 'time.dart';
import 'data_frame.dart';

/// Something [DataFrame.track] can keep current: an [Agg], or an [Expr]
/// whose default totals are kept.
sealed class Trackable {}

/// A typed value for every row: a [Column], or arithmetic over columns.
///
/// Expressions are virtual columns. They are computed chunk by chunk with
/// typed loops whenever a filter, aggregation or group needs them, so
/// nothing is stored and they never go stale as rows change:
///
/// ```dart
/// final revenue = price * qty;
/// frame.filter(revenue > 100);
/// frame.compute(revenue.sum());
/// frame.track(revenue); // instant totals, kept current on every edit
/// ```
///
/// Arithmetic follows Dart's own number rules. The left side decides the
/// type: a decimal on the left accepts any number, while a whole number on
/// the left only accepts whole numbers, so `qty * price` must be written
/// `price * qty` or `qty.toDouble() * price`. A row where any input is
/// missing gives a missing result, and so does a whole-number `~/` or `%`
/// by zero.
sealed class Expr<T> implements Trackable {
  const Expr();

  /// The name results built from this expression start with: the name of
  /// its first column.
  String get name;

  /// How the values are stored when computed: a column's own kind, or
  /// [ColumnKind.longs] and [ColumnKind.doubles] for arithmetic.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  ColumnKind get resultKind;

  /// Whether a row can lack a value.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  bool get resultNullable;

  /// The columns this expression reads.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  Iterable<Column<Object?>> get columns;

  /// Throws when [schema] lacks a column this expression reads.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void validate(Schema schema) {
    for (final column in this.columns) {
      schema.indexOf(column);
    }
  }

  /// The values for every stored row of [chunk], deleted rows included.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  Series<Object?> series(FrameSegment chunk);

  /// The value for one stored row of [chunk].
  ///
  /// Meant for use inside Vectored; it may change between versions.
  Object? valueAt(FrameSegment chunk, int row);

  /// Meant for use inside Vectored; it may change between versions.
  bool uses(String column) => this.columns.any((c) => c.name == column);

  /// A typed handle for this expression's values once stored, such as a
  /// group key in a grouped frame; a column is its own handle.
  ///
  /// ```dart
  /// final byDay = frame.groupBy([at.date]).agg([Agg.count()]);
  /// byDay.get(at.date.column, 0); // the first day
  /// ```
  Column<T> get column => Column<T>.internal(name, resultKind, resultNullable);

  /// Sorts by this, smallest first, nulls last.
  SortKey get asc => SortKey.internal(this, false, false);

  /// Sorts by this, largest first, nulls last.
  SortKey get desc => SortKey.internal(this, true, false);
}

enum Op {
  add('+'),
  subtract('-'),
  multiply('*'),
  divide('/'),
  floorDivide('~/'),
  modulo('%'),
  power('pow'),
  negate('-'),
  abs('abs'),
  toDouble('toDouble');

  final String symbol;

  const Op(this.symbol);

  bool get isUnary =>
      this == Op.negate || this == Op.abs || this == Op.toDouble;
}

/// Arithmetic over one or two operands; [right] is an [Expr], a number, or
/// `null` for a unary operation.
final class Arithmetic<T> extends Expr<T> {
  final Op op;
  final Expr<Object?> left;
  final Object? right;

  // whole-number arithmetic stored as longs; decimals otherwise
  final bool _whole;

  Arithmetic(this.op, this.left, [this.right])
      : _whole = _isWhole(op, left, right);

  static bool _isWhole(Op op, Expr<Object?> left, Object? right) {
    if (op == Op.divide || op == Op.toDouble) return false;
    if (!wholeKind(left.resultKind)) return false;
    return switch (right) {
      null => true,
      final Expr<Object?> expr => wholeKind(expr.resultKind),
      final num number => number is int,
      _ => false,
    };
  }

  static bool wholeKind(ColumnKind kind) =>
      kind == ColumnKind.ints || kind == ColumnKind.longs;

  @override
  String get name => left.name;

  @override
  ColumnKind get resultKind => _whole ? ColumnKind.longs : ColumnKind.doubles;

  @override
  bool get resultNullable =>
      left.resultNullable ||
      (right is Expr<Object?> && (right as Expr<Object?>).resultNullable) ||
      (_whole && (op == Op.floorDivide || op == Op.modulo));

  @override
  Iterable<Column<Object?>> get columns => [
        ...left.columns,
        if (right case final Expr<Object?> expr) ...expr.columns,
      ];

  @override
  Object? valueAt(FrameSegment chunk, int row) {
    final a = left.valueAt(chunk, row);
    if (a == null) return null;
    final operand = right;
    final b = operand is Expr<Object?> ? operand.valueAt(chunk, row) : operand;
    if (b == null && !op.isUnary) return null;
    return _whole
        ? _applyWhole(a as int, b as int?)
        : _applyDecimal((a as num).toDouble(), (b as num?)?.toDouble());
  }

  int? _applyWhole(int a, int? b) => switch (op) {
        Op.add => a + b!,
        Op.subtract => a - b!,
        Op.multiply => a * b!,
        Op.floorDivide => b == 0 ? null : a ~/ b!,
        Op.modulo => b == 0 ? null : a % b!,
        Op.power => _wholePower(a, b!),
        Op.negate => -a,
        Op.abs => a.abs(),
        Op.divide || Op.toDouble => throw StateError('Not whole arithmetic'),
      };

  double _applyDecimal(double a, double? b) => switch (op) {
        Op.add => a + b!,
        Op.subtract => a - b!,
        Op.multiply => a * b!,
        Op.divide => a / b!,
        Op.floorDivide => (a / b!).floorToDouble(),
        Op.modulo => a % b!,
        Op.power => math.pow(a, b!).toDouble(),
        Op.negate => -a,
        Op.abs => a.abs(),
        Op.toDouble => a,
      };

  static int _wholePower(int base, int exponent) {
    var result = 1;
    var factor = base;
    var remaining = exponent;
    while (remaining > 0) {
      if (remaining & 1 == 1) result *= factor;
      factor *= factor;
      remaining >>= 1;
    }
    return result;
  }

  @override
  Series<Object?> series(FrameSegment chunk) {
    final a = left.series(chunk);
    final operand = right;
    final b = operand is Expr<Object?> ? operand.series(chunk) : null;
    var nulls = a.nulls;
    if (b?.nulls case final more?) nulls = nulls == null ? more : nulls | more;
    return _zeroMissing(_whole
        ? _wholeSeries(a, b, operand, nulls)
        : _decimalSeries(a, b, operand, nulls));
  }

  Series<Object?> _wholeSeries(
      Series<Object?> a, Series<Object?>? b, Object? operand, Bitset? nulls) {
    final x = wholeValues(a);
    final length = x.length;
    final out = Int64List(length);
    if (op.isUnary) {
      for (var i = 0; i < length; i++) {
        out[i] = _applyWhole(x[i], null)!;
      }
    } else if (b == null) {
      final y = operand as int;
      switch (op) {
        case Op.add:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] + y;
          }
        case Op.subtract:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] - y;
          }
        case Op.multiply:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] * y;
          }
        case Op.floorDivide || Op.modulo when y == 0:
          nulls = Bitset.filled(length, true);
        default:
          for (var i = 0; i < length; i++) {
            out[i] = _applyWhole(x[i], y)!;
          }
      }
    } else {
      final y = wholeValues(b);
      switch (op) {
        case Op.add:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] + y[i];
          }
        case Op.subtract:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] - y[i];
          }
        case Op.multiply:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] * y[i];
          }
        case Op.floorDivide || Op.modulo:
          Bitset? zeros;
          for (var i = 0; i < length; i++) {
            final divisor = y[i];
            if (divisor == 0) {
              (zeros ??= Bitset(length)).set(i);
              continue;
            }
            out[i] = op == Op.floorDivide ? x[i] ~/ divisor : x[i] % divisor;
          }
          if (zeros != null) nulls = nulls == null ? zeros : nulls | zeros;
        default:
          for (var i = 0; i < length; i++) {
            out[i] = _applyWhole(x[i], y[i])!;
          }
      }
    }
    return LongSeries(name, LongTensor.wrap(out), nulls: nulls);
  }

  Series<Object?> _decimalSeries(
      Series<Object?> a, Series<Object?>? b, Object? operand, Bitset? nulls) {
    final x = decimalValues(a);
    final length = x.length;
    final out = Float64List(length);
    if (op.isUnary) {
      for (var i = 0; i < length; i++) {
        out[i] = _applyDecimal(x[i], null);
      }
    } else if (b == null) {
      final y = (operand as num).toDouble();
      switch (op) {
        case Op.add:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] + y;
          }
        case Op.subtract:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] - y;
          }
        case Op.multiply:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] * y;
          }
        case Op.divide:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] / y;
          }
        default:
          for (var i = 0; i < length; i++) {
            out[i] = _applyDecimal(x[i], y);
          }
      }
    } else {
      final y = decimalValues(b);
      switch (op) {
        case Op.add:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] + y[i];
          }
        case Op.subtract:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] - y[i];
          }
        case Op.multiply:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] * y[i];
          }
        case Op.divide:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] / y[i];
          }
        default:
          for (var i = 0; i < length; i++) {
            out[i] = _applyDecimal(x[i], y[i]);
          }
      }
    }
    return DoubleSeries(name, DoubleTensor.wrap(out), nulls: nulls);
  }

  @override
  bool operator ==(Object other) =>
      other is Arithmetic &&
      other.op == op &&
      other.left == left &&
      other.right == right;

  @override
  int get hashCode => Object.hash(op, left, right);

  @override
  String toString() => op.isUnary
      ? '${op.symbol}($left)'
      : op == Op.power
          ? '$left.pow($right)'
          : '($left ${op.symbol} $right)';
}

/// A whole-number series' stored values, without copying.
List<int> wholeValues(Series<Object?> series) => switch (series) {
      IntSeries(:final tensor) => Int32List.sublistView(
          tensor.buffer, tensor.offset, tensor.offset + tensor.length),
      LongSeries(:final tensor) => Int64List.sublistView(
          tensor.buffer, tensor.offset, tensor.offset + tensor.length),
      _ => throw StateError('Not a whole-number series'),
    };

/// A numeric series' stored values as decimals; whole numbers are
/// converted.
List<double> decimalValues(Series<Object?> series) => switch (series) {
      FloatSeries(:final tensor) => Float32List.sublistView(
          tensor.buffer, tensor.offset, tensor.offset + tensor.length),
      DoubleSeries(:final tensor) => Float64List.sublistView(
          tensor.buffer, tensor.offset, tensor.offset + tensor.length),
      IntSeries() || LongSeries() => Float64List.fromList([
          for (final value in wholeValues(series)) value.toDouble(),
        ]),
      _ => throw StateError('Not a numeric series'),
    };

/// Sets missing rows of a computed numeric [series] to zero, like stored
/// columns, so typed sums over it stay exact.
Series<Object?> _zeroMissing(Series<Object?> series) {
  final missing = series.nulls;
  if (missing == null) return series;
  switch (series) {
    case LongSeries(:final tensor):
      for (final row in missing.toIndices()) {
        tensor.buffer[tensor.offset + row] = 0;
      }
    case DoubleSeries(:final tensor):
      for (final row in missing.toIndices()) {
        tensor.buffer[tensor.offset + row] = 0;
      }
    default:
  }
  return series;
}

/// Stores computed [values] of [kind] in a new series; numeric kinds are
/// widened to longs and doubles, like arithmetic results.
Series<Object?> seriesOf(String name, ColumnKind kind, List<Object?> values) {
  final builder = ColumnBuilder.of(
      Column<Object?>.internal(name, _computedKind(kind), true), values.length);
  builder.load(values, 0, values.length);
  return _zeroMissing(builder.build());
}

/// How computed values of [kind] are stored.
ColumnKind _computedKind(ColumnKind kind) => switch (kind) {
      ColumnKind.ints || ColumnKind.longs => ColumnKind.longs,
      ColumnKind.floats || ColumnKind.doubles => ColumnKind.doubles,
      _ => kind,
    };

/// [value] as stored in a computed series of [kind].
Object? _computedValue(ColumnKind kind, Object? value) =>
    value is num && (kind == ColumnKind.floats || kind == ColumnKind.doubles)
        ? value.toDouble()
        : value;

/// [source], with [fallback] wherever a row has no value.
final class _Coalesce<T> extends Expr<T> {
  final Expr<Object?> source;
  final Object fallback;

  _Coalesce(this.source, this.fallback);

  @override
  String get name => source.name;

  @override
  ColumnKind get resultKind => _computedKind(source.resultKind);

  @override
  bool get resultNullable => false;

  @override
  Iterable<Column<Object?>> get columns => source.columns;

  @override
  Object? valueAt(FrameSegment chunk, int row) =>
      _computedValue(source.resultKind, source.valueAt(chunk, row) ?? fallback);

  @override
  Series<Object?> series(FrameSegment chunk) {
    final series = source.series(chunk);
    final nulls = series.nulls;
    switch (resultKind) {
      case ColumnKind.longs:
        final out = Int64List.fromList(wholeValues(series));
        if (nulls != null) {
          for (final row in nulls.toIndices()) {
            out[row] = fallback as int;
          }
        }
        return LongSeries(name, LongTensor.wrap(out));
      case ColumnKind.doubles:
        final out = Float64List.fromList(decimalValues(series));
        if (nulls != null) {
          final value = (fallback as num).toDouble();
          for (final row in nulls.toIndices()) {
            out[row] = value;
          }
        }
        return DoubleSeries(name, DoubleTensor.wrap(out));
      default:
        if (nulls == null) return series;
        return seriesOf(name, resultKind, [
          for (var row = 0; row < series.length; row++)
            series.valueAt(row) ?? fallback,
        ]);
    }
  }

  @override
  bool operator ==(Object other) =>
      other is _Coalesce &&
      other.source == source &&
      other.fallback == fallback;

  @override
  int get hashCode => Object.hash(_Coalesce, source, fallback);

  @override
  String toString() => '$source.orElse($fallback)';
}

/// [source] where [keep] selects the row, [otherwise] elsewhere; a number,
/// text, flag or expression.
final class _Choose<T> extends Expr<T> {
  final Expr<Object?> source;
  final Condition keep;
  final Object otherwise;

  _Choose(this.source, this.keep, this.otherwise);

  @override
  String get name => source.name;

  @override
  ColumnKind get resultKind {
    final other = otherwise;
    final otherKind = other is Expr<Object?> ? other.resultKind : null;
    final decimal = !isWhole(source.resultKind) ||
        (otherKind != null ? !isWhole(otherKind) : other is! int);
    return source.resultKind.isNumeric
        ? (decimal ? ColumnKind.doubles : ColumnKind.longs)
        : source.resultKind;
  }

  @override
  bool get resultNullable =>
      source.resultNullable ||
      (otherwise is Expr<Object?> &&
          (otherwise as Expr<Object?>).resultNullable);

  @override
  Iterable<Column<Object?>> get columns => [
        ...source.columns,
        ...keep.columns,
        if (otherwise case final Expr<Object?> other) ...other.columns,
      ];

  @override
  void validate(Schema schema) {
    super.validate(schema);
    keep.validate(schema);
  }

  @override
  Object? valueAt(FrameSegment chunk, int row) {
    final other = otherwise;
    final value = keep.evaluate(chunk)[row]
        ? source.valueAt(chunk, row)
        : (other is Expr<Object?> ? other.valueAt(chunk, row) : other);
    return _computedValue(resultKind, value);
  }

  @override
  Series<Object?> series(FrameSegment chunk) {
    final selected = keep.evaluate(chunk);
    final a = source.series(chunk);
    final other = otherwise;
    final b = other is Expr<Object?> ? other.series(chunk) : null;
    final length = a.length;
    // a row is missing when the value it takes is missing
    Bitset? nulls;
    if (a.nulls case final aNulls?) nulls = aNulls & selected;
    if (b?.nulls case final bNulls?) {
      final fromB = bNulls.copy().andNot(selected);
      nulls = nulls == null ? fromB : nulls.or(fromB);
    }
    if (nulls != null && !nulls.any) nulls = null;
    switch (resultKind) {
      case ColumnKind.longs:
        final x = wholeValues(a);
        final y = b == null ? null : wholeValues(b);
        final fill = b == null ? other as int : 0;
        final out = Int64List(length);
        for (var i = 0; i < length; i++) {
          out[i] = selected[i] ? x[i] : (y == null ? fill : y[i]);
        }
        return _zeroMissing(
            LongSeries(name, LongTensor.wrap(out), nulls: nulls));
      case ColumnKind.doubles:
        final x = decimalValues(a);
        final y = b == null ? null : decimalValues(b);
        final fill = b == null ? (other as num).toDouble() : 0.0;
        final out = Float64List(length);
        for (var i = 0; i < length; i++) {
          out[i] = selected[i] ? x[i] : (y == null ? fill : y[i]);
        }
        return _zeroMissing(
            DoubleSeries(name, DoubleTensor.wrap(out), nulls: nulls));
      default:
        return seriesOf(name, resultKind, [
          for (var row = 0; row < length; row++)
            selected[row]
                ? a.valueAt(row)
                : (b == null ? other : b.valueAt(row)),
        ]);
    }
  }

  // conditions have no value equality, so each choice is its own key
  @override
  String toString() => '$source.where(..., otherwise: $otherwise)';
}

/// Checks that [other] can fill rows of an expression of [kind]: a value
/// or an expression of the same family.
Object _fillFor(ColumnKind kind, Object other, String what) {
  final ok = switch (kind) {
    ColumnKind.ints ||
    ColumnKind.longs =>
      other is int || other is Expr<Object?> && isWhole(other.resultKind),
    ColumnKind.floats ||
    ColumnKind.doubles =>
      other is num || other is Expr<Object?> && other.resultKind.isNumeric,
    ColumnKind.strings =>
      other is String || other is Expr<Object?> && other.resultKind == kind,
    ColumnKind.bools =>
      other is bool || other is Expr<Object?> && other.resultKind == kind,
    ColumnKind.bytes =>
      other is Uint8List || other is Expr<Object?> && other.resultKind == kind,
    ColumnKind.dateTimes =>
      other is DateTime || other is Expr<Object?> && other.resultKind == kind,
    ColumnKind.dates => other is DateTime && DateSeries.isDate(other) ||
        other is Expr<Object?> && other.resultKind == kind,
    ColumnKind.durations =>
      other is Duration || other is Expr<Object?> && other.resultKind == kind,
  };
  if (!ok) {
    throw ArgumentError.value(
        other, what, 'Does not match ${kind.label} values');
  }
  return other;
}

/// Filling and choosing values row by row, for any column or expression.
extension Choices<T> on Expr<T> {
  /// This where [keep] selects the row, and [otherwise] elsewhere: a value
  /// or an expression of the same kind.
  ///
  /// ```dart
  /// // a 10% discount on orders of more than 10
  /// final charged = (price * 0.9).where(qty > 10, otherwise: price);
  /// ```
  ///
  /// The same type rule as arithmetic applies: whole numbers only take
  /// whole numbers, while decimals take any number.
  Expr<T> where(Condition keep, {required Object otherwise}) {
    _fillFor(resultKind, otherwise, 'otherwise');
    if (otherwise is Expr<Object?> && otherwise.resultNullable && null is! T) {
      throw ArgumentError.value('$otherwise', 'otherwise',
          'May be missing, but $this is not; use orElse on it first');
    }
    return _Choose<T>(this, keep, otherwise);
  }
}

/// Filling in missing values.
extension Fallbacks<T extends Object> on Expr<T?> {
  /// This, with [fallback] wherever a row has no value.
  ///
  /// ```dart
  /// frame.sum(discount.orElse(0));
  /// ```
  Expr<T> orElse(T fallback) =>
      _Coalesce<T>(this, _fillFor(resultKind, fallback, 'fallback'));
}

Object _wholeOperand(Object other) => switch (other) {
      int() || Expr<int?>() => other,
      _ => throw ArgumentError.value(other, 'other',
          'Whole-number arithmetic takes whole numbers; use toDouble() first'),
    };

Object _numberOperand(Object other) => switch (other) {
      num() || Expr<num?>() => other,
      _ => throw ArgumentError.value(other, 'other', 'Expected a number'),
    };

/// Arithmetic and totals for whole-number expressions, such as
/// [Column.ints] and [Column.longs] columns.
///
/// Results are 64-bit whole numbers, except `/`, which gives decimals.
extension WholeExpressions on Expr<int?> {
  /// This plus [other], a whole number or whole-number expression.
  Expr<int?> operator +(Object other) =>
      Arithmetic(Op.add, this, _wholeOperand(other));

  /// This minus [other], a whole number or whole-number expression.
  Expr<int?> operator -(Object other) =>
      Arithmetic(Op.subtract, this, _wholeOperand(other));

  /// This times [other], a whole number or whole-number expression.
  Expr<int?> operator *(Object other) =>
      Arithmetic(Op.multiply, this, _wholeOperand(other));

  /// This divided by [other], any number or numeric expression, as a
  /// decimal.
  Expr<double?> operator /(Object other) =>
      Arithmetic(Op.divide, this, _numberOperand(other));

  /// Whole-number division; missing where [other] is zero.
  Expr<int?> operator ~/(Object other) =>
      Arithmetic(Op.floorDivide, this, _wholeOperand(other));

  /// The remainder of whole-number division; missing where [other] is
  /// zero.
  Expr<int?> operator %(Object other) =>
      Arithmetic(Op.modulo, this, _wholeOperand(other));

  /// The negated value.
  Expr<int?> operator -() => Arithmetic(Op.negate, this);

  /// The absolute value.
  Expr<int?> abs() => Arithmetic(Op.abs, this);

  /// This raised to the whole, non-negative [exponent].
  Expr<int?> pow(int exponent) {
    RangeError.checkNotNegative(exponent, 'exponent');
    return Arithmetic(Op.power, this, exponent);
  }

  /// The same values as decimals.
  Expr<double?> toDouble() => Arithmetic(Op.toDouble, this);

  /// The sum of the values, exact in 64-bit whole numbers.
  Agg<int> sum({String? as}) => Agg.single(
      AggPart(this, Monoids.wholeSum, Kernel.sum),
      Column<int>.internal(as ?? '${name}_sum', ColumnKind.longs, false));
}

/// Arithmetic and totals for decimal expressions, such as [Column.floats]
/// and [Column.doubles] columns.
///
/// Results are full-precision decimals.
extension DecimalExpressions on Expr<double?> {
  /// This plus [other], any number or numeric expression.
  Expr<double?> operator +(Object other) =>
      Arithmetic(Op.add, this, _numberOperand(other));

  /// This minus [other], any number or numeric expression.
  Expr<double?> operator -(Object other) =>
      Arithmetic(Op.subtract, this, _numberOperand(other));

  /// This times [other], any number or numeric expression.
  Expr<double?> operator *(Object other) =>
      Arithmetic(Op.multiply, this, _numberOperand(other));

  /// This divided by [other], any number or numeric expression.
  Expr<double?> operator /(Object other) =>
      Arithmetic(Op.divide, this, _numberOperand(other));

  /// The negated value.
  Expr<double?> operator -() => Arithmetic(Op.negate, this);

  /// The absolute value.
  Expr<double?> abs() => Arithmetic(Op.abs, this);

  /// This raised to [exponent], any number or numeric expression.
  Expr<double?> pow(Object exponent) =>
      Arithmetic(Op.power, this, _numberOperand(exponent));

  /// The sum of the values.
  Agg<double> sum({String? as}) => Agg.single(
      AggPart(this, Monoids.decimalSum, Kernel.sum),
      Column<double>.internal(as ?? '${name}_sum', ColumnKind.doubles, false));
}

/// Statistics for any numeric expression.
extension NumberAggregations on Expr<num?> {
  /// The average value, or `null` when there are none.
  Agg<double?> mean({String? as}) => Agg.single(
      AggPart.over(this, Derived.mean, Kernel.mean),
      Column.doubles(as ?? '${name}_mean').nullable);

  /// The sample variance, or `null` with fewer than two values.
  Agg<double?> variance({String? as}) => Agg.single(
      AggPart.over(this, Derived.variance, null),
      Column.doubles(as ?? '${name}_variance').nullable);

  /// The sample standard deviation, or `null` with fewer than two values.
  Agg<double?> standardDeviation({String? as}) => Agg.single(
      AggPart.over(this, Derived.standardDeviation, null),
      Column.doubles(as ?? '${name}_sd').nullable);

  /// The middle value, or the mean of the two middle values when there is
  /// an even number of them; `null` when there are none. NaN sorts after
  /// every other number.
  ///
  /// Found without sorting each time it is asked. Tracked with
  /// [DataFrame.track], it is kept in two heaps instead: every add, delete
  /// and edit costs about `log n`, and reading it costs nothing.
  Agg<double?> median({String? as}) => Agg.single(
      AggPart(this, medianAggregation, null),
      Column.doubles(as ?? '${name}_median').nullable);

  /// The value [fraction] of the way up the sorted values, from 0 (the
  /// smallest) to 1 (the largest), interpolated in a straight line between
  /// the two values it lies between; `null` when there are none. A
  /// quantile at 0.5 is the [median]. The result column is named like
  /// `score_quantile_0.9` unless [as] says otherwise.
  ///
  /// Costs as [median] does, tracked or not; each tracked fraction keeps
  /// its own two heaps.
  Agg<double?> quantile(double fraction, {String? as}) {
    checkFraction(fraction);
    return Agg.single(AggPart(this, QuantileAggregation(fraction), null),
        Column.doubles(as ?? '${name}_quantile_$fraction').nullable);
  }
}

/// Aggregations for expressions of any type.
extension Aggregations<T> on Expr<T> {
  /// How many rows hold a value.
  Agg<int> count({String? as}) => Agg.single(
      AggPart(this, Monoids.count, null), Column.ints(as ?? '${name}_count'));

  /// The first value, in row order, or `null` when there are none.
  Agg<T?> first({String? as}) => Agg.single(
      AggPart(this, Monoids.first<Object>(), Kernel.first),
      _resultLike(this, as ?? '${name}_first'));

  /// The last value, in row order, or `null` when there are none.
  Agg<T?> last({String? as}) => Agg.single(
      AggPart(this, Monoids.last<Object>(), Kernel.last),
      _resultLike(this, as ?? '${name}_last'));
}

/// Aggregations for expressions whose values can be ordered.
extension OrderedAggregations<T extends Comparable<Object>?> on Expr<T> {
  /// The smallest value, or `null` when there are none.
  Agg<T?> min({String? as}) => _extreme(Kernel.min, as ?? '${name}_min');

  /// The largest value, or `null` when there are none.
  Agg<T?> max({String? as}) => _extreme(Kernel.max, as ?? '${name}_max');

  Agg<T?> _extreme(Kernel kernel, String name) {
    final monoid = kernel == Kernel.min
        ? Monoids.min<Comparable<Object>>()
        : Monoids.max<Comparable<Object>>();
    final into = _resultLike(this, name);
    if (!resultKind.isTemporal) {
      return Agg.single(AggPart(this, monoid, kernel), into);
    }
    // dates and times compare as their stored ints, on the typed paths
    final kind = resultKind;
    return Agg.internal([AggPart(Raw<int?>(this), monoid, kernel)], (results) {
      final raw = results[0];
      return raw == null ? null : decodeTime(kind, raw as int) as T?;
    }, into);
  }
}

/// A result column storing values like [source].
Column<T?> _resultLike<T>(Expr<T> source, String name) =>
    Column<T?>.internal(name, source.resultKind, source.resultNullable);

/// Applies an [Aggregation] to an expression.
extension AggregationOver<V, R> on Aggregation<V, R> {
  /// This aggregation computed over [source], skipping missing values.
  ///
  /// Give [into] to use the result in [GroupBy.agg] or [GroupBy.live],
  /// which need a typed column to hold it.
  ///
  /// ```dart
  /// frame.compute(sumOfSquares.over(price));
  /// frame.groupBy([team]).agg([
  ///   sumOfSquares.over(price, into: Column.doubles('squares')),
  /// ]);
  /// ```
  Agg<R> over(Expr<V?> source, {Column<R>? into}) =>
      Agg.internal([AggPart.over(source, this, null)], null, into);
}

/// Formulas over whole-number aggregations, such as `x.max() - x.min()`.
extension WholeAggArithmetic on Agg<int?> {
  /// This plus [other], a whole number or whole-number [Agg].
  Agg<int?> operator +(Object other) => _wholeFormula(this, other, '+', _add);

  /// This minus [other], a whole number or whole-number [Agg].
  Agg<int?> operator -(Object other) =>
      _wholeFormula(this, other, '-', _subtract);

  /// This times [other], a whole number or whole-number [Agg].
  Agg<int?> operator *(Object other) =>
      _wholeFormula(this, other, '*', _multiply);

  /// This divided by [other], any number or numeric [Agg].
  Agg<double?> operator /(Object other) =>
      _decimalFormula(this, other, '/', _divide);
}

/// Formulas over numeric aggregations, such as `sales.sum() / qty.sum()`.
extension DecimalAggArithmetic on Agg<double?> {
  /// This plus [other], any number or numeric [Agg].
  Agg<double?> operator +(Object other) =>
      _decimalFormula(this, other, '+', _add);

  /// This minus [other], any number or numeric [Agg].
  Agg<double?> operator -(Object other) =>
      _decimalFormula(this, other, '-', _subtract);

  /// This times [other], any number or numeric [Agg].
  Agg<double?> operator *(Object other) =>
      _decimalFormula(this, other, '*', _multiply);

  /// This divided by [other], any number or numeric [Agg].
  Agg<double?> operator /(Object other) =>
      _decimalFormula(this, other, '/', _divide);
}

num _add(num a, num b) => a + b;
num _subtract(num a, num b) => a - b;
num _multiply(num a, num b) => a * b;
num _divide(num a, num b) => a / b;

Agg<int?> _wholeFormula(
    Agg<int?> left, Object right, String symbol, num Function(num, num) op) {
  final into = Column<int?>.internal(
      '${left.label} $symbol ${_labelOf(right)}', ColumnKind.longs, true);
  return switch (right) {
    final int number =>
      left.map((a) => a == null ? null : op(a, number) as int, into: into),
    final Agg<int?> agg => left.zip(
        agg, (a, b) => a == null || b == null ? null : op(a, b) as int,
        into: into),
    _ => throw ArgumentError.value(right, 'other',
        'Whole-number formulas take whole numbers or whole-number aggs'),
  };
}

Agg<double?> _decimalFormula(
    Agg<num?> left, Object right, String symbol, num Function(num, num) op) {
  final into =
      Column.doubles('${left.label} $symbol ${_labelOf(right)}').nullable;
  return switch (right) {
    final num number =>
      left.map((a) => a == null ? null : op(a, number).toDouble(), into: into),
    final Agg<num?> agg => left.zip(
        agg, (a, b) => a == null || b == null ? null : op(a, b).toDouble(),
        into: into),
    _ => throw ArgumentError.value(
        right, 'other', 'Expected a number or a numeric agg'),
  };
}

String _labelOf(Object operand) =>
    operand is Agg<Object?> ? operand.label : '$operand';

/// A typed handle to a column; the compiler checks every value against [T].
///
/// ```dart
/// final age = Column.ints('age');
/// final email = Column.strings('email').nullable; // Column<String?>
/// ```
///
/// Handles compare equal when their name, kind and nullability match.
///
/// A column is also an [Expr], so it filters, aggregates and does
/// arithmetic directly: `age.gt(30)`, `salary.sum()`, `price * qty`.
final class Column<T> extends Expr<T> {
  /// The column name.
  @override
  final String name;

  /// How the column stores its values.
  final ColumnKind kind;

  /// Whether rows may hold no value.
  final bool isNullable;

  /// Meant for use inside Vectored; it may change between versions.
  const Column.internal(this.name, this.kind, this.isNullable);

  /// A column of 32-bit whole numbers (about ±2.1 billion).
  static Column<int> ints(String name) =>
      Column.internal(_checkName(name), ColumnKind.ints, false);

  /// A column of 64-bit whole numbers, for timestamps and large ids.
  static Column<int> longs(String name) =>
      Column.internal(_checkName(name), ColumnKind.longs, false);

  /// A column of 32-bit decimals (about 7 significant digits).
  static Column<double> floats(String name) =>
      Column.internal(_checkName(name), ColumnKind.floats, false);

  /// A column of full-precision 64-bit decimals.
  static Column<double> doubles(String name) =>
      Column.internal(_checkName(name), ColumnKind.doubles, false);

  /// A column of text.
  static Column<String> strings(String name) =>
      Column.internal(_checkName(name), ColumnKind.strings, false);

  /// A column of true/false flags.
  static Column<bool> bools(String name) =>
      Column.internal(_checkName(name), ColumnKind.bools, false);

  /// A column of raw binary values, such as hashes, ids or small files.
  ///
  /// Values compare byte by byte: filters, grouping, joins and sorting
  /// work on the exact bytes. Totals and averages do not apply.
  static Column<Uint8List> bytes(String name) =>
      Column.internal(_checkName(name), ColumnKind.bytes, false);

  /// A column of instants in time, exact to the microsecond.
  ///
  /// Any [DateTime] can be stored, local or UTC: the instant is kept, and
  /// values read back in UTC. Use `.local` on the column to read parts or
  /// format in the device's time zone.
  static Column<DateTime> dateTimes(String name) =>
      Column.internal(_checkName(name), ColumnKind.dateTimes, false);

  /// A column of calendar dates, such as birthdays or due dates.
  ///
  /// Store a [DateTime] with no time of day, like `DateTime(2024, 3, 10)`;
  /// its date is kept as written. Values read back as UTC midnight. A
  /// value with a time of day is rejected rather than cut short.
  static Column<DateTime> dates(String name) =>
      Column.internal(_checkName(name), ColumnKind.dates, false);

  /// A column of lengths of time, exact to the microsecond.
  static Column<Duration> durations(String name) =>
      Column.internal(_checkName(name), ColumnKind.durations, false);

  /// The same column, allowing rows without a value.
  Column<T?> get nullable => Column<T?>.internal(name, kind, true);

  /// A handle of the same type for a column called [name], such as one
  /// renamed by [DataFrame.join].
  Column<T> named(String name) =>
      Column<T>.internal(_checkName(name), kind, isNullable);

  /// Pairs this column with its [values] for [DataFrame.of].
  ColumnData<T> of(List<T> values) => ColumnData.internal(this, values);

  @override
  Column<T> get column => this;

  @override
  ColumnKind get resultKind => kind;

  @override
  bool get resultNullable => isNullable;

  @override
  Iterable<Column<Object?>> get columns => [this];

  @override
  Series<Object?> series(FrameSegment chunk) => chunk.columns[name]!;

  @override
  Object? valueAt(FrameSegment chunk, int row) =>
      chunk.columns[name]!.valueAt(row);

  @override
  bool operator ==(Object other) =>
      other is Column &&
      other.name == name &&
      other.kind == kind &&
      other.isNullable == isNullable;

  @override
  int get hashCode => Object.hash(name, kind, isNullable);

  @override
  String toString() => '$name: ${kind.label}${isNullable ? '?' : ''}';

  static String _checkName(String name) {
    if (name.isEmpty) throw ArgumentError('Column names must not be empty');
    return name;
  }
}

/// Temporal values seen as their stored ints: microseconds for instants
/// and durations, days for dates.
final class Raw<T> extends Expr<T> {
  final Expr<Object?> source;

  Raw(this.source);

  @override
  String get name => source.name;

  @override
  ColumnKind get resultKind => storageKind(source.resultKind);

  @override
  bool get resultNullable => source.resultNullable;

  @override
  Iterable<Column<Object?>> get columns => source.columns;

  @override
  Series<Object?> series(FrameSegment chunk) => untag(source.series(chunk));

  @override
  Object? valueAt(FrameSegment chunk, int row) {
    final value = source.valueAt(chunk, row);
    return value == null ? null : encodeTime(source.resultKind, value);
  }

  @override
  bool operator ==(Object other) => other is Raw && other.source == source;

  @override
  int get hashCode => Object.hash(Raw, source);

  @override
  String toString() => 'raw($source)';
}

/// Whole numbers read as temporal values of [kind], in stored form.
final class AsTime<T> extends Expr<T> {
  final Expr<Object?> inner;
  final ColumnKind kind;

  AsTime(this.inner, this.kind);

  @override
  String get name => inner.name;

  @override
  ColumnKind get resultKind => kind;

  @override
  bool get resultNullable => inner.resultNullable;

  @override
  Iterable<Column<Object?>> get columns => inner.columns;

  @override
  Series<Object?> series(FrameSegment chunk) {
    final series = inner.series(chunk);
    if (kind == ColumnKind.dates && series is LongSeries) {
      return retag(
          kind,
          IntSeries(series.name,
              IntTensor.wrap(Int32List.fromList(wholeValues(series))),
              nulls: series.nulls));
    }
    if (kind != ColumnKind.dates && series is IntSeries) {
      return retag(
          kind,
          LongSeries(series.name,
              LongTensor.wrap(Int64List.fromList(wholeValues(series))),
              nulls: series.nulls));
    }
    return retag(kind, series);
  }

  @override
  Object? valueAt(FrameSegment chunk, int row) {
    final value = inner.valueAt(chunk, row);
    return value == null ? null : decodeTime(kind, value as int);
  }

  @override
  bool operator ==(Object other) =>
      other is AsTime && other.inner == inner && other.kind == kind;

  @override
  int get hashCode => Object.hash(AsTime, inner, kind);

  @override
  String toString() => '$inner as ${kind.label}';
}

/// A value computed from each row of a date, time or text expression.
///
/// [slow] works on the value as read in the zone; [fast], when given,
/// works on the stored microseconds (shifted into a fixed zone) and gives
/// the result in stored form, with no objects made per row.
final class TimeMap<T> extends Expr<T> {
  final Expr<Object?> source;
  final String part;
  final ColumnKind kind;
  final Zone zone;
  final Object? Function(Object value) slow;
  final int Function(int micros)? fast;
  final bool mayFail;

  // what the computation is, for equality: same part, same arguments
  final Object key;

  TimeMap(this.source, this.part, this.kind, this.zone, this.slow,
      {this.fast, this.mayFail = false, Object? key})
      : key = key ?? part;

  @override
  String get name => '${source.name}_$part';

  @override
  ColumnKind get resultKind => kind;

  @override
  bool get resultNullable => source.resultNullable || mayFail;

  @override
  Iterable<Column<Object?>> get columns => source.columns;

  bool get _datesIn => source.resultKind == ColumnKind.dates;

  int get _shift => switch (zone) {
        Offset(:final micros) when !_datesIn => micros,
        _ => 0,
      };

  /// [value] as read in this zone.
  Object _inZone(Object value) {
    if (value is! DateTime || _datesIn) return value;
    return switch (zone) {
      Utc() => value,
      Offset(:final micros) => DateTime.fromMicrosecondsSinceEpoch(
          value.microsecondsSinceEpoch + micros,
          isUtc: true),
      Local() => value.toLocal(),
    };
  }

  /// A computed instant in this zone's reckoning, as a true instant.
  Object? _fromZone(Object? value) {
    if (value is! DateTime || kind != ColumnKind.dateTimes) return value;
    if (zone case Offset(:final micros) when !_datesIn) {
      return DateTime.fromMicrosecondsSinceEpoch(
          value.microsecondsSinceEpoch - micros,
          isUtc: true);
    }
    return value;
  }

  Object? _compute(Object? value) => value == null
      ? null
      : normalizeTime(kind, _fromZone(slow(_inZone(value))));

  @override
  Object? valueAt(FrameSegment chunk, int row) =>
      _compute(source.valueAt(chunk, row));

  @override
  Series<Object?> series(FrameSegment chunk) {
    final series = source.series(chunk);
    final fast = this.fast;
    if (fast != null && zone is! Local && source.resultKind.isTemporal) {
      return _fastSeries(series, fast);
    }
    return seriesOf(name, kind, [
      for (var row = 0; row < series.length; row++)
        _compute(series.valueAt(row)),
    ]);
  }

  Series<Object?> _fastSeries(Series<Object?> series, int Function(int) fast) {
    final raw = wholeValues(untag(series));
    final nulls = series.nulls;
    final scale = _datesIn ? microsPerDay : 1;
    final shift = _shift;
    final unshift = kind == ColumnKind.dateTimes ? shift : 0;
    final length = raw.length;
    if (storageKind(kind) == ColumnKind.ints) {
      final out = Int32List(length);
      for (var i = 0; i < length; i++) {
        if (nulls != null && nulls[i]) continue;
        out[i] = fast(raw[i] * scale + shift);
      }
      return retag(kind, IntSeries(name, IntTensor.wrap(out), nulls: nulls));
    }
    final out = Int64List(length);
    for (var i = 0; i < length; i++) {
      if (nulls != null && nulls[i]) continue;
      out[i] = fast(raw[i] * scale + shift) - unshift;
    }
    return retag(kind, LongSeries(name, LongTensor.wrap(out), nulls: nulls));
  }

  @override
  bool operator ==(Object other) =>
      other is TimeMap &&
      other.source == source &&
      other.key == key &&
      other.zone == zone &&
      other.kind == kind;

  @override
  int get hashCode => Object.hash(TimeMap, source, key, zone, kind);

  @override
  String toString() => '$source.$part';
}

/// An aggregation over a column or expression, such as `salary.sum()`,
/// with a typed [column] for reading its result from a grouped frame.
///
/// Build one from an expression's methods (`count`, `sum`, `mean`, `min`,
/// `max`, `first`, `last`, `variance`, `standardDeviation`), from your own
/// [Monoid] or [Derived] aggregation with [AggregationOver.over], or count
/// rows with [Agg.count]. Use it with [DataFrame.compute],
/// [DataFrame.track], [GroupBy.agg] and [GroupBy.live].
///
/// Aggs combine into typed formulas with arithmetic, [map] and [zip]. A
/// formula keeps no state of its own: each agg inside it is computed, or
/// tracked, once and shared, and the formula runs when the result is read.
///
/// ```dart
/// final margin = (revenue.sum() - cost.sum()) / revenue.sum();
/// frame.compute(margin);
/// frame.groupBy([region]).live([margin.named('margin')]);
/// ```
///
/// Built-in results are named `source_op` (for example `age_mean`) unless
/// `as` is given. Missing values are skipped, and every group is folded in
/// row order, so monoids that care about order are well defined.
final class Agg<T> implements Trackable {
  // the aggregations this result is computed from
  /// Meant for use inside Vectored; it may change between versions.
  final List<AggPart> parts;

  // turns the parts' results into this result; null for a single part
  final T Function(List<Object?> results)? _formula;

  /// Meant for use inside Vectored; it may change between versions.
  final Column<T>? resultColumn;

  /// Meant for use inside Vectored; it may change between versions.
  Agg.internal(this.parts, this._formula, this.resultColumn);

  /// Meant for use inside Vectored; it may change between versions.
  Agg.single(AggPart part, Column<T> column)
      : this.internal([part], null, column);

  /// The number of rows; in a group, the rows in each group.
  static Agg<int> count({String as = 'count'}) => Agg.single(
      const AggPart(null, Monoids.count, Kernel.count), Column.ints(as));

  /// The result column; use it to read a grouped frame.
  ///
  /// Throws for an agg made by [AggregationOver.over], [map] or [zip]
  /// without an `into` column.
  Column<T> get column =>
      resultColumn ??
      (throw StateError('This agg has no result column; give one with into:'));

  /// The same agg with its result column called [name].
  Agg<T> named(String name) {
    final column = this.column;
    return Agg.internal(this.parts, _formula,
        Column<T>.internal(name, column.kind, column.isNullable));
  }

  /// A formula turning this result into another, kept as current as this
  /// one.
  ///
  /// ```dart
  /// final spread = price.variance().map((v) => v == null ? null : sqrt(v));
  /// ```
  Agg<R> map<R>(R Function(T value) formula, {Column<R>? into}) =>
      Agg.internal(this.parts, (results) => formula(finish(results)), into);

  /// A formula over this result and [other]'s.
  ///
  /// ```dart
  /// final share = sales.sum().zip(Agg.count(), (total, rows) => total / rows);
  /// ```
  Agg<R> zip<U, R>(Agg<U> other, R Function(T a, U b) formula,
      {Column<R>? into}) {
    final split = this.parts.length;
    return Agg.internal(
      [...this.parts, ...other.parts],
      (results) => formula(finish(results.sublist(0, split)),
          other.finish(results.sublist(split))),
      into,
    );
  }

  /// This result from its parts' [results], in the order of [parts].
  ///
  /// Meant for use inside Vectored; it may change between versions.
  T finish(List<Object?> results) {
    final formula = _formula;
    return formula == null ? results[0] as T : formula(results);
  }

  /// One result per group, given each part's per-group [results].
  ///
  /// Meant for use inside Vectored; it may change between versions.
  List<Object?> perGroup(Map<AggPart, List<Object?>> results, int groups) {
    if (_formula == null) return results[this.parts.single]!;
    final columns = [for (final part in this.parts) results[part]!];
    return [
      for (var group = 0; group < groups; group++)
        finish([for (final column in columns) column[group]]),
    ];
  }

  /// Meant for use inside Vectored; it may change between versions.
  String get label => resultColumn?.name ?? 'agg';

  @override
  String toString() => 'Agg($label)';
}
