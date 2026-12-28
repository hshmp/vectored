// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'mirror_segment_tree.dart';
import 'monoid.dart';

/// Point updates and inclusive range queries over a sequence of states,
/// in O(log n) each: the interface of [MirrorSegmentTree] and
/// [FenwickTree].
abstract interface class RangeTree<S> {
  /// The number of leaves.
  int get length;

  /// The state of every leaf combined, in order.
  S get total;

  /// The state of leaf [index].
  S operator [](int index);

  /// Sets leaf [index] to [state].
  void operator []=(int index, S state);

  /// Appends a leaf holding [state].
  void add(S state);

  /// The leaves from [first] to [last], both included, combined in order.
  S query(int first, int last);
}

/// A Fenwick tree, also called a binary indexed tree: a [RangeTree] for
/// states that combine in any order and can be undone, such as sums and
/// counts (a [CommGroup]).
///
/// It keeps one state per leaf, where a [MirrorSegmentTree] keeps about
/// four. Node `i` holds the leaves just before it, as many as the lowest set
/// bit of `i` says; the right half of any range is the whole minus the left
/// half, so it never needs storing. A range is the leaves up to its end with
/// the leaves before its start taken back out, and an update adds the
/// difference between the new state and the old one.
///
/// Because ranges are found by taking states back out, decimal states built
/// with plain `+` lose the bits that large leaves round away: a tiny range
/// after huge values can come back as zero, and repeated updates can drift.
/// Whole numbers stay exact, and [Monoids.decimalSum] keeps the rounding
/// error, so it stays accurate.
///
/// ```dart
/// final sales = FenwickTree<int>(
///   identity: 0,
///   combine: (a, b) => a + b,
///   inverse: (a) => -a,
///   leaves: [4, 9, 2, 7],
/// );
/// sales.query(1, 2); // 11
/// sales[1] = 0;
/// sales.query(0, 3); // 13
/// ```
final class FenwickTree<S> implements RangeTree<S> {
  /// The state of an empty range.
  final S identity;

  /// Joins two states; the order must not matter.
  final S Function(S a, S b) combine;

  /// The state that cancels a state: `combine(a, inverse(a)) == identity`.
  final S Function(S state) inverse;

  // node i, from 1, holds leaves i - lowbit(i) to i - 1; slot 0 is unused
  final List<S> _nodes;
  S _total;

  /// A tree over [leaves], with room to [add] more.
  FenwickTree({
    required this.identity,
    required this.combine,
    required this.inverse,
    Iterable<S> leaves = const [],
  })  : _nodes = [identity, ...leaves],
        _total = identity {
    final nodes = _nodes;
    final count = nodes.length;
    for (var node = 1; node < count; node++) {
      final parent = node + (node & -node);
      if (parent < count) nodes[parent] = combine(nodes[parent], nodes[node]);
    }
    _total = _between(0, count - 1);
  }

  @override
  int get length => _nodes.length - 1;

  @override
  S get total => _total;

  @override
  S operator [](int index) {
    RangeError.checkValidIndex(index, this, 'index', length);
    return _between(index, index + 1);
  }

  @override
  void operator []=(int index, S state) {
    RangeError.checkValidIndex(index, this, 'index', length);
    final change = combine(state, inverse(_between(index, index + 1)));
    final nodes = _nodes;
    final count = nodes.length;
    for (var node = index + 1; node < count; node += node & -node) {
      nodes[node] = combine(nodes[node], change);
    }
    _total = combine(_total, change);
  }

  @override
  void add(S state) {
    final nodes = _nodes;
    final node = nodes.length;
    // the new node covers its own leaf and the nodes ending just before it
    var covered = state;
    final start = node - (node & -node);
    for (var below = node - 1; below > start; below -= below & -below) {
      covered = combine(covered, nodes[below]);
    }
    nodes.add(covered);
    _total = combine(_total, state);
  }

  @override
  S query(int first, int last) {
    RangeError.checkValidRange(first, last + 1, length, 'first', 'last');
    if (first > last) return identity;
    return _between(first, last + 1);
  }

  /// The leaves from [start] up to, not including, [end].
  ///
  /// Both ends walk down until they meet, so the nodes they share are never
  /// added and taken back out.
  S _between(int start, int end) {
    final nodes = _nodes;
    var upTo = end;
    var before = start;
    var kept = identity;
    var removed = identity;
    while (upTo != before) {
      if (upTo > before) {
        kept = combine(kept, nodes[upTo]);
        upTo -= upTo & -upTo;
      } else {
        removed = combine(removed, nodes[before]);
        before -= before & -before;
      }
    }
    return identical(removed, identity)
        ? kept
        : combine(kept, inverse(removed));
  }
}
