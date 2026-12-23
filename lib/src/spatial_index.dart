// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'data_frame.dart';
import 'expr.dart';

/// Finding rows by position: points on a map, a screen or a game board.
extension FrameSpatial on DataFrame {
  /// Returns a spatial index over the points ([x], [y]), kept current as
  /// rows are added, deleted and edited. Asking again with the same
  /// columns and [cell] returns the same index.
  ///
  /// ```dart
  /// final byPlace = shops.spatialIndex(east, north, cell: 500);
  /// byPlace.nearest(1200, 800, 5);        // the 5 closest shops
  /// byPlace.within(0, 0, 2000, 1000);     // every shop in a box
  /// ```
  ///
  /// Points sit in a grid of square cells [cell] wide, so adding, deleting
  /// or moving one is a constant-time change. The cell size is yours to
  /// choose: about the size of a typical query box or search radius. Much
  /// smaller and queries visit many empty cells; much larger and they
  /// check many points per cell.
  ///
  /// Distances are straight lines in the units of [x] and [y]. Latitude
  /// and longitude work over a city, where the earth is nearly flat; over
  /// larger areas, index projected coordinates such as metres. Rows
  /// missing a coordinate, or holding NaN or infinity, are not indexed.
  SpatialIndex spatialIndex(Expr<num?> x, Expr<num?> y,
      {required double cell}) {
    if (!(cell > 0) || !cell.isFinite) {
      throw ArgumentError.value(cell, 'cell', 'Must be a positive size');
    }
    x.validate(schema);
    y.validate(schema);
    for (final index in spatialIndexes) {
      if (index.x == x && index.y == y && index.cell == cell) return index;
    }
    final index = SpatialIndex._(this, x, y, cell);
    spatialIndexes.add(index);
    return index;
  }
}

/// Rows found by position, kept current as the table changes; see
/// [FrameSpatial.spatialIndex].
///
/// Every answer is a zero-copy [DataFrameView] of live rows.
final class SpatialIndex {
  final DataFrame _frame;

  /// The point's coordinates.
  final Expr<num?> x;
  final Expr<num?> y;

  /// The width of each grid cell.
  final double cell;

  final Map<int, _Cell> _cells = {};
  int _layout = -1;

  SpatialIndex._(this._frame, this.x, this.y, this.cell);

  /// Every row whose point lies in the box from ([left], [bottom]) to
  /// ([right], [top]), edges included, in table order.
  DataFrameView within(num left, num bottom, num right, num top) {
    _refresh();
    final hits = <_Hit>[];
    _scanBox(
        left.toDouble(), bottom.toDouble(), right.toDouble(), top.toDouble(),
        (segment, row, px, py) {
      hits.add(_Hit(segment, row, 0));
    });
    return _view(hits, byDistance: false);
  }

  /// Every row whose point lies within [radius] of ([px], [py]), nearest
  /// first; rows at the same distance in table order.
  DataFrameView near(num px, num py, num radius) {
    _refresh();
    final cx = px.toDouble();
    final cy = py.toDouble();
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

  /// The [count] rows closest to ([px], [py]), nearest first; rows at the
  /// same distance in table order.
  ///
  /// Searches outward one ring of cells at a time, stopping once no
  /// unvisited cell can hold anything closer.
  DataFrameView nearest(num px, num py, int count) {
    RangeError.checkNotNegative(count, 'count');
    _refresh();
    final qx = px.toDouble();
    final qy = py.toDouble();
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
          cell.forEachLive(_frame, take);
        }
        break;
      }
      for (var cx = centreX - ring; cx <= centreX + ring; cx++) {
        final edge = cx == centreX - ring || cx == centreX + ring;
        for (var cy = centreY - ring;
            cy <= centreY + ring;
            cy += edge || ring == 0 ? 1 : 2 * ring) {
          _cells[_key(cx, cy)]?.forEachLive(_frame, take);
        }
      }
      // cells past this ring are at least [ring] cells away
      if (hits.length >= count) {
        _sortHits(hits, byDistance: true);
        final reach = ring * cell;
        if (hits[count - 1].distance <= reach * reach) break;
      }
    }
    _sortHits(hits, byDistance: true);
    return _view(hits.length > count ? hits.sublist(0, count) : hits,
        byDistance: true, sorted: true);
  }

  /// Stops keeping this index current.
  void drop() => _frame.spatialIndexes.remove(this);

  /// Calls [visit] with each live point in the box, edges included.
  void _scanBox(double left, double bottom, double right, double top,
      void Function(int segment, int row, double x, double y) visit) {
    if (_cells.isEmpty || left > right || bottom > top) return;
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
        cell.forEachLive(_frame, inBox);
      }
      return;
    }
    for (var cx = x0; cx <= x1; cx++) {
      for (var cy = y0; cy <= y1; cy++) {
        _cells[_key(cx, cy)]?.forEachLive(_frame, inBox);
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

  void _insert(FrameSegment chunk, int row) {
    final point = _pointAt(chunk, row);
    if (point == null) return;
    final (px, py) = point;
    (_cells[_key(_cellOf(px), _cellOf(py))] ??= _Cell())
        .add(chunk.id, row, px, py);
  }

  void _remove(FrameSegment chunk, int row) {
    final point = _pointAt(chunk, row);
    if (point == null) return;
    final key = _key(_cellOf(point.$1), _cellOf(point.$2));
    final cell = _cells[key];
    if (cell == null) return;
    cell.remove(chunk.id, row);
    if (cell.length == 0) _cells.remove(key);
  }

  // maintenance, called by the table

  /// Brings the index up to date before a query.
  void _refresh() {
    _frame.flushPending();
    if (_layout == _frame.layout) return;
    _cells.clear();
    for (final chunk in _frame.chunks) {
      final deleted = _frame.deleted[chunk.id];
      for (var row = 0; row < chunk.length; row++) {
        if (deleted != null && deleted[row]) continue;
        _insert(chunk, row);
      }
    }
    _layout = _frame.layout;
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
  bool uses(String column) => x.uses(column) || y.uses(column);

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

  DataFrameView _view(List<_Hit> hits,
      {required bool byDistance, bool sorted = false}) {
    if (!sorted) _sortHits(hits, byDistance: byDistance);
    return buildView(_frame, _frame.schema, [
      for (final hit in hits) RowPointer(_frame.segment(hit.segment), hit.row),
    ]);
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
  void forEachLive(DataFrame frame,
      void Function(int segment, int row, double x, double y) visit) {
    for (var i = 0; i < length; i++) {
      final segment = segments[i];
      final row = rows[i];
      // guards for rows deleted without passing through the index, which
      // a stale entry would otherwise hand to a view
      if (frame.segmentOrNull(segment) == null) continue;
      if (frame.deleted[segment]?[row] ?? false) continue;
      visit(segment, row, xs[i], ys[i]);
    }
  }
}
