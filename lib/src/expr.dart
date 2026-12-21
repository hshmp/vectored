part of 'data_frame.dart';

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
  ColumnKind get _kind;

  /// Whether a row can lack a value.
  bool get _nullable;

  /// The columns this expression reads.
  Iterable<Column<Object?>> get _columns;

  /// Throws when [schema] lacks a column this expression reads.
  void _validate(Schema schema) {
    for (final column in _columns) {
      schema._indexOf(column);
    }
  }

  /// The values for every stored row of [chunk], deleted rows included.
  Series<Object?> _series(_FrameSegment chunk);

  /// The value for one stored row of [chunk].
  Object? _valueAt(_FrameSegment chunk, int row);

  bool _uses(String column) => _columns.any((c) => c.name == column);

  /// A typed handle for this expression's values once stored, such as a
  /// group key in a grouped frame; a column is its own handle.
  ///
  /// ```dart
  /// final byDay = frame.groupBy([at.date]).agg([Agg.count()]);
  /// byDay.get(at.date.column, 0); // the first day
  /// ```
  Column<T> get column => Column<T>._(name, _kind, _nullable);

  /// Sorts by this, smallest first, nulls last.
  SortKey get asc => SortKey._(this, false, false);

  /// Sorts by this, largest first, nulls last.
  SortKey get desc => SortKey._(this, true, false);
}

enum _Op {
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

  const _Op(this.symbol);

  bool get isUnary =>
      this == _Op.negate || this == _Op.abs || this == _Op.toDouble;
}

/// Arithmetic over one or two operands; [right] is an [Expr], a number, or
/// `null` for a unary operation.
final class _Arithmetic<T> extends Expr<T> {
  final _Op op;
  final Expr<Object?> left;
  final Object? right;

  // whole-number arithmetic stored as longs; decimals otherwise
  final bool _whole;

  _Arithmetic(this.op, this.left, [this.right])
      : _whole = _isWhole(op, left, right);

  static bool _isWhole(_Op op, Expr<Object?> left, Object? right) {
    if (op == _Op.divide || op == _Op.toDouble) return false;
    if (!_wholeKind(left._kind)) return false;
    return switch (right) {
      null => true,
      final Expr<Object?> expr => _wholeKind(expr._kind),
      final num number => number is int,
      _ => false,
    };
  }

  static bool _wholeKind(ColumnKind kind) =>
      kind == ColumnKind.ints || kind == ColumnKind.longs;

  @override
  String get name => left.name;

  @override
  ColumnKind get _kind => _whole ? ColumnKind.longs : ColumnKind.doubles;

  @override
  bool get _nullable =>
      left._nullable ||
      (right is Expr<Object?> && (right as Expr<Object?>)._nullable) ||
      (_whole && (op == _Op.floorDivide || op == _Op.modulo));

  @override
  Iterable<Column<Object?>> get _columns => [
        ...left._columns,
        if (right case final Expr<Object?> expr) ...expr._columns,
      ];

  @override
  Object? _valueAt(_FrameSegment chunk, int row) {
    final a = left._valueAt(chunk, row);
    if (a == null) return null;
    final operand = right;
    final b = operand is Expr<Object?> ? operand._valueAt(chunk, row) : operand;
    if (b == null && !op.isUnary) return null;
    return _whole
        ? _applyWhole(a as int, b as int?)
        : _applyDecimal((a as num).toDouble(), (b as num?)?.toDouble());
  }

  int? _applyWhole(int a, int? b) => switch (op) {
        _Op.add => a + b!,
        _Op.subtract => a - b!,
        _Op.multiply => a * b!,
        _Op.floorDivide => b == 0 ? null : a ~/ b!,
        _Op.modulo => b == 0 ? null : a % b!,
        _Op.power => _wholePower(a, b!),
        _Op.negate => -a,
        _Op.abs => a.abs(),
        _Op.divide || _Op.toDouble => throw StateError('Not whole arithmetic'),
      };

  double _applyDecimal(double a, double? b) => switch (op) {
        _Op.add => a + b!,
        _Op.subtract => a - b!,
        _Op.multiply => a * b!,
        _Op.divide => a / b!,
        _Op.floorDivide => (a / b!).floorToDouble(),
        _Op.modulo => a % b!,
        _Op.power => math.pow(a, b!).toDouble(),
        _Op.negate => -a,
        _Op.abs => a.abs(),
        _Op.toDouble => a,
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
  Series<Object?> _series(_FrameSegment chunk) {
    final a = left._series(chunk);
    final operand = right;
    final b = operand is Expr<Object?> ? operand._series(chunk) : null;
    var nulls = a.nulls;
    if (b?.nulls case final more?) nulls = nulls == null ? more : nulls | more;
    return _zeroMissing(_whole
        ? _wholeSeries(a, b, operand, nulls)
        : _decimalSeries(a, b, operand, nulls));
  }

  Series<Object?> _wholeSeries(
      Series<Object?> a, Series<Object?>? b, Object? operand, Bitset? nulls) {
    final x = _wholeValues(a);
    final length = x.length;
    final out = Int64List(length);
    if (op.isUnary) {
      for (var i = 0; i < length; i++) {
        out[i] = _applyWhole(x[i], null)!;
      }
    } else if (b == null) {
      final y = operand as int;
      switch (op) {
        case _Op.add:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] + y;
          }
        case _Op.subtract:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] - y;
          }
        case _Op.multiply:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] * y;
          }
        case _Op.floorDivide || _Op.modulo when y == 0:
          nulls = Bitset.filled(length, true);
        default:
          for (var i = 0; i < length; i++) {
            out[i] = _applyWhole(x[i], y)!;
          }
      }
    } else {
      final y = _wholeValues(b);
      switch (op) {
        case _Op.add:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] + y[i];
          }
        case _Op.subtract:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] - y[i];
          }
        case _Op.multiply:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] * y[i];
          }
        case _Op.floorDivide || _Op.modulo:
          Bitset? zeros;
          for (var i = 0; i < length; i++) {
            final divisor = y[i];
            if (divisor == 0) {
              (zeros ??= Bitset(length)).set(i);
              continue;
            }
            out[i] = op == _Op.floorDivide ? x[i] ~/ divisor : x[i] % divisor;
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
    final x = _decimalValues(a);
    final length = x.length;
    final out = Float64List(length);
    if (op.isUnary) {
      for (var i = 0; i < length; i++) {
        out[i] = _applyDecimal(x[i], null);
      }
    } else if (b == null) {
      final y = (operand as num).toDouble();
      switch (op) {
        case _Op.add:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] + y;
          }
        case _Op.subtract:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] - y;
          }
        case _Op.multiply:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] * y;
          }
        case _Op.divide:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] / y;
          }
        default:
          for (var i = 0; i < length; i++) {
            out[i] = _applyDecimal(x[i], y);
          }
      }
    } else {
      final y = _decimalValues(b);
      switch (op) {
        case _Op.add:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] + y[i];
          }
        case _Op.subtract:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] - y[i];
          }
        case _Op.multiply:
          for (var i = 0; i < length; i++) {
            out[i] = x[i] * y[i];
          }
        case _Op.divide:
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
      other is _Arithmetic &&
      other.op == op &&
      other.left == left &&
      other.right == right;

  @override
  int get hashCode => Object.hash(op, left, right);

  @override
  String toString() => op.isUnary
      ? '${op.symbol}($left)'
      : op == _Op.power
          ? '$left.pow($right)'
          : '($left ${op.symbol} $right)';
}

/// A whole-number series' stored values, without copying.
List<int> _wholeValues(Series<Object?> series) => switch (series) {
      IntSeries(:final tensor) => Int32List.sublistView(
          tensor.buffer, tensor.offset, tensor.offset + tensor.length),
      LongSeries(:final tensor) => Int64List.sublistView(
          tensor.buffer, tensor.offset, tensor.offset + tensor.length),
      _ => throw StateError('Not a whole-number series'),
    };

/// A numeric series' stored values as decimals; whole numbers are
/// converted.
List<double> _decimalValues(Series<Object?> series) => switch (series) {
      FloatSeries(:final tensor) => Float32List.sublistView(
          tensor.buffer, tensor.offset, tensor.offset + tensor.length),
      DoubleSeries(:final tensor) => Float64List.sublistView(
          tensor.buffer, tensor.offset, tensor.offset + tensor.length),
      IntSeries() || LongSeries() => Float64List.fromList([
          for (final value in _wholeValues(series)) value.toDouble(),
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
Series<Object?> _seriesOf(String name, ColumnKind kind, List<Object?> values) {
  final builder = _ColumnBuilder.of(
      Column<Object?>._(name, _computedKind(kind), true), values.length);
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
  ColumnKind get _kind => _computedKind(source._kind);

  @override
  bool get _nullable => false;

  @override
  Iterable<Column<Object?>> get _columns => source._columns;

  @override
  Object? _valueAt(_FrameSegment chunk, int row) =>
      _computedValue(source._kind, source._valueAt(chunk, row) ?? fallback);

  @override
  Series<Object?> _series(_FrameSegment chunk) {
    final series = source._series(chunk);
    final nulls = series.nulls;
    switch (_kind) {
      case ColumnKind.longs:
        final out = Int64List.fromList(_wholeValues(series));
        if (nulls != null) {
          for (final row in nulls.toIndices()) {
            out[row] = fallback as int;
          }
        }
        return LongSeries(name, LongTensor.wrap(out));
      case ColumnKind.doubles:
        final out = Float64List.fromList(_decimalValues(series));
        if (nulls != null) {
          final value = (fallback as num).toDouble();
          for (final row in nulls.toIndices()) {
            out[row] = value;
          }
        }
        return DoubleSeries(name, DoubleTensor.wrap(out));
      default:
        if (nulls == null) return series;
        return _seriesOf(name, _kind, [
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
  ColumnKind get _kind {
    final other = otherwise;
    final otherKind = other is Expr<Object?> ? other._kind : null;
    final decimal = !_isWhole(source._kind) ||
        (otherKind != null ? !_isWhole(otherKind) : other is! int);
    return source._kind.isNumeric
        ? (decimal ? ColumnKind.doubles : ColumnKind.longs)
        : source._kind;
  }

  @override
  bool get _nullable =>
      source._nullable ||
      (otherwise is Expr<Object?> && (otherwise as Expr<Object?>)._nullable);

  @override
  Iterable<Column<Object?>> get _columns => [
        ...source._columns,
        ...keep._columns,
        if (otherwise case final Expr<Object?> other) ...other._columns,
      ];

  @override
  void _validate(Schema schema) {
    super._validate(schema);
    keep._validate(schema);
  }

  @override
  Object? _valueAt(_FrameSegment chunk, int row) {
    final other = otherwise;
    final value = keep._evaluate(chunk)[row]
        ? source._valueAt(chunk, row)
        : (other is Expr<Object?> ? other._valueAt(chunk, row) : other);
    return _computedValue(_kind, value);
  }

  @override
  Series<Object?> _series(_FrameSegment chunk) {
    final selected = keep._evaluate(chunk);
    final a = source._series(chunk);
    final other = otherwise;
    final b = other is Expr<Object?> ? other._series(chunk) : null;
    final length = a.length;
    // a row is missing when the value it takes is missing
    Bitset? nulls;
    if (a.nulls case final aNulls?) nulls = aNulls & selected;
    if (b?.nulls case final bNulls?) {
      final fromB = bNulls.copy().andNot(selected);
      nulls = nulls == null ? fromB : nulls.or(fromB);
    }
    if (nulls != null && !nulls.any) nulls = null;
    switch (_kind) {
      case ColumnKind.longs:
        final x = _wholeValues(a);
        final y = b == null ? null : _wholeValues(b);
        final fill = b == null ? other as int : 0;
        final out = Int64List(length);
        for (var i = 0; i < length; i++) {
          out[i] = selected[i] ? x[i] : (y == null ? fill : y[i]);
        }
        return _zeroMissing(
            LongSeries(name, LongTensor.wrap(out), nulls: nulls));
      case ColumnKind.doubles:
        final x = _decimalValues(a);
        final y = b == null ? null : _decimalValues(b);
        final fill = b == null ? (other as num).toDouble() : 0.0;
        final out = Float64List(length);
        for (var i = 0; i < length; i++) {
          out[i] = selected[i] ? x[i] : (y == null ? fill : y[i]);
        }
        return _zeroMissing(
            DoubleSeries(name, DoubleTensor.wrap(out), nulls: nulls));
      default:
        return _seriesOf(name, _kind, [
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
      other is int || other is Expr<Object?> && _isWhole(other._kind),
    ColumnKind.floats ||
    ColumnKind.doubles =>
      other is num || other is Expr<Object?> && other._kind.isNumeric,
    ColumnKind.strings =>
      other is String || other is Expr<Object?> && other._kind == kind,
    ColumnKind.bools =>
      other is bool || other is Expr<Object?> && other._kind == kind,
    ColumnKind.bytes =>
      other is Uint8List || other is Expr<Object?> && other._kind == kind,
    ColumnKind.dateTimes =>
      other is DateTime || other is Expr<Object?> && other._kind == kind,
    ColumnKind.dates => other is DateTime && DateSeries.isDate(other) ||
        other is Expr<Object?> && other._kind == kind,
    ColumnKind.durations =>
      other is Duration || other is Expr<Object?> && other._kind == kind,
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
    _fillFor(_kind, otherwise, 'otherwise');
    if (otherwise is Expr<Object?> && otherwise._nullable && null is! T) {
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
      _Coalesce<T>(this, _fillFor(_kind, fallback, 'fallback'));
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
      _Arithmetic(_Op.add, this, _wholeOperand(other));

  /// This minus [other], a whole number or whole-number expression.
  Expr<int?> operator -(Object other) =>
      _Arithmetic(_Op.subtract, this, _wholeOperand(other));

  /// This times [other], a whole number or whole-number expression.
  Expr<int?> operator *(Object other) =>
      _Arithmetic(_Op.multiply, this, _wholeOperand(other));

  /// This divided by [other], any number or numeric expression, as a
  /// decimal.
  Expr<double?> operator /(Object other) =>
      _Arithmetic(_Op.divide, this, _numberOperand(other));

  /// Whole-number division; missing where [other] is zero.
  Expr<int?> operator ~/(Object other) =>
      _Arithmetic(_Op.floorDivide, this, _wholeOperand(other));

  /// The remainder of whole-number division; missing where [other] is
  /// zero.
  Expr<int?> operator %(Object other) =>
      _Arithmetic(_Op.modulo, this, _wholeOperand(other));

  /// The negated value.
  Expr<int?> operator -() => _Arithmetic(_Op.negate, this);

  /// The absolute value.
  Expr<int?> abs() => _Arithmetic(_Op.abs, this);

  /// This raised to the whole, non-negative [exponent].
  Expr<int?> pow(int exponent) {
    RangeError.checkNotNegative(exponent, 'exponent');
    return _Arithmetic(_Op.power, this, exponent);
  }

  /// The same values as decimals.
  Expr<double?> toDouble() => _Arithmetic(_Op.toDouble, this);

  /// The sum of the values, exact in 64-bit whole numbers.
  Agg<int> sum({String? as}) => Agg._single(
      _AggPart(this, Monoids.wholeSum, _Kernel.sum),
      Column<int>._(as ?? '${name}_sum', ColumnKind.longs, false));
}

/// Arithmetic and totals for decimal expressions, such as [Column.floats]
/// and [Column.doubles] columns.
///
/// Results are full-precision decimals.
extension DecimalExpressions on Expr<double?> {
  /// This plus [other], any number or numeric expression.
  Expr<double?> operator +(Object other) =>
      _Arithmetic(_Op.add, this, _numberOperand(other));

  /// This minus [other], any number or numeric expression.
  Expr<double?> operator -(Object other) =>
      _Arithmetic(_Op.subtract, this, _numberOperand(other));

  /// This times [other], any number or numeric expression.
  Expr<double?> operator *(Object other) =>
      _Arithmetic(_Op.multiply, this, _numberOperand(other));

  /// This divided by [other], any number or numeric expression.
  Expr<double?> operator /(Object other) =>
      _Arithmetic(_Op.divide, this, _numberOperand(other));

  /// The negated value.
  Expr<double?> operator -() => _Arithmetic(_Op.negate, this);

  /// The absolute value.
  Expr<double?> abs() => _Arithmetic(_Op.abs, this);

  /// This raised to [exponent], any number or numeric expression.
  Expr<double?> pow(Object exponent) =>
      _Arithmetic(_Op.power, this, _numberOperand(exponent));

  /// The sum of the values.
  Agg<double> sum({String? as}) => Agg._single(
      _AggPart(this, Monoids.decimalSum, _Kernel.sum),
      Column<double>._(as ?? '${name}_sum', ColumnKind.doubles, false));
}

/// Statistics for any numeric expression.
extension NumberAggregations on Expr<num?> {
  /// The average value, or `null` when there are none.
  Agg<double?> mean({String? as}) => Agg._single(
      _AggPart.over(this, Derived.mean, _Kernel.mean),
      Column.doubles(as ?? '${name}_mean').nullable);

  /// The sample variance, or `null` with fewer than two values.
  Agg<double?> variance({String? as}) => Agg._single(
      _AggPart.over(this, Derived.variance, null),
      Column.doubles(as ?? '${name}_variance').nullable);

  /// The sample standard deviation, or `null` with fewer than two values.
  Agg<double?> standardDeviation({String? as}) => Agg._single(
      _AggPart.over(this, Derived.standardDeviation, null),
      Column.doubles(as ?? '${name}_sd').nullable);

  /// The middle value, or the mean of the two middle values when there is
  /// an even number of them; `null` when there are none. NaN sorts after
  /// every other number.
  ///
  /// Found without sorting each time it is asked. Tracked with
  /// [DataFrame.track], it is kept in two heaps instead: every add, delete
  /// and edit costs about `log n`, and reading it costs nothing.
  Agg<double?> median({String? as}) => Agg._single(
      _AggPart(this, _median, null),
      Column.doubles(as ?? '${name}_median').nullable);
}

/// Aggregations for expressions of any type.
extension Aggregations<T> on Expr<T> {
  /// How many rows hold a value.
  Agg<int> count({String? as}) => Agg._single(
      _AggPart(this, Monoids.count, null), Column.ints(as ?? '${name}_count'));

  /// The first value, in row order, or `null` when there are none.
  Agg<T?> first({String? as}) => Agg._single(
      _AggPart(this, Monoids.first<Object>(), _Kernel.first),
      _resultLike(this, as ?? '${name}_first'));

  /// The last value, in row order, or `null` when there are none.
  Agg<T?> last({String? as}) => Agg._single(
      _AggPart(this, Monoids.last<Object>(), _Kernel.last),
      _resultLike(this, as ?? '${name}_last'));
}

/// Aggregations for expressions whose values can be ordered.
extension OrderedAggregations<T extends Comparable<Object>?> on Expr<T> {
  /// The smallest value, or `null` when there are none.
  Agg<T?> min({String? as}) => _extreme(_Kernel.min, as ?? '${name}_min');

  /// The largest value, or `null` when there are none.
  Agg<T?> max({String? as}) => _extreme(_Kernel.max, as ?? '${name}_max');

  Agg<T?> _extreme(_Kernel kernel, String name) {
    final monoid = kernel == _Kernel.min
        ? Monoids.min<Comparable<Object>>()
        : Monoids.max<Comparable<Object>>();
    final into = _resultLike(this, name);
    if (!_kind.isTemporal) {
      return Agg._single(_AggPart(this, monoid, kernel), into);
    }
    // dates and times compare as their stored ints, on the typed paths
    final kind = _kind;
    return Agg._([_AggPart(_Raw<int?>(this), monoid, kernel)], (results) {
      final raw = results[0];
      return raw == null ? null : _decodeTime(kind, raw as int) as T?;
    }, into);
  }
}

/// A result column storing values like [source].
Column<T?> _resultLike<T>(Expr<T> source, String name) =>
    Column<T?>._(name, source._kind, source._nullable);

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
      Agg._([_AggPart.over(source, this, null)], null, into);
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
  final into = Column<int?>._(
      '${left._label} $symbol ${_labelOf(right)}', ColumnKind.longs, true);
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
      Column.doubles('${left._label} $symbol ${_labelOf(right)}').nullable;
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
    operand is Agg<Object?> ? operand._label : '$operand';
