// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;
import 'dart:typed_data';

/// An R*-tree: boxes in [dims] dimensions, grouped into nested bounding
/// boxes so a search skips every group that cannot hold a match.
///
/// Each entry is a stored row, named by its chunk's id and its row, with
/// a box. With [points] an entry is one corner (its box has no size);
/// otherwise it is a low and a high corner. Every entry also keeps a
/// small flag for its owner; segments use it to say which diagonal of
/// their box they run along.
///
/// The tree adapts to the data: crowded places get small boxes and empty
/// places none, so nothing needs tuning. Adding and removing take
/// logarithmic time; [load] builds a packed tree from scratch.
final class RTree {
  /// The number of dimensions.
  final int dims;

  /// Whether entries are points.
  final bool points;

  /// The doubles each entry keeps.
  final int stride;

  static const _max = 16;
  static const _min = 6;

  /// How full [load] packs nodes: room for a few more before a split.
  static const _fill = 12;

  _Node _root;

  /// The leaf holding each entry, by chunk id and row.
  final Map<int, _Rows> _leafOf = {};

  /// Scratch space: a grown box, and an entry's corners.
  final Float64List _grown;

  /// Scratch space for splits: the boxes of a full node's entries, the
  /// boxes of the first k and of the rest, and two orders of entries.
  final Float64List _boxes;
  final Float64List _front;
  final Float64List _back;
  final Int32List _order = Int32List(_max + 1);

  /// How many of the children that grow least are weighed by overlap.
  static const _candidates = 4;

  /// Scratch space for choosing a child: the best few so far, by growth.
  final Int32List _picks = Int32List(_candidates);
  final Float64List _growths = Float64List(_candidates);
  final Float64List _margins = Float64List(_candidates);
  final Float64List _volumes = Float64List(_candidates);
  final Int32List _bestOrder = Int32List(_max + 1);
  final Float64List _low;
  final Float64List _high;

  RTree(this.dims, {required this.points})
      : stride = points ? dims : 2 * dims,
        _root = _Node.leaf(dims, points ? dims : 2 * dims),
        _grown = Float64List(2 * dims),
        _boxes = Float64List((_max + 1) * 2 * dims),
        _front = Float64List((_max + 1) * 2 * dims),
        _back = Float64List((_max + 1) * 2 * dims),
        _low = Float64List(dims),
        _high = Float64List(dims);

  /// Whether the tree has no entries.
  bool get isEmpty => _root.count == 0;

  /// Removes every entry.
  void clear() {
    _root = _Node.leaf(dims, stride);
    _leafOf.clear();
  }

  /// Adds row [row] of chunk [segment] with the box from [low] to [high]
  /// ([high] unread for a point), replacing any entry it had.
  void insert(int segment, int row, Float64List low, Float64List high,
      [int flag = 0]) {
    remove(segment, row);
    _insert(segment, row, low, points ? low : high, flag);
  }

  void _insert(
      int segment, int row, Float64List low, Float64List high, int flag) {
    var node = _root;
    while (!node.leaf) {
      node = _chooseChild(node, low, high);
    }
    final leaf = node;
    final i = leaf.count++;
    leaf.segments[i] = segment;
    leaf.rows[i] = row;
    leaf.flags[i] = flag;
    final at = i * stride;
    for (var k = 0; k < dims; k++) {
      leaf.coords[at + k] = low[k];
      if (!points) leaf.coords[at + dims + k] = high[k];
    }
    (_leafOf[segment] ??= _Rows()).put(row, leaf);
    for (_Node? up = leaf; up != null; up = up.parent) {
      up.extend(low, high);
    }
    for (_Node? full = leaf; full != null && full.count > _max;) {
      full = _split(full);
    }
  }

  /// Removes row [row] of chunk [segment], if it is in the tree.
  void remove(int segment, int row) {
    final rows = _leafOf[segment];
    final leaf = rows?.take(row);
    if (leaf == null) return;
    if (rows!.count == 0) _leafOf.remove(segment);
    var i = 0;
    while (leaf.segments[i] != segment || leaf.rows[i] != row) {
      i++;
    }
    leaf.removeEntry(i);
    _condense(leaf);
  }

  /// Takes out nodes left too small, from [leaf] up, and puts their
  /// entries back in.
  void _condense(_Node leaf) {
    final orphans = <_Node>[];
    var node = leaf;
    while (node != _root) {
      final parent = node.parent!;
      if (node.count < _min) {
        parent.removeChild(node);
        orphans.add(node);
      } else {
        node.tighten();
      }
      node = parent;
    }
    _root.tighten();
    while (!_root.leaf && _root.count == 1) {
      _root = _root.children[0]..parent = null;
    }
    if (!_root.leaf && _root.count == 0) _root = _Node.leaf(dims, stride);
    final low = _low;
    final high = _high;
    void putBack(_Node node) {
      if (!node.leaf) {
        for (var c = 0; c < node.count; c++) {
          putBack(node.children[c]);
        }
        return;
      }
      for (var i = 0; i < node.count; i++) {
        node.boxOf(i, low, high);
        final segment = node.segments[i];
        final row = node.rows[i];
        final rows = _leafOf[segment]!;
        rows.take(row);
        _insert(segment, row, low, points ? low : high, node.flags[i]);
      }
    }

    for (final orphan in orphans) {
      putBack(orphan);
    }
  }

  /// The child of [node] that takes the box from [low] to [high] best:
  /// the one that grows least (then whose outline grows least, then the
  /// smallest), except just above the leaves, where of the few that grow
  /// least the one whose grown box overlaps its siblings least wins.
  _Node _chooseChild(_Node node, Float64List low, Float64List high) {
    final children = node.children;
    final n = node.count;
    // a child already holding the box grows by nothing and overlaps its
    // siblings no more: the smallest such child is best
    _Node? holder;
    var holderVolume = double.infinity;
    for (var c = 0; c < n; c++) {
      final box = children[c].box;
      if (!_holds(box, low, high, dims)) continue;
      final volume = _volume(box, dims);
      if (holder == null || volume < holderVolume) {
        holder = children[c];
        holderVolume = volume;
      }
    }
    if (holder != null) return holder;
    // the children by growth, keeping the best few in order
    final picks = _picks;
    final growths = _growths;
    final margins = _margins;
    final volumes = _volumes;
    var kept = 0;
    final grown = _grown;
    final room = children[0].leaf ? _candidates : 1;
    for (var c = 0; c < n; c++) {
      final box = children[c].box;
      for (var k = 0; k < dims; k++) {
        grown[k] = _lower(box[k], low[k]);
        grown[dims + k] = _higher(box[dims + k], high[k]);
      }
      final volume = _volume(box, dims);
      final growth = _volume(grown, dims) - volume;
      final margin = _margin(grown, dims) - _margin(box, dims);
      var at = kept;
      while (at > 0 &&
          (growth < growths[at - 1] ||
              growth == growths[at - 1] &&
                  (margin < margins[at - 1] ||
                      margin == margins[at - 1] && volume < volumes[at - 1]))) {
        at--;
      }
      if (at >= room) continue;
      for (var m = kept < room ? kept : room - 1; m > at; m--) {
        picks[m] = picks[m - 1];
        growths[m] = growths[m - 1];
        margins[m] = margins[m - 1];
        volumes[m] = volumes[m - 1];
      }
      picks[at] = c;
      growths[at] = growth;
      margins[at] = margin;
      volumes[at] = volume;
      if (kept < room) kept++;
    }
    if (kept == 1) return children[picks[0]];
    // of those, the one adding least overlap with its siblings; the order
    // above breaks ties
    var best = picks[0];
    var bestOverlap = double.infinity;
    for (var p = 0; p < kept; p++) {
      final c = picks[p];
      final box = children[c].box;
      for (var k = 0; k < dims; k++) {
        grown[k] = _lower(box[k], low[k]);
        grown[dims + k] = _higher(box[dims + k], high[k]);
      }
      var overlap = 0.0;
      for (var o = 0; o < n; o++) {
        if (o == c) continue;
        final other = children[o].box;
        overlap += _overlap(grown, other, dims) - _overlap(box, other, dims);
      }
      if (overlap < bestOverlap) {
        bestOverlap = overlap;
        best = c;
      }
    }
    return children[best];
  }

  /// Splits [node] in two the R* way: along the axis whose halves have
  /// the least margin, where the halves overlap least. Returns the parent,
  /// which may now be full.
  _Node? _split(_Node node) {
    final n = node.count;
    final width = 2 * dims;
    final boxes = _boxes;
    final scratch = _grown;
    for (var i = 0; i < n; i++) {
      if (node.leaf) {
        node.boxOf(i, scratch, scratch, offset: dims);
      } else {
        scratch.setAll(0, node.children[i].box);
      }
      boxes.setAll(i * width, scratch);
    }
    final order = _order;
    void sortBy(int axis, bool byHigh) {
      final key = byHigh ? dims + axis : axis;
      for (var i = 0; i < n; i++) {
        order[i] = i;
      }
      for (var i = 1; i < n; i++) {
        final item = order[i];
        final value = boxes[item * width + key];
        var j = i - 1;
        while (j >= 0 && boxes[order[j] * width + key] > value) {
          order[j + 1] = order[j];
          j--;
        }
        order[j + 1] = item;
      }
    }

    // the boxes of the first k and of the rest, for each split point k
    final front = _front;
    final back = _back;
    void sweep() {
      for (var j = 0; j < n; j++) {
        final from = order[j] * width;
        final at = j * width;
        for (var k = 0; k < dims; k++) {
          final low = boxes[from + k];
          final high = boxes[from + dims + k];
          front[at + k] = j == 0 ? low : _lower(front[at - width + k], low);
          front[at + dims + k] =
              j == 0 ? high : _higher(front[at - width + dims + k], high);
        }
      }
      for (var j = n - 1; j >= 0; j--) {
        final from = order[j] * width;
        final at = j * width;
        for (var k = 0; k < dims; k++) {
          final low = boxes[from + k];
          final high = boxes[from + dims + k];
          back[at + k] = j == n - 1 ? low : _lower(back[at + width + k], low);
          back[at + dims + k] =
              j == n - 1 ? high : _higher(back[at + width + dims + k], high);
        }
      }
    }

    var bestAxis = 0;
    var bestMargins = double.infinity;
    for (var axis = 0; axis < dims; axis++) {
      var margins = 0.0;
      for (final byHigh in const [false, true]) {
        sortBy(axis, byHigh);
        sweep();
        // the first k entries, and the rest
        for (var k = _min; k <= n - _min; k++) {
          margins += _margin(front, dims, (k - 1) * width) +
              _margin(back, dims, k * width);
        }
      }
      if (margins < bestMargins) {
        bestMargins = margins;
        bestAxis = axis;
      }
    }
    final bestOrder = _bestOrder;
    var bestK = 0;
    var bestOverlap = double.infinity;
    var bestVolume = double.infinity;
    for (final byHigh in const [false, true]) {
      sortBy(bestAxis, byHigh);
      sweep();
      for (var k = _min; k <= n - _min; k++) {
        final a = (k - 1) * width;
        final b = k * width;
        final overlap = _overlap(front, back, dims, a, b);
        final volume = _volume(front, dims, a) + _volume(back, dims, b);
        if (overlap < bestOverlap ||
            overlap == bestOverlap && volume < bestVolume) {
          bestOverlap = overlap;
          bestVolume = volume;
          bestOrder.setRange(0, n, order);
          bestK = k;
        }
      }
    }

    final sibling = node.leaf ? _Node.leaf(dims, stride) : _Node.inner(dims);
    final kept = Int32List.sublistView(bestOrder, 0, bestK);
    final moved = Int32List.sublistView(bestOrder, bestK, n);
    node.regroup(kept, moved, sibling, stride);
    if (sibling.leaf) {
      for (var i = 0; i < sibling.count; i++) {
        _leafOf[sibling.segments[i]]!.put(sibling.rows[i], sibling);
      }
    }
    node.tighten();
    sibling.tighten();
    final parent = node.parent;
    if (parent == null) {
      _root = _Node.inner(dims)
        ..addChild(node)
        ..addChild(sibling)
        ..tighten();
      return null;
    }
    parent.addChild(sibling);
    return parent;
  }

  /// Replaces every entry with the [segments], [rows], [coords] and
  /// [flags] given, packed into full nodes tile by tile.
  void load(
      List<int> segments, List<int> rows, Float64List coords, List<int> flags) {
    clear();
    final n = segments.length;
    if (n == 0) return;
    // the leaves: entries tiled by their centres
    final centres = Float64List(n * dims);
    for (var i = 0; i < n; i++) {
      for (var k = 0; k < dims; k++) {
        final low = coords[i * stride + k];
        final high = points ? low : coords[i * stride + dims + k];
        centres[i * dims + k] = low + (high - low) / 2;
      }
    }
    final (order, bounds) = _tiles(n, centres);
    var level = <_Node>[
      for (var g = 0; g + 1 < bounds.length; g++)
        _Node.leaf(dims, stride)
          ..fill(Int32List.sublistView(order, bounds[g], bounds[g + 1]),
              segments, rows, coords, flags),
    ];
    for (final leaf in level) {
      leaf.tighten();
      for (var i = 0; i < leaf.count; i++) {
        (_leafOf[leaf.segments[i]] ??= _Rows()).put(leaf.rows[i], leaf);
      }
    }
    // the levels above: nodes tiled by the centres of their boxes
    while (level.length > 1) {
      final below = level;
      final middles = Float64List(below.length * dims);
      for (var i = 0; i < below.length; i++) {
        final box = below[i].box;
        for (var k = 0; k < dims; k++) {
          middles[i * dims + k] = box[k] + (box[dims + k] - box[k]) / 2;
        }
      }
      final (order, bounds) = _tiles(below.length, middles);
      level = [
        for (var g = 0; g + 1 < bounds.length; g++)
          _Node.inner(dims)
            ..addAll([
              for (var i = bounds[g]; i < bounds[g + 1]; i++) below[order[i]],
            ])
            ..tighten(),
      ];
    }
    _root = level.single;
  }

  /// Groups items 0 to [n] into nodes, sort-tile-recursive: slabs along
  /// the first axis, each cut into slabs along the next, and so on.
  /// Returns the items in order and where each group starts, plus the
  /// end.
  (Int32List, List<int>) _tiles(int n, Float64List centres) {
    final order = Int32List(n);
    for (var i = 0; i < n; i++) {
      order[i] = i;
    }
    final keys = Float64List(n);
    final bounds = <int>[0];
    void tile(int from, int to, int axis) {
      for (var i = from; i < to; i++) {
        keys[i] = centres[order[i] * dims + axis];
      }
      _sortRange(keys, order, from, to);
      final length = to - from;
      final pages = (length / _fill).ceil();
      if (axis == dims - 1 || pages <= 1) {
        // even groups, so none is left nearly empty
        for (var g = 1; g <= pages; g++) {
          bounds.add(from + length * g ~/ pages);
        }
        return;
      }
      final slabs = math.min(pages, math.pow(pages, 1 / (dims - axis)).ceil());
      for (var j = 0; j < slabs; j++) {
        tile(from + length * j ~/ slabs, from + length * (j + 1) ~/ slabs,
            axis + 1);
      }
    }

    tile(0, n, 0);
    return (order, bounds);
  }

  /// Calls [visit] with each entry whose box meets the box from [low] to
  /// [high], edges included.
  void search(Float64List low, Float64List high, EntryVisitor visit) {
    if (isEmpty) return;
    final stack = <_Node>[_root];
    while (stack.isNotEmpty) {
      final node = stack.removeLast();
      if (!_meets(node.box, 0, dims, low, high, dims)) continue;
      if (!node.leaf) {
        for (var c = 0; c < node.count; c++) {
          stack.add(node.children[c]);
        }
        continue;
      }
      for (var i = 0; i < node.count; i++) {
        final at = i * stride;
        if (_meets(node.coords, at, points ? 0 : dims, low, high, dims)) {
          visit(node.segments[i], node.rows[i], node.coords, at, node.flags[i]);
        }
      }
    }
  }

  /// Calls [visit] with each entry whose box lies within squared
  /// distance [reach] of [at].
  void searchNear(Float64List at, double reach, EntryVisitor visit) {
    if (isEmpty) return;
    final stack = <_Node>[_root];
    while (stack.isNotEmpty) {
      final node = stack.removeLast();
      if (_gap(node.box, 0, dims, at, dims) > reach) continue;
      if (!node.leaf) {
        for (var c = 0; c < node.count; c++) {
          stack.add(node.children[c]);
        }
        continue;
      }
      for (var i = 0; i < node.count; i++) {
        final from = i * stride;
        if (_gap(node.coords, from, points ? 0 : dims, at, dims) <= reach) {
          visit(
              node.segments[i], node.rows[i], node.coords, from, node.flags[i]);
        }
      }
    }
  }

  /// The [count] entries closest to [at], as (chunk id, row, squared
  /// distance), nearest first, plus any further ones exactly as far as
  /// the last, so the caller can break ties.
  ///
  /// Entries [keep] turns down are passed over. [distance] gives an
  /// entry's exact squared distance, which must be
  /// no less than the squared distance to its box. Nodes are opened
  /// nearest first, so the search stops as soon as nothing unopened can
  /// be closer.
  List<(int, int, double)> nearest(Float64List at, int count,
      EntryDistance distance, bool Function(int segment, int row) keep) {
    final found = <(int, int, double)>[];
    if (count == 0 || isEmpty) return found;
    final queue = _Queue()..push(_gap(_root.box, 0, dims, at, dims), _root);
    while (queue.isNotEmpty) {
      final key = queue.topKey;
      if (found.length >= count && key > found.last.$3) break;
      final item = queue.pop();
      if (item is (int, int, double)) {
        found.add(item);
        continue;
      }
      final node = item as _Node;
      if (!node.leaf) {
        for (var c = 0; c < node.count; c++) {
          final child = node.children[c];
          queue.push(_gap(child.box, 0, dims, at, dims), child);
        }
        continue;
      }
      for (var i = 0; i < node.count; i++) {
        if (!keep(node.segments[i], node.rows[i])) continue;
        final d = distance(node.coords, i * stride, node.flags[i]);
        queue.push(d, (node.segments[i], node.rows[i], d));
      }
    }
    return found;
  }

  /// Checks the tree's shape: every box holds just what is under it,
  /// every node but the root holds at least two, the leaves are all as
  /// deep, and every entry is found where the tree says. For tests.
  void verify() {
    var entries = 0;
    int depth(_Node node, int level) {
      if (node != _root && node.count < 2) {
        throw StateError('a node of ${node.count}');
      }
      final low = Float64List(dims);
      final high = Float64List(dims);
      if (node.leaf) {
        for (var i = 0; i < node.count; i++) {
          node.boxOf(i, low, high);
          if (!_meets(node.box, 0, dims, low, low, dims) ||
              !_meets(node.box, 0, dims, high, high, dims)) {
            throw StateError('an entry outside its leaf');
          }
          if (_leafOf[node.segments[i]]?.at(node.rows[i]) != node) {
            throw StateError('an entry the tree cannot find');
          }
          entries++;
        }
        return level;
      }
      int? leaves;
      for (var c = 0; c < node.count; c++) {
        final child = node.children[c];
        if (child.parent != node) throw StateError('a lost parent');
        for (var k = 0; k < dims; k++) {
          low[k] = child.box[k];
          high[k] = child.box[dims + k];
        }
        if (child.count > 0 &&
            (!_meets(node.box, 0, dims, low, low, dims) ||
                !_meets(node.box, 0, dims, high, high, dims))) {
          throw StateError('a child outside its parent');
        }
        final at = depth(child, level + 1);
        if (leaves != null && at != leaves) throw StateError('uneven leaves');
        leaves = at;
      }
      return leaves ?? level;
    }

    // every box fits what it holds exactly, so searches open no more
    // than they must
    void tight(_Node node) {
      final kept = Float64List.fromList(node.box);
      node.tighten();
      for (var k = 0; k < 2 * dims; k++) {
        if (kept[k] != node.box[k]) throw StateError('a loose box');
      }
      if (!node.leaf) {
        for (var c = 0; c < node.count; c++) {
          tight(node.children[c]);
        }
      }
    }

    depth(_root, 0);
    tight(_root);
    final known = _leafOf.values.fold(0, (sum, rows) => sum + rows.count);
    if (known != entries) throw StateError('$known known, $entries held');
  }
}

/// Visits an entry: its chunk id and row, and its corners at [at] in
/// [coords] (the low corner, then the high corner unless a point).
typedef EntryVisitor = void Function(
    int segment, int row, Float64List coords, int at, int flag);

/// An entry's exact squared distance from its corners at [at] in [coords].
typedef EntryDistance = double Function(Float64List coords, int at, int flag);

/// Whether the box at [box] in [boxes] (its high corner [highAt] past its
/// low one, 0 for a point) meets the box from [low] to [high].
bool _meets(Float64List boxes, int box, int highAt, Float64List low,
    Float64List high, int dims) {
  for (var k = 0; k < dims; k++) {
    if (boxes[box + k] > high[k] || boxes[box + highAt + k] < low[k]) {
      return false;
    }
  }
  return true;
}

/// The squared distance from [at] to the box at [box] in [boxes].
double _gap(Float64List boxes, int box, int highAt, Float64List at, int dims) {
  var sum = 0.0;
  for (var k = 0; k < dims; k++) {
    final low = boxes[box + k];
    final high = boxes[box + highAt + k];
    final p = at[k];
    final d = p < low
        ? low - p
        : p > high
            ? p - high
            : 0.0;
    sum += d * d;
  }
  return sum;
}

/// Whether [box] holds the box from [low] to [high].
bool _holds(Float64List box, Float64List low, Float64List high, int dims) {
  for (var k = 0; k < dims; k++) {
    if (box[k] > low[k] || box[dims + k] < high[k]) return false;
  }
  return true;
}

double _volume(Float64List box, int dims, [int at = 0]) {
  var volume = 1.0;
  for (var k = 0; k < dims; k++) {
    final side = box[at + dims + k] - box[at + k];
    if (!(side > 0)) return 0;
    volume *= side;
  }
  return volume;
}

double _margin(Float64List box, int dims, [int at = 0]) {
  var margin = 0.0;
  for (var k = 0; k < dims; k++) {
    final side = box[at + dims + k] - box[at + k];
    if (side > 0) margin += side;
  }
  return margin;
}

double _overlap(Float64List a, Float64List b, int dims,
    [int atA = 0, int atB = 0]) {
  var volume = 1.0;
  for (var k = 0; k < dims; k++) {
    final side = _lower(a[atA + dims + k], b[atB + dims + k]) -
        _higher(a[atA + k], b[atB + k]);
    if (!(side > 0)) return 0;
    volume *= side;
  }
  return volume;
}

/// A node: a leaf of entries or an inner node of children, with the box
/// holding them all (low corner, then high corner).
final class _Node {
  final bool leaf;
  final int dims;
  int count = 0;
  final Float64List box;
  _Node? parent;

  // inner nodes
  final List<_Node> children;

  // leaves
  final Int32List segments;
  final Int32List rows;
  final Uint8List flags;
  final Float64List coords;
  final int stride;

  _Node.leaf(this.dims, this.stride)
      : leaf = true,
        box = _emptyBox(dims),
        children = const [],
        segments = Int32List(RTree._max + 1),
        rows = Int32List(RTree._max + 1),
        flags = Uint8List(RTree._max + 1),
        coords = Float64List((RTree._max + 1) * stride);

  _Node.inner(this.dims)
      : leaf = false,
        box = _emptyBox(dims),
        children = [],
        segments = Int32List(0),
        rows = Int32List(0),
        flags = Uint8List(0),
        coords = Float64List(0),
        stride = 0;

  static Float64List _emptyBox(int dims) => Float64List(2 * dims)
    ..fillRange(0, dims, double.infinity)
    ..fillRange(dims, 2 * dims, double.negativeInfinity);

  /// Writes entry [i]'s low corner to [low] and high corner to [high] (at
  /// [offset] in it).
  void boxOf(int i, Float64List low, Float64List high, {int offset = 0}) {
    final at = i * stride;
    final highAt = stride == dims ? at : at + dims;
    for (var k = 0; k < dims; k++) {
      low[k] = coords[at + k];
      high[offset + k] = coords[highAt + k];
    }
  }

  void extend(Float64List low, Float64List high) {
    for (var k = 0; k < dims; k++) {
      if (low[k] < box[k]) box[k] = low[k];
      if (high[k] > box[dims + k]) box[dims + k] = high[k];
    }
  }

  /// Shrinks the box to just what the node holds.
  void tighten() {
    box
      ..fillRange(0, dims, double.infinity)
      ..fillRange(dims, 2 * dims, double.negativeInfinity);
    if (leaf) {
      final highAt = stride == dims ? 0 : dims;
      for (var i = 0; i < count; i++) {
        final at = i * stride;
        for (var k = 0; k < dims; k++) {
          final low = coords[at + k];
          final high = coords[at + highAt + k];
          if (low < box[k]) box[k] = low;
          if (high > box[dims + k]) box[dims + k] = high;
        }
      }
      return;
    }
    for (var c = 0; c < count; c++) {
      final child = children[c].box;
      for (var k = 0; k < dims; k++) {
        if (child[k] < box[k]) box[k] = child[k];
        if (child[dims + k] > box[dims + k]) box[dims + k] = child[dims + k];
      }
    }
  }

  void addChild(_Node child) {
    children.add(child);
    child.parent = this;
    count++;
  }

  void addAll(List<_Node> nodes) {
    for (final node in nodes) {
      addChild(node);
    }
  }

  void removeChild(_Node child) {
    children.remove(child);
    count--;
  }

  /// Takes out entry [i], moving the last into its place.
  void removeEntry(int i) {
    final last = --count;
    segments[i] = segments[last];
    rows[i] = rows[last];
    flags[i] = flags[last];
    coords.setRange(i * stride, (i + 1) * stride, coords, last * stride);
  }

  /// Fills this leaf with entries [group] of the lists given.
  void fill(List<int> group, List<int> segments, List<int> rows,
      Float64List coords, List<int> flags) {
    for (final from in group) {
      final i = count++;
      this.segments[i] = segments[from];
      this.rows[i] = rows[from];
      this.flags[i] = flags[from];
      this.coords.setRange(i * stride, (i + 1) * stride, coords, from * stride);
    }
  }

  /// Keeps the entries or children numbered [kept], in that order, and
  /// moves those numbered [moved] to [sibling].
  void regroup(List<int> kept, List<int> moved, _Node sibling, int stride) {
    if (!leaf) {
      final all = List.of(children);
      children.clear();
      count = 0;
      for (final i in kept) {
        addChild(all[i]);
      }
      for (final i in moved) {
        sibling.addChild(all[i]);
      }
      return;
    }
    final oldSegments = Int32List.fromList(segments);
    final oldRows = Int32List.fromList(rows);
    final oldFlags = Uint8List.fromList(flags);
    final oldCoords = Float64List.fromList(coords);
    count = 0;
    fill(kept, oldSegments, oldRows, oldCoords, oldFlags);
    sibling.fill(moved, oldSegments, oldRows, oldCoords, oldFlags);
  }
}

/// The leaf holding each row of one chunk.
final class _Rows {
  List<_Node?> _leaves = List.filled(16, null);
  int count = 0;

  _Node? at(int row) => row < _leaves.length ? _leaves[row] : null;

  void put(int row, _Node leaf) {
    if (row >= _leaves.length) {
      var size = _leaves.length * 2;
      while (size <= row) {
        size *= 2;
      }
      _leaves = List.of(_leaves)..length = size;
    }
    if (_leaves[row] == null) count++;
    _leaves[row] = leaf;
  }

  /// Forgets [row], returning its leaf.
  _Node? take(int row) {
    final leaf = at(row);
    if (leaf != null) {
      _leaves[row] = null;
      count--;
    }
    return leaf;
  }
}

/// A queue of nodes and entries, smallest distance first.
final class _Queue {
  final List<double> _keys = [];
  final List<Object> _items = [];

  bool get isNotEmpty => _keys.isNotEmpty;

  double get topKey => _keys[0];

  void push(double key, Object item) {
    var i = _keys.length;
    _keys.add(key);
    _items.add(item);
    while (i > 0) {
      final up = (i - 1) >> 1;
      if (_keys[up] <= key) break;
      _keys[i] = _keys[up];
      _items[i] = _items[up];
      i = up;
    }
    _keys[i] = key;
    _items[i] = item;
  }

  Object pop() {
    final top = _items[0];
    final lastKey = _keys.removeLast();
    final lastItem = _items.removeLast();
    final n = _keys.length;
    if (n > 0) {
      var i = 0;
      while (true) {
        var child = 2 * i + 1;
        if (child >= n) break;
        if (child + 1 < n && _keys[child + 1] < _keys[child]) child++;
        if (_keys[child] >= lastKey) break;
        _keys[i] = _keys[child];
        _items[i] = _items[child];
        i = child;
      }
      _keys[i] = lastKey;
      _items[i] = lastItem;
    }
    return top;
  }
}

/// Sorts [keys] from [from] to [to], moving [items] alongside.
void _sortRange(Float64List keys, Int32List items, int from, int to) {
  while (to - from > 24) {
    final a = keys[from];
    final b = keys[from + ((to - from) >> 1)];
    final c = keys[to - 1];
    final pivot =
        a < b ? (b < c ? b : (a < c ? c : a)) : (a < c ? a : (b < c ? c : b));
    var i = from;
    var j = to - 1;
    while (i <= j) {
      while (keys[i] < pivot) {
        i++;
      }
      while (keys[j] > pivot) {
        j--;
      }
      if (i <= j) {
        final key = keys[i];
        keys[i] = keys[j];
        keys[j] = key;
        final item = items[i];
        items[i] = items[j];
        items[j] = item;
        i++;
        j--;
      }
    }
    // the smaller side by recursion, the larger by looping
    if (j + 1 - from < to - i) {
      _sortRange(keys, items, from, j + 1);
      from = i;
    } else {
      _sortRange(keys, items, i, to);
      to = j + 1;
    }
  }
  for (var i = from + 1; i < to; i++) {
    final key = keys[i];
    final item = items[i];
    var j = i - 1;
    while (j >= from && keys[j] > key) {
      keys[j + 1] = keys[j];
      items[j + 1] = items[j];
      j--;
    }
    keys[j + 1] = key;
    items[j + 1] = item;
  }
}

/// The smaller of two doubles, without the NaN checks of `min`: the
/// tree holds no NaN.
@pragma('vm:prefer-inline')
double _lower(double a, double b) => a < b ? a : b;

/// The larger of two doubles; see [_lower].
@pragma('vm:prefer-inline')
double _higher(double a, double b) => a > b ? a : b;
