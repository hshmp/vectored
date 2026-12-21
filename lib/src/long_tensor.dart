// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'simd_ops.dart';

/// contiguous int64 vector; unrolled scalar loops
///
/// Holds any Dart [int], such as millisecond timestamps or large ids, in a
/// packed array. Dart has no 64-bit integer SIMD, so kernels process one
/// value at a time with four-way unrolling.
class LongTensor {
  final Int64List _data;
  final int _offset;
  final int _length;

  LongTensor._(this._data, this._offset, this._length);

  /// Creates a vector of [length] zeros.
  factory LongTensor.vector(int length) =>
      LongTensor._(Int64List(length), 0, length);

  /// Creates a vector holding [values].
  /// Uses [data] directly as the backing store, without copying.
  factory LongTensor.wrap(Int64List data) => LongTensor._(data, 0, data.length);

  factory LongTensor.fromList(List<int> values) =>
      LongTensor._(Int64List.fromList(values), 0, values.length);

  int get length => _length;
  int get offset => _offset;
  Int64List get buffer => _data;

  @pragma('vm:prefer-inline')
  int operator [](int i) => _data[_offset + i];

  @pragma('vm:prefer-inline')
  void operator []=(int i, int value) => _data[_offset + i] = value;

  /// Returns a zero-copy view over the window from [start] to [end].
  LongTensor slice(int start, [int? end]) {
    final actualEnd = end ?? _length;
    RangeError.checkValidRange(start, actualEnd, _length);
    return LongTensor._(_data, _offset + start, actualEnd - start);
  }

  /// Adds [other] into this tensor in-place and returns it.
  LongTensor add_(LongTensor other) {
    _requireSameLength(other);
    SimdOps.addLongOffset(
        _data, _offset, other._data, other._offset, _data, _offset, _length);
    return this;
  }

  /// Subtracts [other] from this tensor in-place and returns it.
  LongTensor sub_(LongTensor other) {
    _requireSameLength(other);
    SimdOps.subLongOffset(
        _data, _offset, other._data, other._offset, _data, _offset, _length);
    return this;
  }

  /// Returns the element-wise sum of this tensor and [other].
  LongTensor operator +(LongTensor other) {
    _requireSameLength(other);
    final out = LongTensor.vector(_length);
    SimdOps.addLongOffset(
        _data, _offset, other._data, other._offset, out._data, 0, _length);
    return out;
  }

  /// Returns the element-wise difference of this tensor and [other].
  LongTensor operator -(LongTensor other) {
    _requireSameLength(other);
    final out = LongTensor.vector(_length);
    SimdOps.subLongOffset(
        _data, _offset, other._data, other._offset, out._data, 0, _length);
    return out;
  }

  /// Returns the element-wise product of this tensor and [other].
  LongTensor operator *(LongTensor other) {
    _requireSameLength(other);
    final out = LongTensor.vector(_length);
    SimdOps.mulLongOffset(
        _data, _offset, other._data, other._offset, out._data, 0, _length);
    return out;
  }

  /// Returns the sum of all values.
  int sum() => SimdOps.sumLongOffset(_data, _offset, _length);

  /// Returns the arithmetic mean of all values.
  double mean() => _length == 0 ? 0.0 : sum() / _length;

  /// Returns the smallest and largest values.
  (int min, int max) get bounds {
    if (_length == 0) return (0, 0);
    var low = _data[_offset];
    var high = low;
    for (var i = 1; i < _length; i++) {
      final value = _data[_offset + i];
      if (value < low) low = value;
      if (value > high) high = value;
    }
    return (low, high);
  }

  void _requireSameLength(LongTensor other) {
    if (_length != other._length) {
      throw ArgumentError.value(other._length, 'other', 'Size mismatch');
    }
  }
}
