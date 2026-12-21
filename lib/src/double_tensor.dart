// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'simd_ops.dart';

/// contiguous float64 vector; float64x2 simd
///
/// Full double precision at half the SIMD width of [FloatTensor]. Use it
/// when values must stay exactly as written, such as money or measurements.
class DoubleTensor {
  final Float64List _data;
  final int _offset;
  final int _length;

  DoubleTensor._(this._data, this._offset, this._length);

  /// Creates a vector of [length] zeros.
  factory DoubleTensor.vector(int length) =>
      DoubleTensor._(Float64List(length), 0, length);

  /// Creates a vector holding [values].
  /// Uses [data] directly as the backing store, without copying.
  factory DoubleTensor.wrap(Float64List data) =>
      DoubleTensor._(data, 0, data.length);

  factory DoubleTensor.fromList(List<double> values) =>
      DoubleTensor._(Float64List.fromList(values), 0, values.length);

  int get length => _length;
  int get offset => _offset;
  Float64List get buffer => _data;

  @pragma('vm:prefer-inline')
  double operator [](int i) => _data[_offset + i];

  @pragma('vm:prefer-inline')
  void operator []=(int i, double value) => _data[_offset + i] = value;

  /// Returns a zero-copy view over the window from [start] to [end].
  DoubleTensor slice(int start, [int? end]) {
    final actualEnd = end ?? _length;
    RangeError.checkValidRange(start, actualEnd, _length);
    return DoubleTensor._(_data, _offset + start, actualEnd - start);
  }

  /// Adds [other] into this tensor in-place and returns it.
  DoubleTensor add_(DoubleTensor other) {
    _requireSameLength(other);
    SimdOps.addDoubleOffset(
        _data, _offset, other._data, other._offset, _data, _offset, _length);
    return this;
  }

  /// Subtracts [other] from this tensor in-place and returns it.
  DoubleTensor sub_(DoubleTensor other) {
    _requireSameLength(other);
    SimdOps.subDoubleOffset(
        _data, _offset, other._data, other._offset, _data, _offset, _length);
    return this;
  }

  /// Scales this tensor in-place by [scalar] and returns it.
  DoubleTensor scale_(double scalar) {
    SimdOps.scaleDoubleOffset(_data, _offset, scalar, _data, _offset, _length);
    return this;
  }

  /// Returns the element-wise sum of this tensor and [other].
  DoubleTensor operator +(DoubleTensor other) {
    _requireSameLength(other);
    final out = DoubleTensor.vector(_length);
    SimdOps.addDoubleOffset(
        _data, _offset, other._data, other._offset, out._data, 0, _length);
    return out;
  }

  /// Returns the element-wise difference of this tensor and [other].
  DoubleTensor operator -(DoubleTensor other) {
    _requireSameLength(other);
    final out = DoubleTensor.vector(_length);
    SimdOps.subDoubleOffset(
        _data, _offset, other._data, other._offset, out._data, 0, _length);
    return out;
  }

  /// Returns the element-wise product with a [double] or [DoubleTensor].
  DoubleTensor operator *(Object other) {
    final out = DoubleTensor.vector(_length);
    if (other is double) {
      SimdOps.scaleDoubleOffset(_data, _offset, other, out._data, 0, _length);
    } else if (other is DoubleTensor) {
      _requireSameLength(other);
      SimdOps.mulDoubleOffset(
          _data, _offset, other._data, other._offset, out._data, 0, _length);
    } else {
      throw ArgumentError('Unsupported operand: ${other.runtimeType}');
    }
    return out;
  }

  /// Returns the sum of all values.
  double sum() => SimdOps.sumDoubleOffset(_data, _offset, _length);

  /// Returns the arithmetic mean of all values.
  double mean() {
    if (_length == 0) throw StateError('Empty tensor');
    return sum() / _length;
  }

  /// Returns the smallest and largest values.
  (double min, double max) get bounds =>
      SimdOps.minMaxDoubleOffset(_data, _offset, _length);

  void _requireSameLength(DoubleTensor other) {
    if (_length != other._length) {
      throw ArgumentError.value(other._length, 'other', 'Size mismatch');
    }
  }
}
