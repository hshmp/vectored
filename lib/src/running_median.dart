import 'dart:typed_data';

/// The median of values that come and go, kept current with two heaps.
///
/// Adding or removing a value takes about `log n` steps, and the median is
/// read in constant time. With an even count the median is the mean of the
/// two middle values. A sliding window removes its oldest value each step:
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
///
/// Values are compared as doubles: whole numbers past 2^53 round, and NaN
/// sorts after every other value, as when a table is sorted.
final class RunningMedian {
  final _keys = MedianKeys();

  // how many copies of each value are in, so a bad remove is caught
  final Map<int, int> _counts = {};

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

  /// The median, or `null` when there are no values.
  double? get median => _keys.median(whole: false);
}

/// The median of whole-number keys, which order as the values they stand
/// for: a lower half in a max-heap and an upper half in a min-heap, the
/// lower holding the extra key when the count is odd.
///
/// Removing is lazy: a removed key is only counted, and leaves its heap
/// when it reaches the top. The heaps are rebuilt once removed keys
/// outnumber live ones, so memory stays in proportion to [length]. A key
/// must be in before it is removed.
final class MedianKeys {
  // the lower half stores ~key, which orders backwards without overflow
  final _MinHeap _low = _MinHeap();
  final _MinHeap _high = _MinHeap();
  int _lowLive = 0;
  int _highLive = 0;
  final Map<int, int> _removed = {};
  int _removedCount = 0;

  MedianKeys();

  /// Keys from [keys], the first [length] of them, in any order; [keys]
  /// is sorted in place.
  MedianKeys.of(Int64List keys, int length) {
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

  /// The middle key, or the two middle keys: equal when the count is odd.
  (int, int)? get middle {
    if (length == 0) return null;
    final low = ~_low.top;
    return (low, _lowLive > _highLive ? low : _high.top);
  }

  /// The median of the values the keys stand for: whole numbers when
  /// [whole], else doubles as [keyOfDouble] made them.
  double? median({required bool whole}) {
    final middle = this.middle;
    if (middle == null) return null;
    return middleValue(middle.$1, middle.$2, whole: whole);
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
  MedianKeys copy() {
    final keys = liveKeys();
    return MedianKeys.of(keys, keys.length);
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

  // one move fixes the imbalance a single add or remove makes
  void _balance() {
    if (_lowLive > _highLive + 1) {
      _high.push(~_low.pop());
      _lowLive--;
      _highLive++;
      _prune(_low, flipped: true);
    } else if (_lowLive < _highLive) {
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
    final lowCount = (length + 1) >> 1;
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

/// The median of `keys[start, end)`, found without sorting them all;
/// reorders that range. `null` when it is empty.
double? medianOfKeys(Int64List keys, int start, int end,
    {required bool whole}) {
  final count = end - start;
  if (count == 0) return null;
  final upper = start + (count >> 1);
  _select(keys, start, end, upper);
  if (count.isOdd) {
    return middleValue(keys[upper], keys[upper], whole: whole);
  }
  // everything before [upper] is at most it: the lower middle is their top
  var lower = keys[start];
  for (var i = start + 1; i < upper; i++) {
    if (keys[i] > lower) lower = keys[i];
  }
  return middleValue(lower, keys[upper], whole: whole);
}

/// The mean of the values two middle keys stand for.
double middleValue(int low, int high, {required bool whole}) {
  final a = whole ? low.toDouble() : doubleOfKey(low);
  if (low == high) return a;
  final b = whole ? high.toDouble() : doubleOfKey(high);
  // halves first, so huge values do not overflow
  return a / 2 + b / 2;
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
