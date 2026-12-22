// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:collection';

import 'data_frame.dart';
import 'expr.dart';

/// A collection that counts copies: each value is held some number of
/// times, and adding or removing a value changes its count in constant
/// time.
///
/// It combines like tables do: [union] keeps the larger count of each
/// value, [intersection] the smaller, [difference] what is left after
/// taking the other's copies away, [symmetricDifference] the gap between
/// the counts, and `+` every copy of both.
///
/// ```dart
/// final words = Multiset.of(['to', 'be', 'or', 'not', 'to', 'be']);
/// words['to'];         // 2
/// words.mostCommon(1); // [(to, 2)]
/// ```
///
/// [mostCommon] works the ranking out when asked, at no cost while
/// counting. A multiset made with [Multiset.ranked] keeps its values
/// ranked by count as they change, so [mostCommon] is instant: each change
/// costs a little more, so only rank when the top values are read often,
/// as for the most frequent values of a stream.
///
/// Equal counts rank by how long a value has held its count, longest
/// first, in both kinds.
final class Multiset<T> {
  final Map<T, _Count> _counts = {};

  // values by count, each bucket in the order its values took that count;
  // only for ranked multisets
  final SplayTreeMap<int, LinkedHashSet<T>>? _ranks;

  int _length = 0;
  int _clock = 0;

  /// An empty multiset that ranks its values only when asked.
  Multiset() : _ranks = null;

  /// An empty multiset that keeps its values ranked by count as they
  /// change, so [mostCommon] reads the top straight off.
  Multiset.ranked() : _ranks = SplayTreeMap();

  /// A multiset holding every copy in [values].
  factory Multiset.of(Iterable<T> values, {bool ranked = false}) =>
      (ranked ? Multiset<T>.ranked() : Multiset<T>())..addAll(values);

  /// Whether this multiset keeps its values ranked; see [Multiset.ranked].
  bool get isRanked => _ranks != null;

  /// The number of copies, counting each one.
  int get length => _length;

  /// The number of different values.
  int get distinctLength => _counts.length;

  bool get isEmpty => _length == 0;
  bool get isNotEmpty => _length != 0;

  /// How many copies of [value] there are; 0 when there are none.
  int operator [](T value) => _counts[value]?.count ?? 0;

  /// Whether at least one copy of [value] is held.
  bool contains(T value) => _counts.containsKey(value);

  /// Adds [count] copies of [value]; returns how many there are now.
  int add(T value, [int count = 1]) {
    RangeError.checkNotNegative(count, 'count');
    if (count == 0) return this[value];
    final held = _counts[value];
    final before = held?.count ?? 0;
    final after = before + count;
    if (held == null) {
      _counts[value] = _Count(after, _clock++);
    } else {
      held
        ..count = after
        ..since = _clock++;
    }
    _length += count;
    _rerank(value, before, after);
    return after;
  }

  /// Adds one copy of each of [values].
  void addAll(Iterable<T> values) {
    for (final value in values) {
      add(value);
    }
  }

  /// Takes away up to [count] copies of [value]; returns how many were
  /// taken, which is fewer when fewer were held.
  int remove(T value, [int count = 1]) {
    RangeError.checkNotNegative(count, 'count');
    final held = _counts[value];
    if (held == null || count == 0) return 0;
    final before = held.count;
    final taken = count < before ? count : before;
    final after = before - taken;
    if (after == 0) {
      _counts.remove(value);
    } else {
      held
        ..count = after
        ..since = _clock++;
    }
    _length -= taken;
    _rerank(value, before, after);
    return taken;
  }

  /// Takes away every copy of [value]; returns how many there were.
  int removeAll(T value) => remove(value, this[value]);

  /// Takes away everything.
  void clear() {
    _counts.clear();
    _ranks?.clear();
    _length = 0;
  }

  /// Moves [value] from the bucket of count [before] to that of [after].
  void _rerank(T value, int before, int after) {
    final ranks = _ranks;
    if (ranks == null) return;
    if (before > 0) {
      final bucket = ranks[before]!..remove(value);
      if (bucket.isEmpty) ranks.remove(before);
    }
    if (after > 0) (ranks[after] ??= LinkedHashSet<T>()).add(value);
  }

  /// Each different value, once.
  Iterable<T> get distinct => _counts.keys;

  /// Each different value with its count.
  Iterable<(T, int)> get entries =>
      _counts.entries.map((entry) => (entry.key, entry.value.count));

  /// Every copy, each value repeated as often as it is held.
  Iterable<T> get elements sync* {
    for (final MapEntry(:key, :value) in _counts.entries) {
      for (var i = 0; i < value.count; i++) {
        yield key;
      }
    }
  }

  /// The counts as a map from value to count.
  Map<T, int> toMap() => {
        for (final MapEntry(:key, :value) in _counts.entries) key: value.count,
      };

  /// The [k] values held most often with their counts, most first; equal
  /// counts go to the value that has held its count longest.
  ///
  /// Instant for a ranked multiset; otherwise every value is looked at
  /// once, keeping the best [k] on a heap.
  List<(T, int)> mostCommon(int k) {
    RangeError.checkNotNegative(k, 'k');
    final ranks = _ranks;
    if (ranks != null) {
      final top = <(T, int)>[];
      var count = ranks.isEmpty ? null : ranks.lastKey();
      while (count != null && top.length < k) {
        for (final value in ranks[count]!) {
          top.add((value, count));
          if (top.length == k) break;
        }
        count = ranks.lastKeyBefore(count);
      }
      return top;
    }
    return _bestOf(k);
  }

  /// The best [k] by count then age, from a min-heap of the best so far.
  List<(T, int)> _bestOf(int k) {
    if (k == 0 || _counts.isEmpty) return [];
    // a ranks before b: more copies, or as many held longer
    bool before(MapEntry<T, _Count> a, MapEntry<T, _Count> b) =>
        a.value.count != b.value.count
            ? a.value.count > b.value.count
            : a.value.since < b.value.since;
    final heap = <MapEntry<T, _Count>>[]; // the worst kept on top
    void siftDown(int at) {
      while (true) {
        final left = 2 * at + 1;
        if (left >= heap.length) return;
        var worst = left;
        final right = left + 1;
        if (right < heap.length && before(heap[left], heap[right])) {
          worst = right;
        }
        if (!before(heap[at], heap[worst])) return;
        final swap = heap[at];
        heap[at] = heap[worst];
        heap[worst] = swap;
        at = worst;
      }
    }

    for (final entry in _counts.entries) {
      if (heap.length < k) {
        heap.add(entry);
        var at = heap.length - 1;
        while (at > 0) {
          final parent = (at - 1) >> 1;
          if (!before(heap[parent], heap[at])) break;
          final swap = heap[at];
          heap[at] = heap[parent];
          heap[parent] = swap;
          at = parent;
        }
      } else if (before(entry, heap[0])) {
        heap[0] = entry;
        siftDown(0);
      }
    }
    heap.sort((a, b) => before(a, b) ? -1 : (before(b, a) ? 1 : 0));
    return [for (final entry in heap) (entry.key, entry.value.count)];
  }

  /// Whether every value here is held at least as often in [other]; the
  /// same as `this <= other`.
  bool isSubsetOf(Multiset<T> other) {
    if (_length > other._length) return false;
    for (final MapEntry(:key, :value) in _counts.entries) {
      if (value.count > other[key]) return false;
    }
    return true;
  }

  /// Whether this is a subset of [other]: no value held more often here.
  ///
  /// Subsets order multisets only partly: when neither holds every copy
  /// of the other, `a <= b` and `a >= b` are both false.
  bool operator <=(Multiset<T> other) => isSubsetOf(other);

  /// Whether this is a subset of [other] holding fewer copies in all.
  bool operator <(Multiset<T> other) =>
      _length < other._length && isSubsetOf(other);

  /// Whether this holds every copy [other] holds.
  bool operator >=(Multiset<T> other) => other.isSubsetOf(this);

  /// Whether this holds every copy [other] holds, and more.
  bool operator >(Multiset<T> other) =>
      _length > other._length && other.isSubsetOf(this);

  /// Whether [other] is a multiset holding the same values as often,
  /// ranked or not.
  ///
  /// Equality follows the contents, which change: a multiset kept in a
  /// set or used as a map key must not change while it is there.
  @override
  bool operator ==(Object other) =>
      other is Multiset<T> &&
      other._length == _length &&
      other._counts.length == _counts.length &&
      isSubsetOf(other);

  @override
  int get hashCode => Object.hashAllUnordered([
        for (final MapEntry(:key, :value) in _counts.entries)
          Object.hash(key, value.count),
      ]);

  /// A new multiset of the same kind holding [counts], in order.
  Multiset<T> _like(Iterable<(T, int)> counts) {
    final out = isRanked ? Multiset<T>.ranked() : Multiset<T>();
    for (final (value, count) in counts) {
      out.add(value, count);
    }
    return out;
  }

  /// Each value as often as in whichever holds it more.
  Multiset<T> union(Multiset<T> other) => _like([
        for (final (value, count) in entries)
          (value, count > other[value] ? count : other[value]),
        for (final (value, count) in other.entries)
          if (!contains(value)) (value, count),
      ]);

  /// Each value as often as in whichever holds it less.
  Multiset<T> intersection(Multiset<T> other) => _like([
        for (final (value, count) in entries)
          if (other.contains(value))
            (value, count < other[value] ? count : other[value]),
      ]);

  /// The copies left here after taking away those in [other].
  Multiset<T> difference(Multiset<T> other) => _like([
        for (final (value, count) in entries)
          if (count > other[value]) (value, count - other[value]),
      ]);

  /// Each value as often as one holds it more than the other.
  Multiset<T> symmetricDifference(Multiset<T> other) => _like([
        for (final (value, count) in entries)
          if (count != other[value]) (value, (count - other[value]).abs()),
        for (final (value, count) in other.entries)
          if (!contains(value)) (value, count),
      ]);

  /// Every copy of both.
  Multiset<T> operator +(Multiset<T> other) => _like([
        for (final (value, count) in entries) (value, count + other[value]),
        for (final (value, count) in other.entries)
          if (!contains(value)) (value, count),
      ]);

  @override
  String toString() =>
      'Multiset({${entries.map((e) => '${e.$1}: ${e.$2}').join(', ')}})';
}

final class _Count {
  int count;
  // when the count last changed, to rank equal counts
  int since;
  _Count(this.count, this.since);
}

/// Counting a table's values.
extension FrameMultisets on DataFrame {
  /// The live values of [source], a column or an expression, counted;
  /// missing values count as `null`. Set [ranked] for a
  /// [Multiset.ranked].
  ///
  /// ```dart
  /// orders.multiset(country).mostCommon(3); // the three busiest countries
  /// ```
  Multiset<T> multiset<T>(Expr<T> source, {bool ranked = false}) =>
      Multiset.of(values(source), ranked: ranked);
}
