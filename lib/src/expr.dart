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
    final series = _whole
        ? _wholeSeries(a, b, operand, nulls)
        : _decimalSeries(a, b, operand, nulls);
    // missing rows hold zero, like stored columns, so typed sums stay exact
    if (series.nulls case final missing?) {
      final List<num> values = switch (series) {
        LongSeries(:final tensor) => tensor.buffer,
        DoubleSeries(:final tensor) => tensor.buffer,
        _ => const [],
      };
      for (final row in missing.toIndices()) {
        values[row] = values is Int64List ? 0 : 0.0;
      }
    }
    return series;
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
      _AggPart(this, Monoids.sum, _Kernel.sum),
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
      _AggPart(this, Monoids.sum, _Kernel.sum),
      Column<double>._(as ?? '${name}_sum', ColumnKind.doubles, false));
}

/// Statistics for any numeric expression.
extension NumberAggregations on Expr<num?> {
  /// The average value, or `null` when there are none.
  Agg<double?> mean({String? as}) => Agg._single(
      _AggPart(this, Derived.mean, _Kernel.mean),
      Column.doubles(as ?? '${name}_mean').nullable);

  /// The sample variance, or `null` with fewer than two values.
  Agg<double?> variance({String? as}) => Agg._single(
      _AggPart(this, Derived.variance, null),
      Column.doubles(as ?? '${name}_variance').nullable);

  /// The sample standard deviation, or `null` with fewer than two values.
  Agg<double?> standardDeviation({String? as}) => Agg._single(
      _AggPart(this, Derived.standardDeviation, null),
      Column.doubles(as ?? '${name}_sd').nullable);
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
  Agg<T?> min({String? as}) => Agg._single(
      _AggPart(this, Monoids.min<Comparable<Object>>(), _Kernel.min),
      _resultLike(this, as ?? '${name}_min'));

  /// The largest value, or `null` when there are none.
  Agg<T?> max({String? as}) => Agg._single(
      _AggPart(this, Monoids.max<Comparable<Object>>(), _Kernel.max),
      _resultLike(this, as ?? '${name}_max'));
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
      Agg._([_AggPart(source, this, null)], null, into);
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
