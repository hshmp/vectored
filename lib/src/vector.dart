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
/// a.magnitude;  // the length of the arrow, √14
/// ```
///
/// Vectors never change: every operation gives a new one. Combining two
/// vectors of different lengths throws. Scale with the number on the
/// right, `a * 2`, as Dart's numbers cannot multiply a vector.
final class Vector {
  final Float64List _values;

  Vector._(this._values);

  /// A vector of [values].
  Vector(Iterable<num> values)
      : _values = Float64List.fromList([for (final v in values) v.toDouble()]);

  /// A vector of [length] zeros.
  Vector.zero(int length) : _values = Float64List(length);

  /// A vector of [length] copies of [value].
  Vector.filled(int length, num value)
      : _values = Float64List(length)..fillRange(0, length, value.toDouble());

  /// How many numbers the vector holds.
  int get length => _values.length;

  /// The number at [index].
  double operator [](int index) => _values[index];

  /// This vector plus [other], number by number.
  Vector operator +(Vector other) {
    _sameLength(other);
    final out = Float64List(length);
    for (var i = 0; i < out.length; i++) {
      out[i] = _values[i] + other._values[i];
    }
    return Vector._(out);
  }

  /// This vector minus [other], number by number.
  Vector operator -(Vector other) {
    _sameLength(other);
    final out = Float64List(length);
    for (var i = 0; i < out.length; i++) {
      out[i] = _values[i] - other._values[i];
    }
    return Vector._(out);
  }

  /// This vector pointing the other way.
  Vector operator -() {
    final out = Float64List(length);
    for (var i = 0; i < out.length; i++) {
      out[i] = -_values[i];
    }
    return Vector._(out);
  }

  /// This vector scaled by [factor].
  Vector operator *(num factor) {
    final f = factor.toDouble();
    final out = Float64List(length);
    for (var i = 0; i < out.length; i++) {
      out[i] = _values[i] * f;
    }
    return Vector._(out);
  }

  /// This vector divided by [divisor].
  Vector operator /(num divisor) {
    final d = divisor.toDouble();
    final out = Float64List(length);
    for (var i = 0; i < out.length; i++) {
      out[i] = _values[i] / d;
    }
    return Vector._(out);
  }

  /// The dot product: the sum of the numbers multiplied pairwise.
  double dot(Vector other) {
    _sameLength(other);
    var total = 0.0;
    for (var i = 0; i < _values.length; i++) {
      total += _values[i] * other._values[i];
    }
    return total;
  }

  /// The length of the arrow the vector draws: the square root of its dot
  /// product with itself.
  double get magnitude => math.sqrt(dot(this));

  /// The same direction with a magnitude of 1; throws for a zero vector.
  Vector get unit {
    final size = magnitude;
    if (size == 0) throw StateError('A zero vector has no direction');
    return this / size;
  }

  /// How far the tip of [other] is from the tip of this vector.
  double distanceTo(Vector other) => (this - other).magnitude;

  /// The numbers, as a new list.
  List<double> toList() => List<double>.of(_values);

  void _sameLength(Vector other) {
    if (other.length != length) {
      throw ArgumentError.value(other, 'other',
          'Has ${other.length} numbers where this vector has $length');
    }
  }

  @override
  bool operator ==(Object other) {
    if (other is! Vector || other.length != length) return false;
    for (var i = 0; i < length; i++) {
      if (_values[i] != other._values[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_values);

  @override
  String toString() => 'Vector(${_values.toList()})';
}
