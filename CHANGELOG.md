## Unreleased

- **Range queries:** `MirrorSegmentTree` takes `commutative` again. A
  commutative tree, such as a min or a max, needs no padding to a power
  of two, so it is built at two states per leaf instead of up to four.
- **Freezing:** `freeze()` makes a table read-only for good: it packs the
  rows into full chunks, and every change after that throws. `ranges` over
  a frozen table answer sums, counts, any `CommGroup`, and built-in mins
  and maxes in constant time, at one entry per row. `isFrozen` tells, and
  `copy()` gives an editable table sharing the same rows.

## 0.1.1

- **Range queries:** sums, counts and any `CommGroup` kept by `ranges`
  now use a Fenwick tree, one state per chunk instead of about four. It
  is public as `FenwickTree`, and both trees share the `RangeTree`
  interface. Your own `CommGroup` over decimals built with plain `+` can
  now lose tiny ranges that follow huge values; `Monoids.decimalSum`
  stays accurate.
- **Breaking:** `MirrorSegmentTree` rounds its capacity up to a power of
  two, so its root always holds the total in order and updates to
  order-sensitive trees no longer walk the tree twice. Its `commutative`
  option no longer does anything and is removed.
- **Analysis:** no lint notices under the newest Dart, for full pub points.

## 0.1.0

First release.

- **Tables:** typed columns of whole numbers, decimals, text, flags,
  bytes, dates, date-times and durations, with missing values. Rows are
  added, edited and deleted in place; deletes are logical until `compact`.
- **Always-current answers:** tracked `sum`, `mean`, `min`, `max`,
  `count`, variance and your own monoids, live sorted indexes, live
  groups, live range queries and live formulas, all updated on every edit.
- **Queries:** filters, text search, sorting, top-n, grouping, joins,
  multiset logic, stacking without copying, views and column maths.
- **Exact numbers:** decimals and whole numbers of any size, summed
  without rounding drift.
- **Streams:** `keepLast` and `keepWithin` windows on tables, sliding
  windows over any monoid, exact medians and quantiles (one-off, tracked,
  grouped and running), and `RunningTop` and `RunningBottom`.
- **Multisets:** `Multiset` counts copies with the same multiset logic
  as tables; `Multiset.ranked()` keeps the most common values instant.
- **Change notifications:** `watch` a table by columns or row by row,
  delivered each change, each turn, at most every interval or on flush,
  with the old values of what was removed or edited if you ask.
- **Spatial indexes:** `pointIndex` keeps points in an R-tree in any
  number of dimensions, and `boxIndex` and `segmentIndex` do the same for
  boxes and line segments: the nearest rows, rows in a box or within a
  distance, boxes holding a point and segments a path crosses, kept
  current as rows move. `gridIndex` suits evenly spread points.
- **Rules:** `unique` keys and `require` checks refuse any add, edit or
  streamed batch that would break them.
- **Undo and redo:** `history` makes every call that changes rows a step,
  undone and redone with everything kept current following.
- **Files:** read CSV, JSON Lines, Parquet and Arrow; write Parquet and
  Arrow. Stream CSV and JSON Lines into a live table with `addCsv` and
  `addJsonLines` as the bytes arrive. The .vctr format maps files in place, saves only what changed,
  follows files as they grow, saved edits and deletes included, and survives a crash at any byte.
- **Vectors:** `Vector` with operators, dot products, lengths and
  projections on SIMD lanes, from a table's columns or rows.
- **Speed:** SIMD column kernels, and worker pools that read files and
  run large operations on every core.
