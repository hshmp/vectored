// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

/// float32 simd and int32 arithmetic kernels
///
/// Full-buffer kernels delegate to the offset kernels, which process exactly
/// `len` elements starting at each offset.
final class SimdOps {
  // full-buffer float32 path

  static void addFloat(Float32List a, Float32List b, Float32List out) =>
      addFloatOffset(a, 0, b, 0, out, 0, a.length);

  static void subFloat(Float32List a, Float32List b, Float32List out) =>
      subFloatOffset(a, 0, b, 0, out, 0, a.length);

  static void mulFloat(Float32List a, Float32List b, Float32List out) =>
      mulFloatOffset(a, 0, b, 0, out, 0, a.length);

  static void scaleFloat(Float32List a, double scalar, Float32List out) =>
      scaleFloatOffset(a, 0, scalar, out, 0, a.length);

  static double sumFloat(Float32List a) => sumFloatOffset(a, 0, a.length);

  static (double min, double max) minMaxFloat(Float32List a) =>
      minMaxFloatOffset(a, 0, a.length);

  // float32 offset path; peeled simd

  static void addFloatOffset(
    Float32List a,
    int aOffset,
    Float32List b,
    int bOffset,
    Float32List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue(a, aOffset, b, bOffset, out, outOffset, len);

    // phase mismatch; scalar fallback
    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
    }

    final simdChunks = (len - prologue) >> 2;
    if (simdChunks > 0) {
      final aSimd = _float32x4(a, aOffset + prologue, simdChunks);
      final bSimd = _float32x4(b, bOffset + prologue, simdChunks);
      final outSimd = _float32x4(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] + bSimd[i];
      }
    }

    for (int i = prologue + (simdChunks << 2); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
    }
  }

  static void subFloatOffset(
    Float32List a,
    int aOffset,
    Float32List b,
    int bOffset,
    Float32List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue(a, aOffset, b, bOffset, out, outOffset, len);

    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
    }

    final simdChunks = (len - prologue) >> 2;
    if (simdChunks > 0) {
      final aSimd = _float32x4(a, aOffset + prologue, simdChunks);
      final bSimd = _float32x4(b, bOffset + prologue, simdChunks);
      final outSimd = _float32x4(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] - bSimd[i];
      }
    }

    for (int i = prologue + (simdChunks << 2); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
    }
  }

  static void mulFloatOffset(
    Float32List a,
    int aOffset,
    Float32List b,
    int bOffset,
    Float32List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue(a, aOffset, b, bOffset, out, outOffset, len);

    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
    }

    final simdChunks = (len - prologue) >> 2;
    if (simdChunks > 0) {
      final aSimd = _float32x4(a, aOffset + prologue, simdChunks);
      final bSimd = _float32x4(b, bOffset + prologue, simdChunks);
      final outSimd = _float32x4(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] * bSimd[i];
      }
    }

    for (int i = prologue + (simdChunks << 2); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
    }
  }

  static void scaleFloatOffset(
    Float32List a,
    int aOffset,
    double scalar,
    Float32List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue(a, aOffset, a, aOffset, out, outOffset, len);

    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] * scalar;
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] * scalar;
    }

    final simdChunks = (len - prologue) >> 2;
    if (simdChunks > 0) {
      final scalarSimd = Float32x4.splat(scalar);
      final aSimd = _float32x4(a, aOffset + prologue, simdChunks);
      final outSimd = _float32x4(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] * scalarSimd;
      }
    }

    for (int i = prologue + (simdChunks << 2); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] * scalar;
    }
  }

  /// The sum of [len] values from [offset], accurate to the last bits:
  /// see [sumFloatWithError].
  static double sumFloatOffset(Float32List a, int offset, int len) {
    final (sum, error) = sumFloatWithError(a, offset, len);
    return error.isFinite ? sum + error : sum;
  }

  /// The sum of [len] values from [offset], in doubles, and the rounding
  /// error its additions dropped, for the caller to add back.
  ///
  /// Compensated summation with Knuth's branch-free TwoSum, four float32
  /// values at a time, widened to two pairs of doubles.
  static (double, double) sumFloatWithError(
      Float32List a, int offset, int len) {
    if (len <= 0) return (0.0, 0.0);
    var prologue = (4 - _phase(a, offset)) & 3;
    if (prologue > len) prologue = len;
    var sum = 0.0, error = 0.0;
    for (var i = 0; i < prologue; i++) {
      final value = a[offset + i].toDouble();
      final total = sum + value;
      final virtual = total - sum;
      error += (sum - (total - virtual)) + (value - virtual);
      sum = total;
    }
    final chunks = (len - prologue) >> 2;
    if (chunks > 0) {
      final lanes = _float32x4(a, offset + prologue, chunks);
      var low = Float64x2.zero(), lowError = Float64x2.zero();
      var high = Float64x2.zero(), highError = Float64x2.zero();
      for (var i = 0; i < chunks; i++) {
        final four = lanes[i];
        final x = Float64x2.fromFloat32x4(four);
        final lowTotal = low + x;
        final lowVirtual = lowTotal - low;
        lowError += (low - (lowTotal - lowVirtual)) + (x - lowVirtual);
        low = lowTotal;
        final y = Float64x2.fromFloat32x4(four.shuffle(Float32x4.zwxy));
        final highTotal = high + y;
        final highVirtual = highTotal - high;
        highError += (high - (highTotal - highVirtual)) + (y - highVirtual);
        high = highTotal;
      }
      for (final value in [low.x, low.y, high.x, high.y]) {
        final total = sum + value;
        final virtual = total - sum;
        error += (sum - (total - virtual)) + (value - virtual);
        sum = total;
      }
      error += (lowError.x + lowError.y) + (highError.x + highError.y);
    }
    for (var i = prologue + (chunks << 2); i < len; i++) {
      final value = a[offset + i].toDouble();
      final total = sum + value;
      final virtual = total - sum;
      error += (sum - (total - virtual)) + (value - virtual);
      sum = total;
    }
    return (sum, error);
  }

  static (double min, double max) minMaxFloatOffset(
    Float32List a,
    int offset,
    int len,
  ) {
    if (len <= 0) return (0.0, 0.0);

    double minVal = a[offset];
    double maxVal = a[offset];

    int prologue = (4 - _phase(a, offset)) & 3;
    if (prologue > len) prologue = len;

    for (int i = 1; i < prologue; i++) {
      final val = a[offset + i];
      if (val < minVal) minVal = val;
      if (val > maxVal) maxVal = val;
    }

    final simdChunks = (len - prologue) >> 2;
    if (simdChunks > 0) {
      final aSimd = _float32x4(a, offset + prologue, simdChunks);
      Float32x4 minAcc = aSimd[0];
      Float32x4 maxAcc = aSimd[0];

      for (int i = 1; i < simdChunks; i++) {
        final val = aSimd[i];
        minAcc = minAcc.min(val);
        maxAcc = maxAcc.max(val);
      }

      for (final val in [minAcc.x, minAcc.y, minAcc.z, minAcc.w]) {
        if (val < minVal) minVal = val;
      }
      for (final val in [maxAcc.x, maxAcc.y, maxAcc.z, maxAcc.w]) {
        if (val > maxVal) maxVal = val;
      }
    }

    for (int i = prologue + (simdChunks << 2); i < len; i++) {
      final val = a[offset + i];
      if (val < minVal) minVal = val;
      if (val > maxVal) maxVal = val;
    }
    return (minVal, maxVal);
  }

  // full-buffer int32 path

  static void addInt(Int32List a, Int32List b, Int32List out) =>
      addIntOffset(a, 0, b, 0, out, 0, a.length);

  static void subInt(Int32List a, Int32List b, Int32List out) =>
      subIntOffset(a, 0, b, 0, out, 0, a.length);

  static void mulInt(Int32List a, Int32List b, Int32List out) =>
      mulIntOffset(a, 0, b, 0, out, 0, a.length);

  static int sumInt(Int32List a) => sumIntOffset(a, 0, a.length);

  // int32 offset path; int32x4 add/sub, scalar unroll mul/sum

  static void addIntOffset(
    Int32List a,
    int aOffset,
    Int32List b,
    int bOffset,
    Int32List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue(a, aOffset, b, bOffset, out, outOffset, len);

    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
    }

    final simdChunks = (len - prologue) >> 2;
    if (simdChunks > 0) {
      final aSimd = _int32x4(a, aOffset + prologue, simdChunks);
      final bSimd = _int32x4(b, bOffset + prologue, simdChunks);
      final outSimd = _int32x4(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] + bSimd[i];
      }
    }

    for (int i = prologue + (simdChunks << 2); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
    }
  }

  static void subIntOffset(
    Int32List a,
    int aOffset,
    Int32List b,
    int bOffset,
    Int32List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue(a, aOffset, b, bOffset, out, outOffset, len);

    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
    }

    final simdChunks = (len - prologue) >> 2;
    if (simdChunks > 0) {
      final aSimd = _int32x4(a, aOffset + prologue, simdChunks);
      final bSimd = _int32x4(b, bOffset + prologue, simdChunks);
      final outSimd = _int32x4(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] - bSimd[i];
      }
    }

    for (int i = prologue + (simdChunks << 2); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
    }
  }

  static void mulIntOffset(
    Int32List a,
    int aOffset,
    Int32List b,
    int bOffset,
    Int32List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final int unrolledLen = len & ~3;
    for (int i = 0; i < unrolledLen; i += 4) {
      out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
      out[outOffset + i + 1] = a[aOffset + i + 1] * b[bOffset + i + 1];
      out[outOffset + i + 2] = a[aOffset + i + 2] * b[bOffset + i + 2];
      out[outOffset + i + 3] = a[aOffset + i + 3] * b[bOffset + i + 3];
    }
    for (int i = unrolledLen; i < len; i++) {
      out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
    }
  }

  static int sumIntOffset(Int32List a, int offset, int len) {
    int total = 0;
    final end = offset + len;
    for (int i = offset; i < end; i++) {
      total += a[i];
    }
    return total;
  }

  // float64 offset path; float64x2 lanes, peeled to a 16-byte boundary

  static void addDoubleOffset(
    Float64List a,
    int aOffset,
    Float64List b,
    int bOffset,
    Float64List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue64(a, aOffset, b, bOffset, out, outOffset, len);

    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
    }

    final simdChunks = (len - prologue) >> 1;
    if (simdChunks > 0) {
      final aSimd = _float64x2(a, aOffset + prologue, simdChunks);
      final bSimd = _float64x2(b, bOffset + prologue, simdChunks);
      final outSimd = _float64x2(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] + bSimd[i];
      }
    }

    for (int i = prologue + (simdChunks << 1); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
    }
  }

  static void subDoubleOffset(
    Float64List a,
    int aOffset,
    Float64List b,
    int bOffset,
    Float64List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue64(a, aOffset, b, bOffset, out, outOffset, len);

    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
    }

    final simdChunks = (len - prologue) >> 1;
    if (simdChunks > 0) {
      final aSimd = _float64x2(a, aOffset + prologue, simdChunks);
      final bSimd = _float64x2(b, bOffset + prologue, simdChunks);
      final outSimd = _float64x2(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] - bSimd[i];
      }
    }

    for (int i = prologue + (simdChunks << 1); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
    }
  }

  static void mulDoubleOffset(
    Float64List a,
    int aOffset,
    Float64List b,
    int bOffset,
    Float64List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue64(a, aOffset, b, bOffset, out, outOffset, len);

    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
    }

    final simdChunks = (len - prologue) >> 1;
    if (simdChunks > 0) {
      final aSimd = _float64x2(a, aOffset + prologue, simdChunks);
      final bSimd = _float64x2(b, bOffset + prologue, simdChunks);
      final outSimd = _float64x2(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] * bSimd[i];
      }
    }

    for (int i = prologue + (simdChunks << 1); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
    }
  }

  static void scaleDoubleOffset(
    Float64List a,
    int aOffset,
    double scalar,
    Float64List out,
    int outOffset,
    int len,
  ) {
    if (len <= 0) return;

    final prologue =
        _sharedPrologue64(a, aOffset, a, aOffset, out, outOffset, len);

    if (prologue < 0) {
      for (int i = 0; i < len; i++) {
        out[outOffset + i] = a[aOffset + i] * scalar;
      }
      return;
    }

    for (int i = 0; i < prologue; i++) {
      out[outOffset + i] = a[aOffset + i] * scalar;
    }

    final simdChunks = (len - prologue) >> 1;
    if (simdChunks > 0) {
      final scalarSimd = Float64x2.splat(scalar);
      final aSimd = _float64x2(a, aOffset + prologue, simdChunks);
      final outSimd = _float64x2(out, outOffset + prologue, simdChunks);

      for (int i = 0; i < simdChunks; i++) {
        outSimd[i] = aSimd[i] * scalarSimd;
      }
    }

    for (int i = prologue + (simdChunks << 1); i < len; i++) {
      out[outOffset + i] = a[aOffset + i] * scalar;
    }
  }

  /// The sum of [len] values from [offset], accurate to the last bits:
  /// see [sumDoubleWithError].
  static double sumDoubleOffset(Float64List a, int offset, int len) {
    final (sum, error) = sumDoubleWithError(a, offset, len);
    return error.isFinite ? sum + error : sum;
  }

  /// The sum of [len] values from [offset] and the rounding error its
  /// additions dropped, for the caller to add back.
  ///
  /// Compensated summation with Knuth's branch-free TwoSum, on two pairs
  /// of lanes side by side so the processor overlaps their additions.
  static (double, double) sumDoubleWithError(
      Float64List a, int offset, int len) {
    if (len <= 0) return (0.0, 0.0);
    var prologue = _phase64(a, offset);
    if (prologue > len) prologue = len;
    var sum = 0.0, error = 0.0;
    for (var i = 0; i < prologue; i++) {
      final value = a[offset + i];
      final total = sum + value;
      final virtual = total - sum;
      error += (sum - (total - virtual)) + (value - virtual);
      sum = total;
    }
    final pairs = (len - prologue) >> 1;
    final quads = pairs >> 1;
    if (pairs > 0) {
      final lanes = _float64x2(a, offset + prologue, pairs);
      var first = Float64x2.zero(), firstError = Float64x2.zero();
      var second = Float64x2.zero(), secondError = Float64x2.zero();
      for (var i = 0; i < quads; i++) {
        final x = lanes[2 * i];
        final firstTotal = first + x;
        final firstVirtual = firstTotal - first;
        firstError +=
            (first - (firstTotal - firstVirtual)) + (x - firstVirtual);
        first = firstTotal;
        final y = lanes[2 * i + 1];
        final secondTotal = second + y;
        final secondVirtual = secondTotal - second;
        secondError +=
            (second - (secondTotal - secondVirtual)) + (y - secondVirtual);
        second = secondTotal;
      }
      if (pairs & 1 == 1) {
        final x = lanes[pairs - 1];
        final firstTotal = first + x;
        final firstVirtual = firstTotal - first;
        firstError +=
            (first - (firstTotal - firstVirtual)) + (x - firstVirtual);
        first = firstTotal;
      }
      for (final value in [first.x, first.y, second.x, second.y]) {
        final total = sum + value;
        final virtual = total - sum;
        error += (sum - (total - virtual)) + (value - virtual);
        sum = total;
      }
      error += (firstError.x + firstError.y) + (secondError.x + secondError.y);
    }
    for (var i = prologue + (pairs << 1); i < len; i++) {
      final value = a[offset + i];
      final total = sum + value;
      final virtual = total - sum;
      error += (sum - (total - virtual)) + (value - virtual);
      sum = total;
    }
    return (sum, error);
  }

  static (double min, double max) minMaxDoubleOffset(
    Float64List a,
    int offset,
    int len,
  ) {
    if (len <= 0) return (0.0, 0.0);

    double minVal = a[offset];
    double maxVal = a[offset];

    int prologue = _phase64(a, offset);
    if (prologue > len) prologue = len;

    final simdChunks = (len - prologue) >> 1;
    if (simdChunks > 0) {
      final aSimd = _float64x2(a, offset + prologue, simdChunks);
      Float64x2 minAcc = aSimd[0];
      Float64x2 maxAcc = aSimd[0];

      for (int i = 1; i < simdChunks; i++) {
        final val = aSimd[i];
        minAcc = minAcc.min(val);
        maxAcc = maxAcc.max(val);
      }

      if (minAcc.x < minVal) minVal = minAcc.x;
      if (minAcc.y < minVal) minVal = minAcc.y;
      if (maxAcc.x > maxVal) maxVal = maxAcc.x;
      if (maxAcc.y > maxVal) maxVal = maxAcc.y;
    }

    // prologue and tail; scalar
    for (int i = 1; i < prologue; i++) {
      final val = a[offset + i];
      if (val < minVal) minVal = val;
      if (val > maxVal) maxVal = val;
    }
    for (int i = prologue + (simdChunks << 1); i < len; i++) {
      final val = a[offset + i];
      if (val < minVal) minVal = val;
      if (val > maxVal) maxVal = val;
    }
    return (minVal, maxVal);
  }

  // int64 offset path; no int64 simd in dart, so four-way scalar unroll

  static void addLongOffset(
    Int64List a,
    int aOffset,
    Int64List b,
    int bOffset,
    Int64List out,
    int outOffset,
    int len,
  ) {
    final int unrolledLen = len & ~3;
    for (int i = 0; i < unrolledLen; i += 4) {
      out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
      out[outOffset + i + 1] = a[aOffset + i + 1] + b[bOffset + i + 1];
      out[outOffset + i + 2] = a[aOffset + i + 2] + b[bOffset + i + 2];
      out[outOffset + i + 3] = a[aOffset + i + 3] + b[bOffset + i + 3];
    }
    for (int i = unrolledLen; i < len; i++) {
      out[outOffset + i] = a[aOffset + i] + b[bOffset + i];
    }
  }

  static void subLongOffset(
    Int64List a,
    int aOffset,
    Int64List b,
    int bOffset,
    Int64List out,
    int outOffset,
    int len,
  ) {
    final int unrolledLen = len & ~3;
    for (int i = 0; i < unrolledLen; i += 4) {
      out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
      out[outOffset + i + 1] = a[aOffset + i + 1] - b[bOffset + i + 1];
      out[outOffset + i + 2] = a[aOffset + i + 2] - b[bOffset + i + 2];
      out[outOffset + i + 3] = a[aOffset + i + 3] - b[bOffset + i + 3];
    }
    for (int i = unrolledLen; i < len; i++) {
      out[outOffset + i] = a[aOffset + i] - b[bOffset + i];
    }
  }

  static void mulLongOffset(
    Int64List a,
    int aOffset,
    Int64List b,
    int bOffset,
    Int64List out,
    int outOffset,
    int len,
  ) {
    final int unrolledLen = len & ~3;
    for (int i = 0; i < unrolledLen; i += 4) {
      out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
      out[outOffset + i + 1] = a[aOffset + i + 1] * b[bOffset + i + 1];
      out[outOffset + i + 2] = a[aOffset + i + 2] * b[bOffset + i + 2];
      out[outOffset + i + 3] = a[aOffset + i + 3] * b[bOffset + i + 3];
    }
    for (int i = unrolledLen; i < len; i++) {
      out[outOffset + i] = a[aOffset + i] * b[bOffset + i];
    }
  }

  static int sumLongOffset(Int64List a, int offset, int len) {
    int total = 0;
    final end = offset + len;
    for (int i = offset; i < end; i++) {
      total += a[i];
    }
    return total;
  }

  // alignment helpers

  /// Returns the scalar prologue (0 or 1) that aligns three float64 operands,
  /// or -1 when their 16-byte phases differ.
  static int _sharedPrologue64(
    Float64List a,
    int aOffset,
    Float64List b,
    int bOffset,
    Float64List out,
    int outOffset,
    int len,
  ) {
    final phase = _phase64(a, aOffset);
    if (phase != _phase64(b, bOffset) || phase != _phase64(out, outOffset)) {
      return -1;
    }
    return phase > len ? len : phase;
  }

  /// Returns 1 when [offset] in [list] sits mid-way through a 16-byte lane.
  static int _phase64(Float64List list, int offset) =>
      ((list.offsetInBytes >> 3) + offset) & 1;

  static Float64x2List _float64x2(Float64List list, int offset, int chunks) =>
      list.buffer.asFloat64x2List(list.offsetInBytes + (offset << 3), chunks);

  /// Returns the element phase of [offset] within a 16-byte lane for [list].
  static int _phase(TypedData list, int offset) =>
      ((list.offsetInBytes >> 2) + offset) & 3;

  /// Returns the scalar prologue that aligns all three operands, or -1 when
  /// their lane phases differ and SIMD loads cannot be aligned together.
  static int _sharedPrologue(
    TypedData a,
    int aOffset,
    TypedData b,
    int bOffset,
    TypedData out,
    int outOffset,
    int len,
  ) {
    final phase = _phase(a, aOffset);
    if (phase != _phase(b, bOffset) || phase != _phase(out, outOffset)) {
      return -1;
    }
    final prologue = (4 - phase) & 3;
    return prologue > len ? len : prologue;
  }

  static Float32x4List _float32x4(Float32List list, int offset, int chunks) =>
      list.buffer.asFloat32x4List(list.offsetInBytes + (offset << 2), chunks);

  static Int32x4List _int32x4(Int32List list, int offset, int chunks) =>
      list.buffer.asInt32x4List(list.offsetInBytes + (offset << 2), chunks);
}
