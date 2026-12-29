// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'fenwick_tree.dart';

/// A mirror iterative segment tree (MIST): point updates and inclusive
/// range queries over a sequence of monoid states, in O(log n) each.
///
/// The tree is one flat list of `2 * capacity` states. The root sits at
/// index 1, node `i` has children `2i` and `2i + 1`, and leaf `i` sits at
/// `capacity + i`. Leaves past [length] hold the identity. The root covers
/// every leaf once, so [total] is one read.
///
/// At a capacity that isn't a power of two, the root's leaves wrap around
/// out of order. A [commutative] tree doesn't mind, so it is built with no
/// spare room, two states per leaf; any other tree rounds its capacity up
/// to a power of two, two to four states per leaf, to keep the root in
/// order. Both double their capacity when an [add] finds them full.
///
/// Queries take inclusive bounds `[first, last]`, and the two ends move as
/// mirror images on their way up: the left end takes its node and steps
/// right when it is a right child, and the right end takes its node and
/// steps left when it is a left child. Each end keeps its own accumulator,
/// so order-sensitive combines, such as joining text, come out in order.
///
/// ```dart
/// final peaks = MirrorSegmentTree<int>(
///   identity: -1 << 62,
///   combine: (a, b) => a > b ? a : b,
///   commutative: true,
///   leaves: [4, 9, 2, 7],
/// );
/// peaks.query(1, 2); // 9
/// peaks[1] = 0;
/// peaks.query(0, 3); // 7
/// ```
final class MirrorSegmentTree<S> implements RangeTree<S> {
  /// The state of an empty range.
  final S identity;

  /// Joins the states of two neighbouring ranges, left then right.
  final S Function(S left, S right) combine;

  /// Whether [combine] ignores order, so the tree needs no padding.
  final bool commutative;

  List<S> _nodes;
  int _capacity;
  int _length;

  /// A tree over [leaves], with room to [add] more.
  MirrorSegmentTree({
    required this.identity,
    required this.combine,
    this.commutative = false,
    Iterable<S> leaves = const [],
  })  : _nodes = const [],
        _capacity = 0,
        _length = 0 {
    final list = leaves.toList();
    _rebuild(list, list.length);
  }

  /// The number of leaves.
  @override
  int get length => _length;

  /// The state of every leaf combined, in order.
  @override
  S get total => _nodes[1];

  /// The state of leaf [index].
  @override
  S operator [](int index) {
    RangeError.checkValidIndex(index, this, 'index', _length);
    return _nodes[_capacity + index];
  }

  /// Sets leaf [index] to [state] and updates every range above it.
  @override
  void operator []=(int index, S state) {
    RangeError.checkValidIndex(index, this, 'index', _length);
    final nodes = _nodes;
    var node = _capacity + index;
    nodes[node] = state;
    for (node >>= 1; node >= 1; node >>= 1) {
      nodes[node] = combine(nodes[2 * node], nodes[2 * node + 1]);
    }
  }

  /// Appends a leaf holding [state], doubling the capacity when full.
  @override
  void add(S state) {
    if (_length == _capacity) {
      _rebuild([for (var i = 0; i < _length; i++) _nodes[_capacity + i], state],
          _capacity * 2);
      return;
    }
    _length++;
    this[_length - 1] = state;
  }

  /// The leaves from [first] to [last], both included, combined in order.
  @override
  S query(int first, int last) {
    RangeError.checkValidRange(first, last + 1, _length, 'first', 'last');
    if (first > last) return identity;
    final nodes = _nodes;
    var left = first + _capacity;
    var right = last + _capacity;
    var fromLeft = identity;
    var fromRight = identity;
    while (left <= right) {
      // mirror moves: a right child on the left, a left child on the right
      if (left & 1 == 1) fromLeft = combine(fromLeft, nodes[left++]);
      if (right & 1 == 0) fromRight = combine(nodes[right--], fromRight);
      left >>= 1;
      right >>= 1;
    }
    return combine(fromLeft, fromRight);
  }

  /// Rebuilds over [leaves] with room for at least [room] of them.
  void _rebuild(List<S> leaves, int room) {
    var capacity = 1;
    if (commutative) {
      if (room > 1) capacity = room;
    } else {
      while (capacity < room) {
        capacity <<= 1;
      }
    }
    final nodes = List<S>.filled(2 * capacity, identity);
    for (var i = 0; i < leaves.length; i++) {
      nodes[capacity + i] = leaves[i];
    }
    for (var node = capacity - 1; node >= 1; node--) {
      nodes[node] = combine(nodes[2 * node], nodes[2 * node + 1]);
    }
    _nodes = nodes;
    _capacity = capacity;
    _length = leaves.length;
  }
}
