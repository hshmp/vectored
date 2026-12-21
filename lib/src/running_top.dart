// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

/// The largest [count] values of a stream, kept in a min-heap: the
/// smallest of those kept sits on top, and a new value only gets in by
/// pushing it out.
///
/// Each value costs at most about `log count` steps, and memory never
/// grows past [count] values however long the stream runs: the top 100
/// response times of a day of telemetry, say.
///
/// ```dart
/// final slowest = RunningTop<int>(3);
/// for (final ms in [120, 340, 95, 800, 101, 450]) {
///   slowest.add(ms);
/// }
/// slowest.values; // [800, 450, 340]
/// ```
///
/// Values are compared with [compare], or as [Comparable]s when it is not
/// given; pass one that reads a field to keep the top rows of a record:
///
/// ```dart
/// final worst = RunningTop<(String, int)>(10,
///     compare: (a, b) => a.$2.compareTo(b.$2));
/// ```
///
/// Values can't be taken back out: for the top values of a sliding
/// window, keep a table with a window and ask its sorted index instead.
final class RunningTop<T> extends _RunningExtremes<T> {
  /// Keeps the largest [count] values.
  RunningTop(super.count, {super.compare}) : super(largest: true);
}

/// The smallest [count] values of a stream, kept in a max-heap; the
/// mirror of [RunningTop].
///
/// ```dart
/// final fastest = RunningBottom<int>(2);
/// for (final ms in [120, 340, 95, 800]) {
///   fastest.add(ms);
/// }
/// fastest.values; // [95, 120]
/// ```
final class RunningBottom<T> extends _RunningExtremes<T> {
  /// Keeps the smallest [count] values.
  RunningBottom(super.count, {super.compare}) : super(largest: false);
}

abstract base class _RunningExtremes<T> {
  /// How many values are kept at most.
  final int count;

  // orders values so the one to push out first comes first
  final int Function(T a, T b) _worse;
  final int Function(T a, T b) _compare;
  final bool _largest;

  // kept values with when they came; on ties the later leaves first
  final List<(T, int)> _heap = [];
  int _arrivals = 0;

  _RunningExtremes(this.count,
      {int Function(T a, T b)? compare, required bool largest})
      : _compare = compare ?? _natural,
        _largest = largest,
        _worse = largest
            ? (compare ?? _natural)
            : ((a, b) => (compare ?? _natural)(b, a)) {
    RangeError.checkNotNegative(count, 'count');
  }

  static int _natural<T>(T a, T b) => (a as Comparable<Object?>).compareTo(b);

  // the heap order: worse values first, and of equal ones the later
  int _before((T, int) a, (T, int) b) {
    final order = _worse(a.$1, b.$1);
    return order != 0 ? order : b.$2.compareTo(a.$2);
  }

  /// How many values are kept now: [count] once that many have come.
  int get length => _heap.length;

  bool get isEmpty => _heap.isEmpty;

  /// The kept value a new one must beat to get in, or `null` while fewer
  /// than [count] have come.
  T? get threshold =>
      _heap.length < count || _heap.isEmpty ? null : _heap[0].$1;

  /// Offers [value]; returns whether it was kept.
  bool add(T value) {
    if (count == 0) return false;
    final entry = (value, _arrivals++);
    if (_heap.length < count) {
      _heap.add(entry);
      _up(_heap.length - 1);
      return true;
    }
    // equal to the weakest kept: the earlier one stays
    if (_worse(value, _heap[0].$1) <= 0) return false;
    _heap[0] = entry;
    _down(0);
    return true;
  }

  /// Offers every value of [values].
  void addAll(Iterable<T> values) {
    for (final value in values) {
      add(value);
    }
  }

  /// The kept values, best first: largest first for [RunningTop], smallest
  /// first for [RunningBottom]; equal values in the order they came.
  List<T> get values {
    final sorted = List<(T, int)>.of(_heap)
      ..sort((a, b) {
        final order = _largest ? _compare(b.$1, a.$1) : _compare(a.$1, b.$1);
        return order != 0 ? order : a.$2.compareTo(b.$2);
      });
    return [for (final (value, _) in sorted) value];
  }

  /// Forgets every value.
  void clear() => _heap.clear();

  void _up(int at) {
    final value = _heap[at];
    while (at > 0) {
      final parent = (at - 1) >> 1;
      final above = _heap[parent];
      if (_before(above, value) <= 0) break;
      _heap[at] = above;
      at = parent;
    }
    _heap[at] = value;
  }

  void _down(int at) {
    final value = _heap[at];
    final length = _heap.length;
    while (true) {
      var child = 2 * at + 1;
      if (child >= length) break;
      if (child + 1 < length && _before(_heap[child + 1], _heap[child]) < 0) {
        child++;
      }
      if (_before(_heap[child], value) >= 0) break;
      _heap[at] = _heap[child];
      at = child;
    }
    _heap[at] = value;
  }
}
