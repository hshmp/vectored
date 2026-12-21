import 'dart:math' as math;
import 'dart:typed_data';

/// A list of numbers to do maths with: add and subtract vectors, scale
/// them by a number, and take dot products.
///
/// ```dart
/// final a = Vector([1, 2, 3]);
/// final b = Vector([4, 5, 6]);
/// a + b;        // Vector([5.0, 7.0, 9.0])
/// a * 2;        // Vector([2.0, 4.0, 6.0])
/// a.dot(b);     // 32.0
/// a.length;     // the length of the arrow, √14
/// ```
///
/// Vectors never change: every operation gives a new one. Combining two
/// vectors of different [dimensions] throws. Scale with the number on the
/// right, `a * 2`, as Dart's numbers cannot multiply a vector.
final class Vector {
  final Float64List _values;

  Vector._(this._values);

  /// A vector of [values].
  Vector(Iterable<num> values)
      : _values = Float64List.fromList([for (final v in values) v.toDouble()]);

  /// A vector of [dimensions] zeros.
  Vector.zero(int dimensions) : _values = Float64List(dimensions);

  /// A vector of [dimensions] copies of [value].
  Vector.filled(int dimensions, num value)
      : _values = Float64List(dimensions)
          ..fillRange(0, dimensions, value.toDouble());

  /// How many numbers the vector holds.
  int get dimensions => _values.length;

  /// The number at [index].
  double operator [](int index) => _values[index];

  /// This vector plus [other], number by number.
  Vector operator +(Vector other) {
    _sameDimensions(other);
    final out = Float64List(dimensions);
    for (var i = 0; i < out.length; i++) {
      out[i] = _values[i] + other._values[i];
    }
    return Vector._(out);
  }

  /// This vector minus [other], number by number.
  Vector operator -(Vector other) {
    _sameDimensions(other);
    final out = Float64List(dimensions);
    for (var i = 0; i < out.length; i++) {
      out[i] = _values[i] - other._values[i];
    }
    return Vector._(out);
  }

  /// This vector pointing the other way.
  Vector operator -() {
    final out = Float64List(dimensions);
    for (var i = 0; i < out.length; i++) {
      out[i] = -_values[i];
    }
    return Vector._(out);
  }

  /// This vector scaled by [factor].
  Vector operator *(num factor) {
    final f = factor.toDouble();
    final out = Float64List(dimensions);
    for (var i = 0; i < out.length; i++) {
      out[i] = _values[i] * f;
    }
    return Vector._(out);
  }

  /// This vector divided by [divisor].
  Vector operator /(num divisor) {
    final d = divisor.toDouble();
    final out = Float64List(dimensions);
    for (var i = 0; i < out.length; i++) {
      out[i] = _values[i] / d;
    }
    return Vector._(out);
  }

  /// The dot product: the sum of the numbers multiplied pairwise.
  double dot(Vector other) {
    _sameDimensions(other);
    var total = 0.0;
    for (var i = 0; i < _values.length; i++) {
      total += _values[i] * other._values[i];
    }
    return total;
  }

  /// The length of the arrow the vector draws: the square root of its dot
  /// product with itself.
  double get length => math.sqrt(squaredLength);

  /// The length multiplied by itself, with no square root taken: enough to
  /// compare lengths, as longer vectors have larger squared lengths.
  ///
  /// ```dart
  /// // which point is nearer, without two square roots
  /// (p - a).squaredLength < (p - b).squaredLength;
  /// ```
  double get squaredLength => dot(this);

  /// The same direction with a length of 1; throws for a zero vector.
  Vector get unit {
    final size = length;
    if (size == 0) throw StateError('A zero vector has no direction');
    return this / size;
  }

  /// How far the tip of [other] is from the tip of this vector.
  double distanceTo(Vector other) => (this - other).length;

  /// The projection of [other] onto this vector: the part of [other]
  /// pointing along this vector's line, as `a.proj(b)` is written in
  /// maths. Throws when this is a zero vector.
  ///
  /// ```dart
  /// Vector([1, 0]).proj(Vector([2, 3])); // Vector([2.0, 0.0])
  /// ```
  Vector proj(Vector other) {
    final size = squaredLength;
    if (size == 0) throw StateError('A zero vector has no line to project on');
    return this * (dot(other) / size);
  }

  /// The numbers, as a new list.
  List<double> toList() => List<double>.of(_values);

  void _sameDimensions(Vector other) {
    if (other.dimensions != dimensions) {
      throw ArgumentError.value(other, 'other',
          'Has ${other.dimensions} numbers where this vector has $dimensions');
    }
  }

  @override
  bool operator ==(Object other) {
    if (other is! Vector || other.dimensions != dimensions) return false;
    for (var i = 0; i < dimensions; i++) {
      if (_values[i] != other._values[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_values);

  @override
  String toString() => 'Vector(${_values.toList()})';
}
