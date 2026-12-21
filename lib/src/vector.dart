// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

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
///
/// The numbers are doubles held two to a lane and worked on a lane at a
/// time with the processor's SIMD instructions.
final class Vector {
  // the numbers two to a lane, the last lane padded with a zero when the
  // count is odd; [_values] views the same memory one number at a time
  final Float64x2List _lanes;
  final int _dimensions;

  // made on first use: creating a view costs more than a short sum
  late final Float64List _values = _lanes.buffer.asFloat64List(0, _dimensions);

  Vector._(this._lanes, this._dimensions);

  /// A vector of [values].
  factory Vector(Iterable<num> values) {
    final list = values is List<num> ? values : values.toList();
    final out = Vector.zero(list.length);
    for (var i = 0; i < list.length; i++) {
      out._values[i] = list[i].toDouble();
    }
    return out;
  }

  /// A vector of [dimensions] zeros.
  Vector.zero(int dimensions)
      : this._(Float64x2List((dimensions + 1) >> 1), dimensions);

  /// A vector of [dimensions] copies of [value].
  factory Vector.filled(int dimensions, num value) => Vector.zero(dimensions)
    .._values.fillRange(0, dimensions, value.toDouble());

  /// How many numbers the vector holds.
  int get dimensions => _dimensions;

  /// The number at [index].
  double operator [](int index) => _values[index];

  /// This vector plus [other], number by number.
  Vector operator +(Vector other) {
    _sameDimensions(other);
    final a = _lanes, b = other._lanes;
    final out = Float64x2List(a.length);
    for (var i = 0; i < a.length; i++) {
      out[i] = a[i] + b[i];
    }
    return Vector._(out, dimensions);
  }

  /// This vector minus [other], number by number.
  Vector operator -(Vector other) {
    _sameDimensions(other);
    final a = _lanes, b = other._lanes;
    final out = Float64x2List(a.length);
    for (var i = 0; i < a.length; i++) {
      out[i] = a[i] - b[i];
    }
    return Vector._(out, dimensions);
  }

  /// This vector pointing the other way.
  Vector operator -() {
    final a = _lanes;
    final out = Float64x2List(a.length);
    for (var i = 0; i < a.length; i++) {
      out[i] = -a[i];
    }
    return Vector._(out, dimensions);
  }

  /// This vector scaled by [factor].
  Vector operator *(num factor) {
    final scale = factor.toDouble();
    final f = Float64x2.splat(scale);
    final a = _lanes;
    final out = Float64x2List(a.length);
    for (var i = 0; i < a.length; i++) {
      out[i] = a[i] * f;
    }
    // zero padding stays zero unless scaled by infinity or NaN
    return scale.isFinite ? Vector._(out, dimensions) : _padded(out);
  }

  /// This vector divided by [divisor].
  Vector operator /(num divisor) {
    final by = divisor.toDouble();
    final d = Float64x2.splat(by);
    final a = _lanes;
    final out = Float64x2List(a.length);
    for (var i = 0; i < a.length; i++) {
      out[i] = a[i] / d;
    }
    // zero padding stays zero unless divided by zero or NaN
    return by != 0 && !by.isNaN ? Vector._(out, dimensions) : _padded(out);
  }

  /// The dot product: the sum of the numbers multiplied pairwise.
  double dot(Vector other) {
    _sameDimensions(other);
    final a = _lanes, b = other._lanes;
    // two accumulators, so the processor overlaps the additions
    var even = Float64x2.zero();
    var odd = Float64x2.zero();
    var i = 0;
    for (; i + 1 < a.length; i += 2) {
      even += a[i] * b[i];
      odd += a[i + 1] * b[i + 1];
    }
    if (i < a.length) even += a[i] * b[i];
    final both = even + odd;
    return both.x + both.y;
  }

  // the padding lane back to zero, which scaling by infinity or dividing
  // by zero would have spoiled
  Vector _padded(Float64x2List lanes) {
    final n = dimensions;
    if (n.isOdd) lanes[lanes.length - 1] = lanes[lanes.length - 1].withY(0);
    return Vector._(lanes, n);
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
