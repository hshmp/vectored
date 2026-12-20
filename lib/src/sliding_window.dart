import 'dart:collection';

import 'data_frame.dart';

/// A monoid over the most recent values of a stream: add values at the
/// newest end, remove them from the oldest, and read the result at any
/// time, without refolding the window.
///
/// The window uses what the monoid's laws allow, each amortized constant
/// time per value:
///
/// | Monoid                          | How                                    |
/// |---------------------------------|----------------------------------------|
/// | [CommGroup], such as sums       | one running state; removing inverts    |
/// | [Selective] [CommMonoid], min/max | a monotonic queue of candidates      |
/// | any other [Monoid]              | two stacks of partial states           |
///
/// The two-stack form needs only associativity, so order-sensitive
/// monoids work too: the result always combines values oldest first.
///
/// ```dart
/// final peak = SlidingWindow(Monoids.max<num>());
/// for (final reading in [3, 9, 4, 1]) {
///   peak.add(reading);
///   if (peak.length > 3) peak.removeOldest();
/// }
/// print(peak.result); // 9, the largest of 9, 4 and 1
/// ```
///
/// [SlidingWindow.over] slides a window of fixed size over a list.
abstract class SlidingWindow<V, S, R> {
  SlidingWindow._(this.monoid);

  /// An empty window folding with [monoid].
  factory SlidingWindow(Monoid<V, S, R> monoid) => switch (monoid) {
        CommGroup<V, S, R>() => _GroupWindow(monoid),
        CommMonoid<V, S, R>() when monoid is Selective => _QueueWindow(monoid),
        _ => _StackWindow(monoid),
      };

  /// The result for every window of [size] values sliding over [values],
  /// one per position from the `size`-th value on: `values.length - size +
  /// 1` results, or none when there are fewer values than [size].
  static List<R> over<V, S, R>(
      Monoid<V, S, R> monoid, List<V> values, int size) {
    RangeError.checkValueInInterval(size, 1, 1 << 62, 'size');
    final window = SlidingWindow(monoid);
    final results = <R>[];
    for (var i = 0; i < values.length; i++) {
      window.add(values[i]);
      if (window.length > size) window.removeOldest();
      if (window.length == size) results.add(window.result);
    }
    return results;
  }

  /// The monoid the window folds with.
  final Monoid<V, S, R> monoid;

  /// How many values are in the window.
  int get length;

  /// Whether the window holds no values.
  bool get isEmpty => length == 0;

  /// Adds [value] as the newest in the window.
  void add(V value);

  /// Removes the oldest value; throws a [StateError] when there is none.
  void removeOldest();

  /// The combined state of every value in the window, oldest first.
  S get state;

  /// The answer for the values in the window.
  R get result => monoid.result(state);

  void _checkNotEmpty() {
    if (length == 0) throw StateError('The window is empty');
  }
}

/// A window over a group: one running state, and the values kept so the
/// oldest can be inverted out.
final class _GroupWindow<V, S, R> extends SlidingWindow<V, S, R> {
  final CommGroup<V, S, R> group;
  final _values = ListQueue<S>();
  S _state;

  _GroupWindow(this.group)
      : _state = group.identity,
        super._(group);

  @override
  int get length => _values.length;

  @override
  void add(V value) {
    final lifted = group.lift(value);
    _values.addLast(lifted);
    _state = group.combine(_state, lifted);
  }

  @override
  void removeOldest() {
    _checkNotEmpty();
    _state = group.combine(_state, group.inverse(_values.removeFirst()));
  }

  @override
  S get state => _state;
}

/// A window over a selective commutative monoid, such as min or max: a
/// queue of the values that could still be the answer, oldest first. A
/// new value drops every newer-end candidate it beats, as none of them
/// can be picked while it stays in the window, so the oldest candidate is
/// always the answer.
final class _QueueWindow<V, S, R> extends SlidingWindow<V, S, R> {
  // candidates as (position, state), positions counting every value added
  final _candidates = ListQueue<(int, S)>();
  int _added = 0;
  int _removed = 0;

  _QueueWindow(super.monoid) : super._();

  @override
  int get length => _added - _removed;

  @override
  void add(V value) {
    final lifted = monoid.lift(value);
    while (_candidates.isNotEmpty) {
      final last = _candidates.last.$2;
      // the newer value wins ties, so it outlives the one it replaces
      if (monoid.combine(last, lifted) != lifted &&
          monoid.combine(lifted, last) != lifted) {
        break;
      }
      _candidates.removeLast();
    }
    _candidates.addLast((_added++, lifted));
  }

  @override
  void removeOldest() {
    _checkNotEmpty();
    if (_candidates.first.$1 == _removed) _candidates.removeFirst();
    _removed++;
  }

  @override
  S get state => _candidates.isEmpty ? monoid.identity : _candidates.first.$2;
}

/// A window over any monoid, as two stacks: the back stack takes new
/// values and keeps their running state; the front stack holds older
/// values, each with the state of itself and everything newer on that
/// stack. Removing pops the front; when it runs out, the back stack is
/// turned over into it, so each value is combined a constant number of
/// times.
final class _StackWindow<V, S, R> extends SlidingWindow<V, S, R> {
  // front: suffix states, the oldest value's on top (last)
  final List<S> _frontStates = [];
  // back: lifted values, newest last, and the state of all of them
  final List<S> _back = [];
  S _backState;

  _StackWindow(super.monoid)
      : _backState = monoid.identity,
        super._();

  @override
  int get length => _frontStates.length + _back.length;

  @override
  void add(V value) {
    final lifted = monoid.lift(value);
    _back.add(lifted);
    _backState = monoid.combine(_backState, lifted);
  }

  @override
  void removeOldest() {
    _checkNotEmpty();
    if (_frontStates.isEmpty) {
      // turn the back stack over: newest goes in first, so the oldest
      // ends on top, and each state covers its value and all newer ones
      var suffix = monoid.identity;
      for (var i = _back.length - 1; i >= 0; i--) {
        suffix = monoid.combine(_back[i], suffix);
        _frontStates.add(suffix);
      }
      _back.clear();
      _backState = monoid.identity;
    }
    _frontStates.removeLast();
  }

  @override
  S get state => _frontStates.isEmpty
      ? _backState
      : monoid.combine(_frontStates.last, _backState);
}
