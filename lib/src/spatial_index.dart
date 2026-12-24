// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;
import 'dart:typed_data';

import 'data_frame.dart';
import 'expr.dart';
import 'rtree.dart';

/// Finding rows by position: points on a map, a screen or a game board,
/// boxes such as plots of land or screen regions, and line segments such
/// as roads or walls.
extension FrameSpatial on DataFrame {
  /// Returns an index over the points given by [coordinates], one column
  /// or expression per dimension, kept current as rows are added, deleted
  /// and edited. Asking again with the same coordinates returns the same
  /// index.
  ///
  /// ```dart
  /// final byPlace = shops.pointIndex([east, north]);
  /// byPlace.nearest([1200, 800], 5);          // the 5 closest shops
  /// byPlace.within([0, 0], [2000, 1000]);     // every shop in a box
  /// ```
  ///
  /// Points sit in an R-tree, which groups nearby points into nested
  /// boxes. It adapts to the data, crowded or sparse, so nothing needs
  /// tuning; adding, deleting and moving a point take logarithmic time.
  /// Any number of dimensions works, though past about ten a search
  /// visits most of the tree.
  ///
  /// Distances are straight lines in the units of the coordinates.
  /// Latitude and longitude work over a city, where the earth is nearly
  /// flat; over larger areas, index projected coordinates such as metres.
  /// Rows missing a coordinate, or holding NaN or infinity, are not
  /// indexed.
  PointIndex pointIndex(List<Expr<num?>> coordinates) {
    _check(this, coordinates);
    for (final index in spatialIndexes) {
      if (index is PointIndex && _same(index.coordinates, coordinates)) {
        return index;
      }
    }
    final index = PointIndex._(this, coordinates);
    spatialIndexes.add(index);
    return index;
  }

  /// Returns an index over boxes, each given by two opposite corners
  /// [corner] and [opposite] (one column or expression per dimension, in
  /// either order), kept current as rows are added, deleted and edited.
  /// Asking again with the same corners returns the same index.
  ///
  /// ```dart
  /// final byPlot = plots.boxIndex([west, south], [east, north]);
  /// byPlot.containing([120, 80]);              // the plots holding a point
  /// byPlot.overlapping([0, 0], [500, 500]);    // plots touching an area
  /// ```
  ///
  /// Boxes sit in an R-tree, as with [pointIndex]. Rows missing a corner
  /// value, or holding NaN or infinity, are not indexed.
  BoxIndex boxIndex(List<Expr<num?>> corner, List<Expr<num?>> opposite) {
    _check(this, corner);
    _check(this, opposite);
    if (corner.length != opposite.length) {
      throw ArgumentError.value(opposite, 'opposite',
          'Must have one value for each of the ${corner.length} dimensions');
    }
    for (final index in spatialIndexes) {
      if (index is BoxIndex &&
          _same(index.corner, corner) &&
          _same(index.opposite, opposite)) {
        return index;
      }
    }
    final index = BoxIndex._(this, corner, opposite);
    spatialIndexes.add(index);
    return index;
  }

  /// Returns an index over flat line segments from ([from]) to ([to]),
  /// each an x and a y, kept current as rows are added, deleted and
  /// edited. Asking again with the same ends returns the same index.
  ///
  /// ```dart
  /// final byRoad = roads.segmentIndex([x1, y1], [x2, y2]);
  /// byRoad.crossing([0, 0], [100, 40]);   // the roads a path crosses
  /// byRoad.nearest([50, 50], 1);          // the closest road
  /// ```
  ///
  /// Segments sit in an R-tree by the boxes around them; every answer is
  /// then checked against the segment itself. Rows missing an end value,
  /// or holding NaN or infinity, are not indexed.
  SegmentIndex segmentIndex(List<Expr<num?>> from, List<Expr<num?>> to) {
    for (final (name, ends) in [('from', from), ('to', to)]) {
      if (ends.length != 2) {
        throw ArgumentError.value(ends, name, 'Must be an x and a y');
      }
      _check(this, ends);
    }
    for (final index in spatialIndexes) {
      if (index is SegmentIndex &&
          _same(index.from, from) &&
          _same(index.to, to)) {
        return index;
      }
    }
    final index = SegmentIndex._(this, from, to);
    spatialIndexes.add(index);
    return index;
  }

  /// Returns an index over the points ([x], [y]) in a grid of square
  /// cells [cell] wide, kept current as rows are added, deleted and
  /// edited. Asking again with the same columns and [cell] returns the
  /// same index.
  ///
  /// ```dart
  /// final byTile = units.gridIndex(x, y, cell: 32);
  /// byTile.near([400, 300], 64);      // every unit within 64 of a point
  /// ```
  ///
  /// A grid trades tuning for speed on one kind of data: points spread
  /// fairly evenly that move all the time, such as units in a game.
  /// Adding a point costs the same however many there are, but the cell
  /// size must suit the data: about the size of a typical search. Much
  /// smaller and searches visit many empty cells; much larger, or points
  /// crowded into a few cells, and they check many points per cell. For
  /// anything else, [pointIndex] needs no tuning.
  GridIndex gridIndex(Expr<num?> x, Expr<num?> y, {required double cell}) {
    if (!(cell > 0) || !cell.isFinite) {
      throw ArgumentError.value(cell, 'cell', 'Must be a positive size');
    }
    _check(this, [x, y]);
    for (final index in spatialIndexes) {
      if (index is GridIndex &&
          index.x == x &&
          index.y == y &&
          index.cell == cell) {
        return index;
      }
    }
    final index = GridIndex._(this, x, y, cell);
    spatialIndexes.add(index);
    return index;
  }
}

void _check(DataFrame frame, List<Expr<num?>> coordinates) {
  if (coordinates.isEmpty) {
    throw ArgumentError.value(
        coordinates, 'coordinates', 'Must have at least one dimension');
  }
  for (final coordinate in coordinates) {
    coordinate.validate(frame.schema);
  }
}

bool _same(List<Expr<num?>> a, List<Expr<num?>> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Rows found by position, kept current as the table changes: a
/// [PointIndex], [BoxIndex], [SegmentIndex] or [GridIndex].
///
/// Every answer is a zero-copy [DataFrameView] of live rows. Answers in
/// an area come in table order; answers by distance come nearest first,
/// with rows at the same distance in table order.
abstract base class SpatialIndex {
  final DataFrame _frame;
  int _layout = -1;

  SpatialIndex._(this._frame);

  /// The columns and expressions this index reads.
  List<Expr<num?>> get _sources;

  /// Puts in stored [row] of [chunk], if it has a place.
  void _insert(FrameSegment chunk, int row);

  /// Takes out stored [row] of [chunk], if it is in.
  void _remove(FrameSegment chunk, int row);

  /// Builds the index again from every live row.
  void _rebuild();

  /// Stops keeping this index current.
  void drop() => _frame.spatialIndexes.remove(this);

  /// Brings the index up to date before a query.
  void _refresh() {
    _frame.flushPending();
    if (_layout == _frame.layout) return;
    _rebuild();
    _layout = _frame.layout;
  }

  /// Calls [visit] with each live stored row, in table order.
  void _forEachLive(void Function(FrameSegment chunk, int row) visit) {
    for (final chunk in _frame.chunks) {
      final deleted = _frame.deleted[chunk.id];
      for (var row = 0; row < chunk.length; row++) {
        if (deleted != null && deleted[row]) continue;
        visit(chunk, row);
      }
    }
  }

  /// Whether stored [row] of chunk [segment] is still live: a guard for
  /// rows deleted without passing through the index.
  bool _live(int segment, int row) =>
      _frame.segmentOrNull(segment) != null &&
      !(_frame.deleted[segment]?[row] ?? false);

  /// Reads [sources] at stored [row] of [chunk] into [into] from
  /// [offset], returning false if any is missing, NaN or infinite.
  static bool _read(
      List<Expr<num?>> sources, FrameSegment chunk, int row, Float64List into,
      [int offset = 0]) {
    for (var k = 0; k < sources.length; k++) {
      final value = sources[k].valueAt(chunk, row);
      if (value == null) return false;
      final d = (value as num).toDouble();
      if (!d.isFinite) return false;
      into[offset + k] = d;
    }
    return true;
  }

  /// [values] as doubles, checked to have [dims] of them.
  static Float64List _query(List<num> values, int dims, String name) {
    if (values.length != dims) {
      throw ArgumentError.value(
          values, name, 'Must have one value for each of the $dims dimensions');
    }
    return Float64List.fromList([for (final v in values) v.toDouble()]);
  }

  /// The box with corners [a] and [b], as its low and high corners.
  static (Float64List, Float64List) _box(Float64List a, Float64List b) {
    final low = Float64List(a.length);
    final high = Float64List(a.length);
    for (var k = 0; k < a.length; k++) {
      low[k] = math.min(a[k], b[k]);
      high[k] = math.max(a[k], b[k]);
    }
    return (low, high);
  }

  /// Meant for use inside Vectored; it may change between versions.
  void onChunkAdded(FrameSegment chunk) {
    if (_layout != _frame.layout) return;
    for (var row = 0; row < chunk.length; row++) {
      _insert(chunk, row);
    }
  }

  /// Takes out stored [row] of [chunk], before it is deleted or edited.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onRowLeaving(FrameSegment chunk, int row) {
    if (_layout == _frame.layout) _remove(chunk, row);
  }

  /// Puts in stored [row] of [chunk], after it is restored or edited.
  ///
  /// Meant for use inside Vectored; it may change between versions.
  void onRowArrived(FrameSegment chunk, int row) {
    if (_layout == _frame.layout) _insert(chunk, row);
  }

  /// Whether this index reads [column].
  ///
  /// Meant for use inside Vectored; it may change between versions.
  bool uses(String column) => _sources.any((source) => source.uses(column));

  void _sortHits(List<_Hit> hits, {required bool byDistance}) {
    final positions = <int, int>{};
    int position(int segment) =>
        positions[segment] ??= _frame.chunkPosition(segment);
    hits.sort((a, b) {
      if (byDistance) {
        final order = a.distance.compareTo(b.distance);
        if (order != 0) return order;
      }
      final chunks = position(a.segment).compareTo(position(b.segment));
      return chunks != 0 ? chunks : a.row.compareTo(b.row);
    });
  }

  DataFrameView _view(List<_Hit> hits, {required bool byDistance, int? count}) {
    _sortHits(hits, byDistance: byDistance);
    if (count != null && hits.length > count) hits.length = count;
    return buildView(_frame, _frame.schema, [
      for (final hit in hits) RowPointer(_frame.segment(hit.segment), hit.row),
    ]);
  }
}

/// The shared work of the indexes kept in an R-tree.
abstract base class _TreeIndex extends SpatialIndex {
  final RTree _tree;

  /// Scratch space for one row's corners.
  final Float64List _low;
  final Float64List _high;

  _TreeIndex._(super.frame, int dims, {required bool points})
      : _tree = RTree(dims, points: points),
        _low = Float64List(dims),
        _high = Float64List(dims),
        super._();

  int get _dims => _low.length;

  /// Reads stored [row] of [chunk] into [_low] and [_high], returning its
  /// flag, or -1 if it has no place.
  int _place(FrameSegment chunk, int row);

  /// The exact squared distance from [at] to the entry at [offset] in
  /// [coords].
  double _distance(Float64List at, Float64List coords, int offset, int flag);

  @override
  void _insert(FrameSegment chunk, int row) {
    final flag = _place(chunk, row);
    if (flag >= 0) _tree.insert(chunk.id, row, _low, _high, flag);
  }

  @override
  void _remove(FrameSegment chunk, int row) => _tree.remove(chunk.id, row);

  @override
  void _rebuild() {
    final segments = <int>[];
    final rows = <int>[];
    final flags = <int>[];
    final coords = <double>[];
    _forEachLive((chunk, row) {
      final flag = _place(chunk, row);
      if (flag < 0) return;
      segments.add(chunk.id);
      rows.add(row);
      flags.add(flag);
      coords.addAll(_low);
      if (!_tree.points) coords.addAll(_high);
    });
    _tree.load(segments, rows, Float64List.fromList(coords), flags);
  }

  /// Every live row within [radius] of [at], nearest first.
  DataFrameView _near(List<num> at, num radius) {
    _refresh();
    final point = SpatialIndex._query(at, _dims, 'at');
    final hits = <_Hit>[];
    if (radius >= 0) {
      final reach = radius.toDouble() * radius.toDouble();
      _tree.searchNear(point, reach, (segment, row, coords, offset, flag) {
        if (!_live(segment, row)) return;
        final distance = _distance(point, coords, offset, flag);
        if (distance <= reach) hits.add(_Hit(segment, row, distance));
      });
    }
    return _view(hits, byDistance: true);
  }

  /// The [count] live rows closest to [at], nearest first.
  DataFrameView _nearest(List<num> at, int count) {
    RangeError.checkNotNegative(count, 'count');
    _refresh();
    final point = SpatialIndex._query(at, _dims, 'at');
    final found = _tree.nearest(
        point,
        count,
        (coords, offset, flag) => _distance(point, coords, offset, flag),
        _live);
    return _view([for (final (s, r, d) in found) _Hit(s, r, d)],
        byDistance: true, count: count);
  }

  /// Every live row whose box meets the box with corners [corner] and
  /// [opposite] and which [exact] accepts, in table order.
  DataFrameView _area(List<num> corner, List<num> opposite,
      [bool Function(Float64List coords, int offset, int flag, Float64List low,
              Float64List high)?
          exact]) {
    _refresh();
    final (low, high) = SpatialIndex._box(
        SpatialIndex._query(corner, _dims, 'corner'),
        SpatialIndex._query(opposite, _dims, 'opposite'));
    final hits = <_Hit>[];
    _tree.search(low, high, (segment, row, coords, offset, flag) {
      if (!_live(segment, row)) return;
      if (exact != null && !exact(coords, offset, flag, low, high)) return;
      hits.add(_Hit(segment, row, 0));
    });
    return _view(hits, byDistance: false);
  }
}

/// Points found by position, kept current as the table changes; see
/// [FrameSpatial.pointIndex].
final class PointIndex extends _TreeIndex {
  /// The point's coordinates, one per dimension.
  final List<Expr<num?>> coordinates;

  PointIndex._(DataFrame frame, List<Expr<num?>> coordinates)
      : coordinates = List.unmodifiable(coordinates),
        super._(frame, coordinates.length, points: true);

  @override
  List<Expr<num?>> get _sources => coordinates;

  @override
  int _place(FrameSegment chunk, int row) =>
      SpatialIndex._read(coordinates, chunk, row, _low) ? 0 : -1;

  @override
  double _distance(Float64List at, Float64List coords, int offset, int flag) {
    var sum = 0.0;
    for (var k = 0; k < at.length; k++) {
      final d = coords[offset + k] - at[k];
      sum += d * d;
    }
    return sum;
  }

  /// Every row whose point lies in the box with corners [corner] and
  /// [opposite], edges included, in table order.
  DataFrameView within(List<num> corner, List<num> opposite) =>
      _area(corner, opposite);

  /// Every row whose point lies within [radius] of [at], nearest first.
  DataFrameView near(List<num> at, num radius) => _near(at, radius);

  /// The [count] rows closest to [at], nearest first.
  ///
  /// The search opens the tree's boxes nearest first and stops as soon as
  /// no unopened box can hold anything closer.
  DataFrameView nearest(List<num> at, int count) => _nearest(at, count);
}

/// Boxes found by position, kept current as the table changes; see
/// [FrameSpatial.boxIndex].
final class BoxIndex extends _TreeIndex {
  /// One corner of each box, one value per dimension.
  final List<Expr<num?>> corner;

  /// The opposite corner.
  final List<Expr<num?>> opposite;

  BoxIndex._(
      DataFrame frame, List<Expr<num?>> corner, List<Expr<num?>> opposite)
      : corner = List.unmodifiable(corner),
        opposite = List.unmodifiable(opposite),
        super._(frame, corner.length, points: false);

  @override
  List<Expr<num?>> get _sources => [...corner, ...opposite];

  @override
  int _place(FrameSegment chunk, int row) {
    if (!SpatialIndex._read(corner, chunk, row, _low) ||
        !SpatialIndex._read(opposite, chunk, row, _high)) {
      return -1;
    }
    for (var k = 0; k < _dims; k++) {
      if (_low[k] > _high[k]) {
        final swap = _low[k];
        _low[k] = _high[k];
        _high[k] = swap;
      }
    }
    return 0;
  }

  @override
  double _distance(Float64List at, Float64List coords, int offset, int flag) {
    final dims = at.length;
    var sum = 0.0;
    for (var k = 0; k < dims; k++) {
      final p = at[k];
      final low = coords[offset + k];
      final high = coords[offset + dims + k];
      final d = p < low
          ? low - p
          : p > high
              ? p - high
              : 0.0;
      sum += d * d;
    }
    return sum;
  }

  /// Every row whose box meets the box with corners [corner] and
  /// [opposite], edges included, in table order.
  DataFrameView overlapping(List<num> corner, List<num> opposite) =>
      _area(corner, opposite);

  /// Every row whose box holds the point [at], edges included, in table
  /// order.
  DataFrameView containing(List<num> at) => _area(at, at);

  /// Every row whose box comes within [radius] of [at], nearest first; a
  /// box holding [at] is at distance 0.
  DataFrameView near(List<num> at, num radius) => _near(at, radius);

  /// The [count] rows whose boxes come closest to [at], nearest first; a
  /// box holding [at] is at distance 0.
  DataFrameView nearest(List<num> at, int count) => _nearest(at, count);
}

/// Line segments found by position, kept current as the table changes;
/// see [FrameSpatial.segmentIndex].
final class SegmentIndex extends _TreeIndex {
  /// One end of each segment: an x and a y.
  final List<Expr<num?>> from;

  /// The other end.
  final List<Expr<num?>> to;

  /// Scratch space for one row's ends.
  final Float64List _ends = Float64List(4);

  SegmentIndex._(DataFrame frame, List<Expr<num?>> from, List<Expr<num?>> to)
      : from = List.unmodifiable(from),
        to = List.unmodifiable(to),
        super._(frame, 2, points: false);

  @override
  List<Expr<num?>> get _sources => [...from, ...to];

  /// A segment is kept as its box and which diagonal it runs along: 0
  /// from the low corner to the high one, 1 from top left to bottom
  /// right.
  @override
  int _place(FrameSegment chunk, int row) {
    if (!SpatialIndex._read(from, chunk, row, _ends) ||
        !SpatialIndex._read(to, chunk, row, _ends, 2)) {
      return -1;
    }
    final (ax, ay, bx, by) = (_ends[0], _ends[1], _ends[2], _ends[3]);
    _low[0] = math.min(ax, bx);
    _low[1] = math.min(ay, by);
    _high[0] = math.max(ax, bx);
    _high[1] = math.max(ay, by);
    // kept one way, left end first (lower end first on a tie), so the
    // answers never depend on which end a row names first: rising or
    // falling from there
    final flip = ax > bx || ax == bx && ay > by;
    return (flip ? ay >= by : ay <= by) ? 0 : 1;
  }

  /// The ends of the segment at [offset] in [coords].
  static (double, double, double, double) _endsOf(
      Float64List coords, int offset, int flag) {
    final x0 = coords[offset];
    final y0 = coords[offset + 1];
    final x1 = coords[offset + 2];
    final y1 = coords[offset + 3];
    return flag == 0 ? (x0, y0, x1, y1) : (x0, y1, x1, y0);
  }

  @override
  double _distance(Float64List at, Float64List coords, int offset, int flag) {
    final (ax, ay, bx, by) = _endsOf(coords, offset, flag);
    final line = _segmentGap(ax, ay, bx, by, at[0], at[1]);
    // never below the distance to the box, which rounding could make it
    var box = 0.0;
    for (var k = 0; k < 2; k++) {
      final p = at[k];
      final low = coords[offset + k];
      final high = coords[offset + 2 + k];
      final d = p < low
          ? low - p
          : p > high
              ? p - high
              : 0.0;
      box += d * d;
    }
    return math.max(line, box);
  }

  /// Every row whose segment crosses or touches the segment from [start]
  /// to [end], in table order.
  DataFrameView crossing(List<num> start, List<num> end) {
    final s = SpatialIndex._query(start, 2, 'start');
    final e = SpatialIndex._query(end, 2, 'end');
    return _area(start, end, (coords, offset, flag, low, high) {
      final (ax, ay, bx, by) = _endsOf(coords, offset, flag);
      return _segmentsMeet(ax, ay, bx, by, s[0], s[1], e[0], e[1]);
    });
  }

  /// Every row with any part of its segment in the box with corners
  /// [corner] and [opposite], edges included, in table order.
  DataFrameView overlapping(List<num> corner, List<num> opposite) =>
      _area(corner, opposite, (coords, offset, flag, low, high) {
        final (ax, ay, bx, by) = _endsOf(coords, offset, flag);
        return _segmentMeetsBox(ax, ay, bx, by, low, high);
      });

  /// Every row whose segment comes within [radius] of [at], nearest
  /// first.
  DataFrameView near(List<num> at, num radius) => _near(at, radius);

  /// The [count] rows whose segments come closest to [at], nearest first.
  DataFrameView nearest(List<num> at, int count) => _nearest(at, count);
}

/// The squared distance from p to the segment a–b, the same whichever
/// end comes first: to the nearer end, or straight across to the line.
double _segmentGap(
    double ax, double ay, double bx, double by, double px, double py) {
  final dx = bx - ax;
  final dy = by - ay;
  if ((px - ax) * dx + (py - ay) * dy <= 0) {
    return (px - ax) * (px - ax) + (py - ay) * (py - ay);
  }
  if ((px - bx) * dx + (py - by) * dy >= 0) {
    return (px - bx) * (px - bx) + (py - by) * (py - by);
  }
  final cross = dx * (py - ay) - dy * (px - ax);
  return cross * cross / (dx * dx + dy * dy);
}

/// Which side of the line through a and b the point c is on: positive to
/// the left, negative to the right, 0 on it.
double _turn(
        double ax, double ay, double bx, double by, double cx, double cy) =>
    (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);

/// Whether c, on the line through a and b, lies between them.
bool _between(
        double ax, double ay, double bx, double by, double cx, double cy) =>
    cx >= math.min(ax, bx) &&
    cx <= math.max(ax, bx) &&
    cy >= math.min(ay, by) &&
    cy <= math.max(ay, by);

/// Whether the segments a–b and c–d cross or touch.
bool _segmentsMeet(double ax, double ay, double bx, double by, double cx,
    double cy, double dx, double dy) {
  final d1 = _turn(cx, cy, dx, dy, ax, ay);
  final d2 = _turn(cx, cy, dx, dy, bx, by);
  final d3 = _turn(ax, ay, bx, by, cx, cy);
  final d4 = _turn(ax, ay, bx, by, dx, dy);
  if ((d1 > 0 && d2 < 0 || d1 < 0 && d2 > 0) &&
      (d3 > 0 && d4 < 0 || d3 < 0 && d4 > 0)) {
    return true;
  }
  return d1 == 0 && _between(cx, cy, dx, dy, ax, ay) ||
      d2 == 0 && _between(cx, cy, dx, dy, bx, by) ||
      d3 == 0 && _between(ax, ay, bx, by, cx, cy) ||
      d4 == 0 && _between(ax, ay, bx, by, dx, dy);
}

/// Whether any part of the segment a–b lies in the box from [low] to
/// [high], by clipping the segment to the box.
bool _segmentMeetsBox(double ax, double ay, double bx, double by,
    Float64List low, Float64List high) {
  var enter = 0.0;
  var leave = 1.0;
  final dx = bx - ax;
  final dy = by - ay;
  for (final (p, q) in [
    (-dx, ax - low[0]),
    (dx, high[0] - ax),
    (-dy, ay - low[1]),
    (dy, high[1] - ay),
  ]) {
    if (p == 0) {
      if (q < 0) return false;
      continue;
    }
    final t = q / p;
    if (p < 0) {
      if (t > leave) return false;
      if (t > enter) enter = t;
    } else {
      if (t < enter) return false;
      if (t < leave) leave = t;
    }
  }
  return true;
}

/// Points found by position in a grid, kept current as the table changes;
/// see [FrameSpatial.gridIndex].
final class GridIndex extends SpatialIndex {
  /// The point's coordinates.
  final Expr<num?> x;
  final Expr<num?> y;

  /// The width of each grid cell.
  final double cell;

  final Map<int, _Cell> _cells = {};

  GridIndex._(super.frame, this.x, this.y, this.cell) : super._();

  @override
  List<Expr<num?>> get _sources => [x, y];

  /// Every row whose point lies in the box with corners [corner] and
  /// [opposite], edges included, in table order.
  DataFrameView within(List<num> corner, List<num> opposite) {
    _refresh();
    final (low, high) = SpatialIndex._box(
        SpatialIndex._query(corner, 2, 'corner'),
        SpatialIndex._query(opposite, 2, 'opposite'));
    final hits = <_Hit>[];
    _scanBox(low[0], low[1], high[0], high[1], (segment, row, px, py) {
      hits.add(_Hit(segment, row, 0));
    });
    return _view(hits, byDistance: false);
  }

  /// Every row whose point lies within [radius] of [at], nearest first.
  DataFrameView near(List<num> at, num radius) {
    _refresh();
    final point = SpatialIndex._query(at, 2, 'at');
    final cx = point[0];
    final cy = point[1];
    final r = radius.toDouble();
    final limit = r * r;
    final hits = <_Hit>[];
    _scanBox(cx - r, cy - r, cx + r, cy + r, (segment, row, qx, qy) {
      final dx = qx - cx;
      final dy = qy - cy;
      final distance = dx * dx + dy * dy;
      if (distance <= limit) hits.add(_Hit(segment, row, distance));
    });
    return _view(hits, byDistance: true);
  }

  /// The [count] rows closest to [at], nearest first.
  ///
  /// Searches outward one ring of cells at a time, stopping once no
  /// unvisited cell can hold anything closer.
  DataFrameView nearest(List<num> at, int count) {
    RangeError.checkNotNegative(count, 'count');
    _refresh();
    final point = SpatialIndex._query(at, 2, 'at');
    final qx = point[0];
    final qy = point[1];
    final hits = <_Hit>[];
    if (count == 0 || _cells.isEmpty) return _view(hits, byDistance: true);
    void take(int segment, int row, double ex, double ey) {
      final dx = ex - qx;
      final dy = ey - qy;
      hits.add(_Hit(segment, row, dx * dx + dy * dy));
    }

    final centreX = _cellOf(qx);
    final centreY = _cellOf(qy);
    for (var ring = 0;; ring++) {
      // once the rings outgrow the cells in use, visiting them all is
      // cheaper; it also ends the search however sparse the points
      final side = 2 * ring + 1;
      if (side * side > 4 * _cells.length) {
        hits.clear();
        for (final cell in _cells.values) {
          cell.forEachLive(this, take);
        }
        break;
      }
      for (var cx = centreX - ring; cx <= centreX + ring; cx++) {
        final edge = cx == centreX - ring || cx == centreX + ring;
        for (var cy = centreY - ring;
            cy <= centreY + ring;
            cy += edge || ring == 0 ? 1 : 2 * ring) {
          _cells[_key(cx, cy)]?.forEachLive(this, take);
        }
      }
      // cells past this ring are at least [ring] cells away
      if (hits.length >= count) {
        _sortHits(hits, byDistance: true);
        final reach = ring * cell;
        if (hits[count - 1].distance <= reach * reach) break;
      }
    }
    return _view(hits, byDistance: true, count: count);
  }

  /// Calls [visit] with each live point in the box, edges included.
  void _scanBox(double left, double bottom, double right, double top,
      void Function(int segment, int row, double x, double y) visit) {
    if (_cells.isEmpty || !(left <= right) || !(bottom <= top)) return;
    void inBox(int segment, int row, double px, double py) {
      if (px >= left && px <= right && py >= bottom && py <= top) {
        visit(segment, row, px, py);
      }
    }

    final x0 = _cellOf(left);
    final x1 = _cellOf(right);
    final y0 = _cellOf(bottom);
    final y1 = _cellOf(top);
    // as a double: a box over the whole grid holds 2^64 cells
    final span = (x1 - x0 + 1).toDouble() * (y1 - y0 + 1);
    if (span > _cells.length) {
      // a box wider than the cells in use: visit those instead
      for (final MapEntry(:key, value: cell) in _cells.entries) {
        final cx = key >> 32;
        final cy = (key & 0xFFFFFFFF).toSigned(32);
        if (cx < x0 || cx > x1 || cy < y0 || cy > y1) continue;
        cell.forEachLive(this, inBox);
      }
      return;
    }
    for (var cx = x0; cx <= x1; cx++) {
      for (var cy = y0; cy <= y1; cy++) {
        _cells[_key(cx, cy)]?.forEachLive(this, inBox);
      }
    }
  }

  /// The grid column or row holding [value], clamped to 32 bits; points
  /// beyond sit in the edge cells and are still checked exactly.
  int _cellOf(double value) {
    final at = value / cell;
    if (at >= 2147483647) return 2147483647;
    if (at <= -2147483648) return -2147483648;
    return at.floor();
  }

  static int _key(int cx, int cy) => (cx << 32) | (cy & 0xFFFFFFFF);

  /// The point of stored [row] of [chunk], or null when it has none.
  (double, double)? _pointAt(FrameSegment chunk, int row) {
    final px = x.valueAt(chunk, row);
    final py = y.valueAt(chunk, row);
    if (px == null || py == null) return null;
    final dx = (px as num).toDouble();
    final dy = (py as num).toDouble();
    if (!dx.isFinite || !dy.isFinite) return null;
    return (dx, dy);
  }

  @override
  void _insert(FrameSegment chunk, int row) {
    final point = _pointAt(chunk, row);
    if (point == null) return;
    final (px, py) = point;
    (_cells[_key(_cellOf(px), _cellOf(py))] ??= _Cell())
        .add(chunk.id, row, px, py);
  }

  @override
  void _remove(FrameSegment chunk, int row) {
    final point = _pointAt(chunk, row);
    if (point == null) return;
    final key = _key(_cellOf(point.$1), _cellOf(point.$2));
    final cell = _cells[key];
    if (cell == null) return;
    cell.remove(chunk.id, row);
    if (cell.length == 0) _cells.remove(key);
  }

  @override
  void _rebuild() {
    _cells.clear();
    _forEachLive(_insert);
  }
}

/// A row found by a query, with its squared distance when that matters.
final class _Hit {
  final int segment;
  final int row;
  final double distance;

  const _Hit(this.segment, this.row, this.distance);
}

/// The points in one grid cell, in parallel arrays.
final class _Cell {
  Int32List segments = Int32List(4);
  Int32List rows = Int32List(4);
  Float64List xs = Float64List(4);
  Float64List ys = Float64List(4);
  int length = 0;

  void add(int segment, int row, double x, double y) {
    if (length == rows.length) {
      final size = length * 2;
      segments = Int32List(size)..setAll(0, segments);
      rows = Int32List(size)..setAll(0, rows);
      xs = Float64List(size)..setAll(0, xs);
      ys = Float64List(size)..setAll(0, ys);
    }
    segments[length] = segment;
    rows[length] = row;
    xs[length] = x;
    ys[length] = y;
    length++;
  }

  /// Takes out the entry for [row] of [segment], moving the last into its
  /// place.
  void remove(int segment, int row) {
    for (var i = 0; i < length; i++) {
      if (segments[i] != segment || rows[i] != row) continue;
      final last = --length;
      segments[i] = segments[last];
      rows[i] = rows[last];
      xs[i] = xs[last];
      ys[i] = ys[last];
      return;
    }
  }

  /// Calls [visit] with each entry whose row is still live.
  void forEachLive(GridIndex index,
      void Function(int segment, int row, double x, double y) visit) {
    for (var i = 0; i < length; i++) {
      final segment = segments[i];
      final row = rows[i];
      if (!index._live(segment, row)) continue;
      visit(segment, row, xs[i], ys[i]);
    }
  }
}
