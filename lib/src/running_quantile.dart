import 'dart:typed_data';

/// A quantile of values that come and go, kept current with two heaps.
///
/// [fraction] picks the quantile: 0.5 is the median, 0.9 the value nine
/// tenths of the way up. Between two values the result is interpolated in
/// a straight line, so an even count's median is the mean of the two
/// middle values. Adding or removing a value takes about `log n` steps,
/// and reading costs nothing. A sliding window removes its oldest value
/// each step:
///
/// ```dart
/// final slow = RunningQuantile(0.9);
/// for (final ms in [120, 340, 95, 80, 101]) {
///   slow.add(ms);
/// }
/// slow.value; // 252.0
/// slow.remove(340);
/// slow.value; // 114.3
/// ```
///
/// Values are compared as doubles: whole numbers past 2^53 round, and NaN
/// sorts after every other value, as when a table is sorted.
final class RunningQuantile {
  final QuantileKeys _keys;

  // how many copies of each value are in, so a bad remove is caught
  final Map<int, int> _counts = {};

  /// Keeps the quantile at [fraction], from 0 (the smallest value) to 1
  /// (the largest).
  RunningQuantile(double fraction) : _keys = QuantileKeys(fraction);

  /// The quantile kept, from 0 to 1.
  double get fraction => _keys.fraction;

  /// How many values are in.
  int get length => _keys.length;

  bool get isEmpty => _keys.length == 0;

  /// Adds [value].
  void add(num value) {
    final key = keyOfDouble(value.toDouble());
    _counts[key] = (_counts[key] ?? 0) + 1;
    _keys.add(key);
  }

  /// Removes one copy of [value]; returns `false`, changing nothing, when
  /// it is not in.
  bool remove(num value) {
    final key = keyOfDouble(value.toDouble());
    final count = _counts[key];
    if (count == null) return false;
    if (count == 1) {
      _counts.remove(key);
    } else {
      _counts[key] = count - 1;
    }
    _keys.remove(key);
    return true;
  }

  /// The quantile, or `null` when there are no values.
  double? get value => _keys.value(whole: false);
}

/// The median of values that come and go: a [RunningQuantile] at 0.5.
///
/// With an even count the median is the mean of the two middle values:
///
/// ```dart
/// final latency = RunningMedian();
/// for (final ms in [120, 340, 95, 80]) {
///   latency.add(ms);
/// }
/// latency.median; // 107.5
/// latency.remove(340);
/// latency.median; // 95.0
/// ```
final class RunningMedian {
  final _quantile = RunningQuantile(0.5);

  /// How many values are in.
  int get length => _quantile.length;

  bool get isEmpty => _quantile.isEmpty;

  /// Adds [value].
  void add(num value) => _quantile.add(value);

  /// Removes one copy of [value]; returns `false`, changing nothing, when
  /// it is not in.
  bool remove(num value) => _quantile.remove(value);

  /// The median, or `null` when there are no values.
  double? get median => _quantile.value;
}

/// A quantile of whole-number keys, which order as the values they stand
/// for: the keys up to the quantile in a max-heap and the rest in a
/// min-heap, so the two keys it lies between are the two tops.
///
/// Removing is lazy: a removed key is only counted, and leaves its heap
/// when it reaches the top. The heaps are rebuilt once removed keys
/// outnumber live ones, so memory stays in proportion to [length]. A key
/// must be in before it is removed.
final class QuantileKeys {
  /// The quantile kept, from 0 to 1.
  final double fraction;

  // the lower half stores ~key, which orders backwards without overflow
  final _MinHeap _low = _MinHeap();
  final _MinHeap _high = _MinHeap();
  int _lowLive = 0;
  int _highLive = 0;
  final Map<int, int> _removed = {};
  int _removedCount = 0;

  QuantileKeys(this.fraction) {
    checkFraction(fraction);
  }

  /// Keys from [keys], the first [length] of them, in any order; [keys]
  /// is sorted in place.
  QuantileKeys.of(Int64List keys, int length, this.fraction) {
    checkFraction(fraction);
    _fill(keys, length);
  }

  /// How many keys are in.
  int get length => _lowLive + _highLive;

  void add(int key) {
    if (_lowLive == 0 || key <= ~_low.top) {
      _low.push(~key);
      _lowLive++;
    } else {
      _high.push(key);
      _highLive++;
    }
    _balance();
  }

  void remove(int key) {
    _removed[key] = (_removed[key] ?? 0) + 1;
    _removedCount++;
    // the physical halves never overlap, so the key is in the lower half
    // exactly when it is at most the lower top
    if (_low.length > 0 && key <= ~_low.top) {
      _lowLive--;
      if (key == ~_low.top) _prune(_low, flipped: true);
    } else {
      _highLive--;
      if (key == _high.top) _prune(_high, flipped: false);
    }
    _balance();
    if (_removedCount > length + 64) _rebuild();
  }

  // how many keys belong in the lower heap
  int _lowTarget(int n) => n == 0 ? 0 : quantilePosition(n, fraction).$1 + 1;

  /// The quantile of the values the keys stand for: whole numbers when
  /// [whole], else doubles as [keyOfDouble] made them.
  double? value({required bool whole}) {
    final n = length;
    if (n == 0) return null;
    final (below, share) = quantilePosition(n, fraction);
    final low = ~_low.top;
    // the lower heap holds keys 0 to [below]; the next is the upper top
    final high = share == 0 || _highLive == 0 ? low : _high.top;
    return between(low, high, share, whole: whole);
  }

  /// Every live key, in no particular order.
  Int64List liveKeys() {
    final out = Int64List(length);
    final removed = Map<int, int>.of(_removed);
    var at = 0;
    void take(int key) {
      final count = removed[key];
      if (count != null) {
        if (count == 1) {
          removed.remove(key);
        } else {
          removed[key] = count - 1;
        }
        return;
      }
      out[at++] = key;
    }

    for (var i = 0; i < _low.length; i++) {
      take(~_low.keys[i]);
    }
    for (var i = 0; i < _high.length; i++) {
      take(_high.keys[i]);
    }
    return out;
  }

  /// A copy that changes independently.
  QuantileKeys copy() {
    final keys = liveKeys();
    return QuantileKeys.of(keys, keys.length, fraction);
  }

  // after any change, both tops are live keys
  void _prune(_MinHeap heap, {required bool flipped}) {
    while (heap.length > 0) {
      final key = flipped ? ~heap.top : heap.top;
      final count = _removed[key];
      if (count == null) return;
      if (count == 1) {
        _removed.remove(key);
      } else {
        _removed[key] = count - 1;
      }
      _removedCount--;
      heap.pop();
    }
  }

  // moves keys across until the lower heap holds its share; one move
  // after a single add or remove
  void _balance() {
    final target = _lowTarget(length);
    while (_lowLive != target) {
      _moveOne(target);
    }
  }

  void _moveOne(int target) {
    if (_lowLive > target) {
      _high.push(~_low.pop());
      _lowLive--;
      _highLive++;
      _prune(_low, flipped: true);
    } else {
      _low.push(~_high.pop());
      _highLive--;
      _lowLive++;
      _prune(_high, flipped: false);
    }
  }

  void _rebuild() {
    final keys = liveKeys();
    _removed.clear();
    _removedCount = 0;
    _fill(keys, keys.length);
  }

  // sorted keys are already heaps: ascending for the upper half, and the
  // lower half flipped and reversed
  void _fill(Int64List keys, int length) {
    final sorted = Int64List.sublistView(keys, 0, length);
    sortKeys(sorted);
    final lowCount = _lowTarget(length);
    _low.reset(lowCount);
    for (var i = 0; i < lowCount; i++) {
      _low.keys[i] = ~sorted[lowCount - 1 - i];
    }
    _low.length = lowCount;
    _high.reset(length - lowCount);
    _high.keys.setRange(0, length - lowCount, sorted, lowCount);
    _high.length = length - lowCount;
    _lowLive = lowCount;
    _highLive = length - lowCount;
  }
}

/// The quantile at [fraction] of `keys[start, end)`, found without
/// sorting them all; reorders that range. `null` when it is empty.
double? quantileOfKeys(Int64List keys, int start, int end, double fraction,
    {required bool whole}) {
  final count = end - start;
  if (count == 0) return null;
  final (below, share) = quantilePosition(count, fraction);
  final at = start + below;
  _select(keys, start, end, at);
  if (share == 0) return between(keys[at], keys[at], 0, whole: whole);
  // everything after [at] is at least it: the next key is their least
  var next = keys[at + 1];
  for (var i = at + 2; i < end; i++) {
    if (keys[i] < next) next = keys[i];
  }
  return between(keys[at], next, share, whole: whole);
}

/// Where the quantile at [fraction] of [count] sorted values lies: the
/// position of the value at or below it, and how far it is towards the
/// next one, from 0 up to but not including 1.
(int, double) quantilePosition(int count, double fraction) {
  final exact = (count - 1) * fraction;
  final below = exact.floor().clamp(0, count - 1);
  final share = exact - below;
  return (below, share <= 0 || below == count - 1 ? 0.0 : share);
}

/// Throws unless [fraction] is a quantile, from 0 to 1.
void checkFraction(double fraction) {
  if (!(fraction >= 0 && fraction <= 1)) {
    throw ArgumentError.value(fraction, 'fraction', 'Must be from 0 to 1');
  }
}

/// The value [share] of the way from what [low] stands for to what
/// [high] stands for.
double between(int low, int high, double share, {required bool whole}) {
  final a = whole ? low.toDouble() : doubleOfKey(low);
  if (low == high || share == 0) return a;
  final b = whole ? high.toDouble() : doubleOfKey(high);
  // halves first for the median, weights otherwise, so huge values do
  // not overflow
  if (share == 0.5) return a / 2 + b / 2;
  return a * (1 - share) + b * share;
}

/// Puts the key that belongs at [k] of `keys[start, end)` there, smaller
/// ones before it and larger ones after.
void _select(Int64List keys, int start, int end, int k) {
  var low = start;
  var high = end - 1;
  var rounds = 0;
  while (high > low) {
    // many bad pivots in a row: sort the rest instead
    if (++rounds > 64) {
      sortKeys(Int64List.sublistView(keys, low, high + 1));
      return;
    }
    // the median of three as the pivot
    final middle = low + ((high - low) >> 1);
    final a = keys[low], b = keys[middle], c = keys[high];
    final pivot =
        a < b ? (b < c ? b : (a < c ? c : a)) : (a < c ? a : (b < c ? c : b));
    // three-way partition: below, equal to, above the pivot
    var lt = low, i = low, gt = high;
    while (i <= gt) {
      final key = keys[i];
      if (key < pivot) {
        keys[i++] = keys[lt];
        keys[lt++] = key;
      } else if (key > pivot) {
        keys[i] = keys[gt];
        keys[gt--] = key;
      } else {
        i++;
      }
    }
    if (k < lt) {
      high = lt - 1;
    } else if (k > gt) {
      low = gt + 1;
    } else {
      return;
    }
  }
}

/// Sorts [keys] in place, a byte at a time from the lowest: several times
/// faster than [List.sort] on many keys. Keys are sorted by how far they
/// sit above the smallest, so only the bytes that distance needs are
/// passed over.
void sortKeys(Int64List keys) {
  final n = keys.length;
  if (n < 64) {
    keys.sort();
    return;
  }
  var low = keys[0];
  var high = keys[0];
  for (var i = 1; i < n; i++) {
    final key = keys[i];
    if (key < low) low = key;
    if (key > high) high = key;
  }
  final span = high - low;
  // a span past 2^63 wraps negative: then sort all eight bytes as
  // unsigned, from zero, with the sign bit flipped
  final base = span >= 0 ? low : 0x8000000000000000;
  final passes = span >= 0 ? (span.bitLength + 7) >> 3 : 8;
  var from = keys;
  var to = Int64List(n);
  final counts = Int32List(256);
  for (var pass = 0; pass < passes; pass++) {
    final shift = pass * 8;
    counts.fillRange(0, 256, 0);
    for (var i = 0; i < n; i++) {
      counts[((from[i] - base) >>> shift) & 0xFF]++;
    }
    var total = 0;
    for (var b = 0; b < 256; b++) {
      final count = counts[b];
      counts[b] = total;
      total += count;
    }
    for (var i = 0; i < n; i++) {
      final key = from[i];
      to[counts[((key - base) >>> shift) & 0xFF]++] = key;
    }
    final swap = from;
    from = to;
    to = swap;
  }
  if (!identical(from, keys)) keys.setRange(0, n, from);
}

final ByteData _bits = ByteData(8);

/// A whole number that orders as [value] does among doubles: 0.0 and -0.0
/// alike, and NaN after everything.
int keyOfDouble(double value) {
  if (value == 0) return 0;
  if (value.isNaN) return 0x7FF8000000000000;
  _bits.setFloat64(0, value);
  final bits = _bits.getInt64(0);
  return bits >= 0 ? bits : bits ^ 0x7FFFFFFFFFFFFFFF;
}

/// The double [keyOfDouble] made [key] from.
double doubleOfKey(int key) {
  _bits.setInt64(0, key >= 0 ? key : key ^ 0x7FFFFFFFFFFFFFFF);
  return _bits.getFloat64(0);
}

/// A binary min-heap of whole numbers.
final class _MinHeap {
  Int64List keys = Int64List(16);
  int length = 0;

  int get top => keys[0];

  void reset(int capacity) {
    if (keys.length < capacity) keys = Int64List(capacity);
    length = 0;
  }

  void push(int key) {
    if (length == keys.length) {
      keys = Int64List(keys.length * 2)..setRange(0, length, keys);
    }
    var at = length++;
    while (at > 0) {
      final parent = (at - 1) >> 1;
      final above = keys[parent];
      if (above <= key) break;
      keys[at] = above;
      at = parent;
    }
    keys[at] = key;
  }

  int pop() {
    final top = keys[0];
    final last = keys[--length];
    var at = 0;
    while (true) {
      var child = 2 * at + 1;
      if (child >= length) break;
      if (child + 1 < length && keys[child + 1] < keys[child]) child++;
      if (keys[child] >= last) break;
      keys[at] = keys[child];
      at = child;
    }
    if (length > 0) keys[at] = last;
    return top;
  }
}
