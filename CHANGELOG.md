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
- **Spatial indexes:** `spatialIndex` finds the nearest rows, rows in a
  box and rows within a distance, kept current as points move.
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
