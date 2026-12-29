# Vectored

**The data table that keeps up.** Add and delete rows whenever you like, and
your totals, averages, minimums and maximums are already up to date. You never
rebuild the table and never wait for a recount.

## Why Vectored

- **Truly editable tables:** add and delete rows in place. Other data table
  libraries rebuild the table on every change. Vectored just updates it.
- **Answers that are always ready:** `sum`, `mean`, `min`, `max` and `count`
  are kept current as you edit, so they come back instantly however big the
  table grows.
- **Live sorted indexes:** ask for the top 10, a price range or the whole
  table in order at any time, even while rows keep changing. The index stays
  sorted as you edit, so answers come back in microseconds instead of after a
  full re-sort.
- **Column maths and live formulas:** write `price * qty` or
  `revenue.sum() / qty.sum()` and use it anywhere. Tracked formulas stay
  current on every edit.
- **Mistakes caught before you run:** every column has a declared type, so
  your editor flags a wrong value, a misspelled filter or a text search on a
  number column while you type.
- **Zero-copy everything:** stacking two tables or viewing filtered rows
  shares the existing data instead of duplicating it.
- **Fast searches:** columns are packed tightly in memory, so filters and text
  search run several times faster than looping over lists, and faster than
  Pandas.
- **Live streams in fixed memory:** keep only the latest rows or the last
  five minutes, slide windows over a stream, and track running medians,
  quantiles and top values, all in linear time and constant memory.
- **Tells you what changed:** watch a table and hear which rows and columns
  moved, as often as you choose, so a screen redraws only what changed.
- **Files that survive crashes:** the .vctr format opens a million rows in
  milliseconds, saves only what changed, and a crash at any byte leaves the
  last good table. Parquet and Arrow are read and written, CSV and JSON
  read.
- **Vector maths:** `Vector` adds, scales and takes dot products on SIMD
  lanes, straight from a table's columns or rows.
- **Familiar and easy:** if you know Pandas, you know Vectored, and your
  editor autocompletes the rest.
- **Runs everywhere:** pure Dart, so the same code runs on servers,
  command-line tools, desktop and mobile with nothing extra to install.

## How it compares

| | Vectored | Pandas | Polars | Matrix2D |
|---|---|---|---|---|
| Add and delete rows without rebuilding | ✅ | ❌ | ❌ | ❌ |
| Totals stay current as you edit | ✅ | ❌ | ❌ | ❌ |
| Sorted indexes stay current as you edit | ✅ | ❌ | ❌ | ❌ |
| Nearest and in-a-box lookups stay current as points move | ✅ | ❌ | ❌ | ❌ |
| Formulas over totals stay current as you edit | ✅ | ❌ | ❌ | ❌ |
| Tells you what changed, row by row | ✅ | ❌ | ❌ | ❌ |
| Windows that drop old rows as new ones arrive | ✅ | ❌ | ❌ | ❌ |
| Saves append only what changed, crash safe | ✅ | ❌ | ❌ | ❌ |
| Rules that refuse bad rows: unique keys, checks | ✅ | ❌ | ❌ | ❌ |
| Read and write Parquet and Arrow | ✅ | ✅ | ✅ | ❌ |
| Column mistakes caught before running | ✅ | ❌ | ❌ | ❌ |
| Stack tables without copying | ✅ | ❌ | ✅ | ❌ |
| Group by | ✅ | ✅ | ✅ | ❌ |
| Text search and filtering | ✅ | ✅ | ✅ | ❌ |
| Missing values | ✅ | ✅ | ✅ | ❌ |
| Same code on server, desktop and mobile | ✅ | ❌ | ❌ | ✅ |

## Contents

- [Getting started](#getting-started)
- [Reading data](#reading-data)
- [Live editing with instant totals](#live-editing-with-instant-totals)
- [Filtering](#filtering)
- [Sorting](#sorting)
- [Live sorted indexes](#live-sorted-indexes)
- [Live spatial indexes](#live-spatial-indexes)
- [Grouping](#grouping)
- [Live grouping](#live-grouping)
- [Column maths](#column-maths)
- [Live formulas](#live-formulas)
- [Live range queries](#live-range-queries)
- [Your own live aggregations](#your-own-live-aggregations)
- [Missing values and yes/no columns](#missing-values-and-yesno-columns)
- [Stacking tables](#stacking-tables)
- [Joining tables](#joining-tables)
- [Multiset logic](#multiset-logic)
- [Exact numbers, any size](#exact-numbers-any-size)
- [Dates and times](#dates-and-times)
- [Adding columns](#adding-columns)
- [Files in and out](#files-in-and-out)
- [The .vctr format](#the-vctr-format)
- [Sliding windows](#sliding-windows)
- [Windows on tables](#windows-on-tables)
- [Streaming rows in](#streaming-rows-in)
- [Watching changes](#watching-changes)
- [Undo and redo](#undo-and-redo)
- [Rules that refuse bad rows](#rules-that-refuse-bad-rows)
- [Medians and quantiles](#medians-and-quantiles)
- [Top values of a stream](#top-values-of-a-stream)
- [Multisets](#multisets)
- [Vectors](#vectors)
- [License](#license)

## Getting started

Add Vectored to your project:

```sh
dart pub add vectored     # or: flutter pub add vectored
```

On the web, build with WebAssembly (`flutter build web --wasm`), which
keeps Vectored's 64-bit numbers exact.

Declare your columns once, then build a table from them.

```dart
import 'package:vectored/vectored.dart';

final age = Column.ints('age');
final name = Column.strings('name');

final people = DataFrame.of([
  age.of([36, 45, 29]),
  name.of(['ada', 'grace', 'linus']),
]);

people.schema; // {age: int, name: String}
```

Each column knows its type, so `age.of(['ada'])` or a text search on `age`
won't even compile.

## Reading data

```dart
people.column(name).toList(); // [ada, grace, linus]
people.get(age, 0);           // 36
people.rowAt(0);              // {age: 36, name: ada}
```

## Live editing with instant totals

This is what makes Vectored different. Edit the table in place, and every
total is already correct the moment you ask for it.

```dart
people.add((row) => row
  ..set(age, 52)
  ..set(name, 'barbara'));
people.deleteRow(1); // grace leaves

people.count(age); // 3
people.sum(age);   // 117
people.mean(age);  // 39.0
people.min(age);   // 29
people.max(age);   // 52
```

Cells change in place too, and totals, sorted indexes and live groups
follow every edit:

```dart
final edited = people.filter(age.gte(0)); // a copy to edit
final last = edited.length - 1;           // barbara
edited.set(age, last, 61);

// several cells at once; nothing changes if any value is invalid
edited.update(last, (row) => row
  ..set(age, 60)
  ..set(name, 'barbara liskov'));

edited.max(age);        // 60
edited.sum(age);        // 125
edited.get(name, last); // barbara liskov
people.max(age);        // 52
```

The first total you ask for counts the table once. From then on Vectored
keeps every answer up to date on each edit, so they come back instantly
with a million rows as with three. Until you ask, totals cost nothing:
building, filtering and joining tables never count them for you. After
lots of deletes, call `people.compact()` now and then to free up memory. It
only rebuilds the parts of the table that changed.

Delete every row that matches a condition in one pass, and see how much
dead space is waiting for `compact`:

```dart
final trimmed = people.filter(age.gte(0)); // a copy to trim
trimmed.deleteWhere(age.gt(40)); // 1
trimmed.length;                  // 2
trimmed.deletedCount;            // 1
```

Every number column offers instant totals by default. If you only need
them for some columns, list just those:

```dart
final reading = Column.doubles('reading');
final sensor = Column.ints('sensor');

final log = DataFrame([sensor, reading], tracked: [reading]);
```

Untracked columns still answer `sum`, `mean`, `min` and `max`; they work it out
when you ask. Switch any time with `track` and `untrack`.

## Filtering

Describe the rows you want straight from your columns. Type `name.` and your
editor lists only the options that suit text.

```dart
final withA = people.filter(name.contains('a'));
withA.column(name).toList(); // [ada, barbara]

final over30B = people.filter(age.gt(30) & name.startsWith('b'));
over30B.column(name).toList(); // [barbara]
```

`contains` takes plain text or a `RegExp`, so you can switch between them
without changing your code:

```dart
final Pattern search = RegExp(r'^l'); // or just 'l'
people.filter(name.contains(search)).column(name).toList(); // [linus]
```

Combine conditions with `&` (and), `|` (or) and `~` (not). Use `view` instead
of `filter` when you only need to read the results. It skips copying, so it's
faster.

```dart
people.view(age.gt(30)).sum(age); // 88
```

## Sorting

```dart
people.sort([age.desc]).column(name).toList(); // [barbara, ada, linus]
people.top(1, [age.asc]).column(name).toList(); // [linus]
```

Sort by several columns by listing them, most important first, and use
`.nullsFirst` to put missing values at the top. Rows that tie keep their
original order. `top` finds the first few rows without sorting the rest.

## Live sorted indexes

An index keeps a column sorted while you edit. Ask for the highest, lowest
or a range of values at any time and get the answer straight away, with no
re-sort. It's perfect for leaderboards, price ladders and time ranges.

```dart
final player = Column.strings('player');
final points = Column.ints('points');

final board = DataFrame.of([
  player.of(['ann', 'bo', 'cy']),
  points.of([30, 75, 50]),
]);

final leaders = board.index(points);
leaders.highest(2).column(player).toList(); // [bo, cy]

board.add((row) => row
  ..set(player, 'di')
  ..set(points, 90));
board.deleteRow(1); // bo leaves

leaders.highest(2).column(player).toList(); // [di, cy]
leaders.between(40, 95).column(player).toList(); // [cy, di]
```

Results are lightweight views that point at the table's rows, so nothing is
copied.

## Live spatial indexes

Find rows by position, such as shops on a map, players on a board or
pins on a screen, without scanning the table. The index stays current as
points are added, deleted and moved, so a live map never rebuilds it:

```dart
final shop = Column.strings('shop');
final east = Column.doubles('east');
final north = Column.doubles('north');
final shops = DataFrame.of([
  shop.of(['bakery', 'books', 'cafe', 'deli']),
  east.of([100.0, 900.0, 150.0, 2000.0]),
  north.of([100.0, 100.0, 300.0, 2000.0]),
]);

final byPlace = shops.pointIndex([east, north]);
byPlace.nearest([120, 120], 2).column(shop).toList();      // [bakery, cafe]
byPlace.within([0, 0], [1000, 500]).column(shop).toList(); // [bakery, books, cafe]
byPlace.near([120, 120], 250).column(shop).toList();       // [bakery, cafe]

shops.set(east, 3, 130.0); // the deli moves next door
shops.set(north, 3, 130.0);
byPlace.nearest([120, 120], 1).column(shop).toList();      // [deli]
```

Points live in an R-tree, which groups nearby points into nested boxes.
It stays fast whether points are spread out or crowded into a few
places, with nothing to tune, and works in any number of dimensions:
`pointIndex([x, y, z])` for 3D. On a million points, a lookup in a small
box or the 10 nearest takes about a tenth of a millisecond, against about
40 ms to filter the table.

Boxes and line segments work the same way, for plots of land, screen
regions, roads or walls:

```dart
final plot = Column.strings('plot');
final left = Column.doubles('left');
final bottom = Column.doubles('bottom');
final right = Column.doubles('right');
final top = Column.doubles('top');
final plots = DataFrame.of([
  plot.of(['park', 'school', 'lake']),
  left.of([0.0, 50.0, 200.0]),
  bottom.of([0.0, 0.0, 100.0]),
  right.of([100.0, 120.0, 300.0]),
  top.of([80.0, 60.0, 150.0]),
]);
final byPlot = plots.boxIndex([left, bottom], [right, top]);
byPlot.containing([60, 30]).column(plot).toList();              // [park, school]
byPlot.overlapping([110, 50], [250, 120]).column(plot).toList(); // [school, lake]

final wall = Column.strings('wall');
final x1 = Column.doubles('x1');
final y1 = Column.doubles('y1');
final x2 = Column.doubles('x2');
final y2 = Column.doubles('y2');
final walls = DataFrame.of([
  wall.of(['top', 'side', 'gate']),
  x1.of([0.0, 100.0, 40.0]),
  y1.of([100.0, 0.0, 0.0]),
  x2.of([100.0, 100.0, 60.0]),
  y2.of([100.0, 100.0, 0.0]),
]);
final byWall = walls.segmentIndex([x1, y1], [x2, y2]);
byWall.crossing([50, 50], [150, 80]).column(wall).toList(); // [side]
byWall.nearest([50, 5], 1).column(wall).toList();           // [gate]
```

For points spread evenly that move all the time, such as units in a
game, `gridIndex(x, y, cell: 50)` keeps them in fixed squares instead:
moves cost a little less, but you choose the square size. Distances are
straight lines in your units, so index metres or another flat projection
for anything bigger than a city.

## Grouping

```dart
final team = Column.strings('team');
final salary = Column.ints('salary');

final staff = DataFrame.of([
  team.of(['web', 'app', 'web', 'app', 'web']),
  salary.of([70, 80, 90, 60, 50]),
]);

final average = salary.mean();
final byTeam = staff.groupBy([team]).agg([Agg.count(), average]);

byTeam.rowAt(0);               // {team: web, count: 3, salary_mean: 70.0}
byTeam.get(average.column, 1); // 70.0
```

Every column offers `count`, `sum`, `mean`, `min`, `max`, `first`, `last`,
`variance` and `standardDeviation`. Each hands you a typed column for
reading its result, and `Agg.count()` counts the rows in each group.

## Live grouping

Add `.live` and the grouped result keeps itself up to date. Each edit
updates only the group it touches, so refreshing a dashboard stays instant
however big the table is.

```dart
final byTeamLive = staff.groupBy([team]).live([Agg.count(), salary.sum()]);

staff.add((row) => row
  ..set(team, 'app')
  ..set(salary, 100));

byTeamLive.toFrame().rowAt(1); // {team: app, count: 3, salary_sum: 240}
```

## Column maths

Do arithmetic straight on columns. The result works anywhere a column
does: in filters, totals, groups and tracking. It's computed on the fly, so
it's never out of date.

```dart
final price = Column.doubles('price');
final qty = Column.ints('qty');

final orders = DataFrame.of([
  price.of([2.5, 4.0, 10.0]),
  qty.of([4, 1, 3]),
]);

final revenue = price * qty;
orders.filter(revenue > 20).length; // 1
orders.sum(revenue);                // 44.0
orders.track(revenue);              // instant totals as orders change

orders.values(revenue);                  // [10.0, 4.0, 30.0]
orders.sort([revenue.desc]).values(qty); // [3, 4, 1]

// 10% off orders of 3 or more
final charged = (revenue * 0.9).where(qty >= 3, otherwise: revenue);
orders.values(charged); // [9.0, 4.0, 27.0]
```

Expressions also work with `top`, live indexes (`orders.index(revenue)`),
and `orElse`, which fills in missing values. To keep a snapshot as a real
column, use `addColumnFrom(Column.doubles('revenue'), revenue)`.

The left side decides the type, just like Dart: write `price * qty`, or
`qty.toDouble() * price`. A whole number times a decimal on the wrong side
is rejected straight away with a clear error. Put brackets around
comparisons when combining them, as in `(revenue > 20) & (qty < 3)`.

## Live formulas

Combine aggregations with ordinary arithmetic. The result is fully typed
and stays live: each piece inside it is tracked once and shared, and the
formula runs only when you read it.

```dart
final range = salary.max() - salary.min();
staff.compute(range);               // 50
staff.compute(salary.variance());   // 350.0
staff.compute(salary.pow(2).sum()); // 35500

// the average price paid per item
orders.compute(revenue.sum() / qty.sum()); // 5.5
```

Formulas work in groups too: name the result with `.named('range')` and
pass it to `agg` or `live`.

## Live range queries

`ranges` answers an aggregation over any stretch of rows, and keeps
answering as rows are added, deleted and edited. It's made for
dashboards: the total of a brushed selection, or one value per chart bar,
on every frame.

```dart
final level = Column.ints('level');
final readings = DataFrame.of([
  level.of([3, 9, 4, 1, 7, 2, 8, 6]),
]);

// rows 2 to 5, both included
final peaks = readings.ranges(level.max());
peaks.over(2, 5); // 7
peaks.buckets(4); // [9, 4, 7, 8]

readings.set(level, 3, 12);
peaks.over(2, 5); // 12
```

Any aggregation works, your own included. Behind each one is a tree with
one leaf per chunk, so a range of a million rows costs a few microseconds:
a Fenwick tree, one state per chunk, for sums, counts and any `CommGroup`,
and a mirror iterative segment tree for everything else. Nothing is built
until the first read.

Done editing? `freeze()` makes a table read-only for good, and ranges over
it take constant time: sums, counts and means come from running totals,
mins and maxes from a sparse table, a few hundred nanoseconds for any range
of a million rows. Need to edit again? `copy()` shares every row and edits
freely.

## Your own live aggregations

Describe an aggregation by its algebra, and Vectored keeps it current as
you edit, just like the built-in totals. Pick the type that fits:

- `Monoid`: values combine in order, like joining text.
- `CommMonoid`: order doesn't matter, like a bitwise OR.
- `CommGroup`: every value can be undone, like a sum. Deletes then cost
  nothing extra, however big the table.
- `.selective`: the answer is always one of the values, like a min, a
  max or "the longest name". Deleting any other value costs nothing.

```dart
final roster = Monoid<String, String, String>.of(
  identity: '',
  lift: (name) => name,
  combine: (a, b) => a.isEmpty || b.isEmpty ? a + b : '$a, $b',
  result: (names) => names,
);

staff.track(roster.over(team));
staff.compute(roster.over(team)); // web, app, web, app, web, app
```

Not sure your aggregation obeys the rules? `Monoids.verify(roster,
['a', 'b'])` checks it and names any law it breaks.

## Missing values and yes/no columns

Mark a column `.nullable` when a value can be unknown. Totals and averages
skip missing values.

```dart
final done = Column.bools('done').nullable;
final hours = Column.ints('hours').nullable;

final tasks = DataFrame.of([
  done.of([true, false, null]),
  hours.of([2, null, 5]),
]);

tasks.mean(hours); // 3.5
tasks.filter(done.isTrue).length; // 1
tasks.filter(hours.isNull).length; // 1
```

## Stacking tables

```dart
final newcomers = DataFrame.of([
  age.of([41]),
  name.of(['edsger']),
]);

final everyone = people.concat(newcomers); // same columns required
everyone.sum(age); // 158
```

Stacking is instant: the new table shares the rows of both originals instead
of copying them, and edits to one table never leak into another.

## Joining tables

`join` matches rows of two tables by key. Say which rows to keep with
`Keep`: `everyLeftRow` (the default), `onlyMatches` or `everyKey`.

```dart
final customerId = Column.ints('customerId');
final customerName = Column.strings('customerName');
final spent = Column.doubles('spent');

final customers = DataFrame.of([
  customerId.of([1, 2]),
  customerName.of(['ada', 'grace']),
]);
final sales = DataFrame.of([
  customerId.of([2, 1, 3]),
  spent.of([9.5, 4.0, 7.25]),
]);

final named = sales.join(customers, on: [customerId]);
named.values(customerName.nullable); // [grace, ada, null]

sales.join(customers, on: [customerId], keep: Keep.onlyMatches).length; // 2
sales.filter(~customerId.foundIn(customers)).values(spent); // [7.25]
```

Columns that might now be missing become nullable, and the types say so:
read them with `.nullable`. Keys can have different names in each table
(`otherOn:`) or be expressions such as `at.date`. If both tables have a
column of the same name, Vectored asks you to rename one with `rename:`
rather than guessing.

## Multiset logic

This is multiset logic, not set logic: a table can hold the same row more
than once, and every copy counts. Tables with the same columns combine by
comparing whole rows and counting their copies. A row one table holds `a` times and the other
`b` times is kept `max(a, b)` times by `union`, `min(a, b)` by
`intersection`, `a - min(a, b)` by `difference` and `max(a, b) - min(a, b)`
by `symmetricDifference`, while `concat` keeps all `a + b`. Nothing is
deduplicated behind your back: call `distinct` before or after, optionally
by chosen columns, as in `distinct(on: [email])`.

```dart
final email = Column.strings('email');
final monday = DataFrame.of([email.of(['ada@x.io', 'bo@x.io', 'ada@x.io'])]);
final tuesday = DataFrame.of([email.of(['ada@x.io', 'cy@x.io'])]);

monday.union(tuesday).values(email);        // [ada@x.io, bo@x.io, ada@x.io, cy@x.io]
monday.intersection(tuesday).values(email); // [ada@x.io]
monday.difference(tuesday).values(email);   // [bo@x.io, ada@x.io]
monday.symmetricDifference(tuesday).values(email); // [bo@x.io, ada@x.io, cy@x.io]
monday.distinct().values(email);            // [ada@x.io, bo@x.io]
```

## Exact numbers, any size

Pick the storage that fits each column: `ints` and `floats` are packed 32-bit
columns for top speed, while `longs` hold timestamps and large ids and
`doubles` keep full decimal precision. A value that doesn't fit its column is
rejected with a clear error, never silently changed.

```dart
final at = Column.longs('at');
final amount = Column.doubles('amount');

final payments = DataFrame.of([
  at.of([1700000000000, 1700000060000]),
  amount.of([0.1, 0.2]),
]);

payments.column(amount).toList(); // [0.1, 0.2]
payments.filter(at.gt(1700000000000)).length; // 1
```

## Dates and times

Three column types cover time: `dateTimes` for moments, `dates` for
calendar days and `durations` for lengths of time. Store any Dart
`DateTime` or `Duration`; filters, sorting and grouping run as fast as on
plain numbers.

```dart
final placed = Column.dateTimes('placed');
final wait = Column.durations('wait');

final deliveries = DataFrame.of([
  placed.of([
    DateTime.utc(2024, 3, 9, 22, 15),
    DateTime.utc(2024, 3, 10, 9, 0),
    DateTime.utc(2024, 3, 10, 18, 30),
  ]),
  wait.of([
    Duration(minutes: 40),
    Duration(minutes: 25),
    Duration(minutes: 55),
  ]),
]);

deliveries.filter(placed.hour >= 18).length; // 2
deliveries.compute(wait.mean());             // 0:40:00.000000

final total = wait.sum();
final byDay = deliveries.groupBy([placed.date]).agg([total]);
byDay.get(total.column, 1); // 1:20:00.000000

deliveries.values(placed.format('EEE HH:mm')); // [Sat 22:15, Sun 09:00, Sun 18:30]
```

Parts like `year`, `hour` and `weekday`, rounding with
`startOf(TimeUnit.month)`, and `format` read in UTC. Add `.local` to use
the device's time zone, as in `placed.local.date`, or
`.atOffset(Duration(hours: 10))` for a fixed one. Dates and times also do
arithmetic: `placed + Duration(hours: 1)`, `placed.difference(other)` and
`addMonths(1)`.

Reading dates from text never guesses: give the formats you expect, and
anything that fits none of them comes back missing instead of crashing.

```dart
final raw = Column.strings('raw');
final imported = DataFrame.of([
  raw.of(['2024-03-10', '10/03/2024', 'soon']),
]);

final when = raw.toDate(formats: ['yyyy-MM-dd', 'dd/MM/yyyy']);
imported.values(when); // [2024-03-10 00:00:00.000Z, 2024-03-10 00:00:00.000Z, null]
imported.filter(when.isNull).values(raw); // [soon]
```

## Adding columns

Tables can grow new columns at any time, and each new column comes with its
own typed handle.

```dart
final bonus = staff.addColumn(Column.doubles('bonus'), 0.0);

staff.schema; // {team: String, salary: int, bonus: double}
staff.sum(bonus); // 0.0
```

## Files in and out

Point Vectored at the bytes of a CSV or JSON file and say which columns you
want. Values land straight in typed columns, with no per-row objects on the
way.

```dart
import 'dart:convert';

final city = Column.strings('city');
final temp = Column.doubles('temp').nullable;

final weather = DataFrame.fromCsv(
  utf8.encode('city,temp\noslo,-3.5\nlima,\n'),
  [city, temp],
);
weather.values(temp); // [-3.5, null]

final more = DataFrame.fromJson(
  utf8.encode('{"city": "rome", "temp": 12.5}\n{"city": "cairo", "temp": 31}'),
  [city, temp],
);
more.values(city); // [rome, cairo]
```

`DataFrame.fromParquet` and `DataFrame.fromArrow` read Parquet and Arrow
files the same way, taking each column's type from the file, compressed
or not. Fixed-point decimals are read when you ask for them: as doubles,
rounded, or as longs, exactly. Binary values read as bytes columns, and
each field of a struct becomes a column of its own: `address.city`.

Bytes columns hold raw values such as hashes, ids and small files. They
match by content, so they filter, group, join and sort like any key:

```dart
import 'dart:typed_data';

final id = Column.bytes('id');
final hits = Column.ints('hits');

final visits = DataFrame.of([
  id.of([Uint8List.fromList([0xCA, 0xFE]), Uint8List.fromList([0xBE, 0xEF])]),
  hits.of([3, 9]),
]);
visits.filter(id.eq(Uint8List.fromList([0xBE, 0xEF]))).values(hits); // [9]
```

Hand a table to Arrow, Polars, DuckDB or pandas with `toArrow`, which
writes the Arrow file format, mostly by copying Vectored's buffers as
they are:

```dart
final arrow = weather.toArrow();
DataFrame.fromArrow(arrow).values(city); // [oslo, lima]
```

`toParquet` writes Parquet, the format data lakes, Spark and every
warehouse read. Each column keeps its type, and numbers carry their
minimum and maximum per row group, so readers skip the groups a filter
rules out:

```dart
final parquet = weather.toParquet();
DataFrame.fromParquet(parquet).values(city); // [oslo, lima]
```

Big files go faster on every core: start a pool once with
`await WorkerPool.start(Platform.numberOfProcessors)` and pass it as
`workers:` to any reader. CSV and JSON Lines files are split between
records and Parquet between columns, so each core reads its own part.

## The .vctr format

Vectored's own file format holds a table exactly as Vectored keeps it in
memory, so loading one decodes nothing: a million rows load in
milliseconds. Tracked totals are saved too, so they are ready the moment
the table opens.

```dart
import 'dart:io';

final saved = weather.toVectored();
DataFrame.fromVectored(saved).values(city); // [oslo, lima]
```

A file can be opened where it is. Nothing is read up front, and saving
writes only what changed, however large the file:

```dart
final folder = Directory.systemTemp.createTempSync('vectored_readme');
final path = '${folder.path}/weather.vctr';
File(path).writeAsBytesSync(weather.toVectored());

final onDisk = VectoredFile.open(path);
onDisk.add((row) => row
  ..set(city, 'rome')
  ..set(temp, 12.5));
onDisk.saveChanges(); // appends the new row, not the whole table

DataFrame.fromVectored(File(path).readAsBytesSync()).length; // 3
```

Saving survives a crash at any byte. Saves only ever add to a file, and
each ends by recording how far the file is whole, kept twice in its header
and written only once everything before it is on disk. A save cut short
by a crash or power loss opens as the table before it, never half of
each. Every block carries a checksum, and `VectoredFile.compact` rewrites
a file that many saves have grown. `VectoredStream` builds a table from .vctr
bytes as they arrive over a socket, and `VectoredFile.follow` keeps up with
a file another program is still writing.

## Sliding windows

Ask about the latest values of a stream, such as the worst response time
of the last three requests, and get the answer on every new value without
going back over the window:

```dart
final slowest = SlidingWindow(Monoids.max<num>());
for (final ms in [120, 340, 95, 80]) {
  slowest.add(ms);
  if (slowest.length > 3) slowest.removeOldest();
}
slowest.result; // 340

SlidingWindow.over(Monoids.wholeSum, [1, 2, 3, 4, 5], 3); // [6, 9, 12]
```

Any monoid works, including your own, and the window picks the fastest
method its laws allow: sums subtract what leaves, minimums and maximums
keep a short queue of candidates, and anything else uses two stacks.
Pass `steady: true` when no single step may be slow, as with live
telemetry, and every step takes a few combines at most.

## Windows on tables

Give a table a window and it keeps only the latest rows as new ones
arrive. Totals, quantiles, sorted indexes and live groups always describe
the window, and memory stays in proportion to it however long the stream
runs:

```dart
final stamp = Column.dateTimes('stamp');
final load = Column.doubles('load');
final feed = DataFrame([stamp, load]);
feed.keepWithin(const Duration(minutes: 1), by: stamp);

final t0 = DateTime.utc(2026, 1, 1);
for (final (seconds, value) in [(0, 0.2), (30, 0.9), (70, 0.4)]) {
  feed.add((row) => row
    ..set(stamp, t0.add(Duration(seconds: seconds)))
    ..set(load, value));
}
feed.length;    // 2
feed.max(load); // 0.9

final latest = DataFrame([load])..keepLast(3);
for (final value in [1.0, 2.0, 3.0, 4.0]) {
  latest.add((row) => row.set(load, value));
}
latest.sum(load); // 9.0
```

`keepAll` removes the window. Rows leave as with `deleteRow`, so every
kept result follows, and chunks whose rows have all left are let go.

## Streaming rows in

Point a table at a stream of bytes, such as a file being read, a socket or
an HTTP response, and its rows arrive as the bytes do. `addCsv` and
`addJsonLines` parse each piece straight into typed columns, and totals,
windows, indexes and watches follow every piece:

```dart
import 'dart:convert';

final pair = Column.strings('pair');
final size = Column.doubles('size');
final fills = DataFrame([pair, size])..keepLast(1000);

// in an app: File('fills.csv').openRead(), a socket or a response
final wire = Stream.fromIterable([
  'pair,size\nBTC,0.5\nETH,',
  '2.0\nBTC,1.5\n',
].map(utf8.encode));

await fills.addCsv(wire); // 3
fills.sum(size);          // 4.0
```

Each piece the stream delivers is one change for watches and one step for
undo. A record split between pieces waits for the rest of its bytes, and a
bad record fails only its own piece, keeping the rows before it.

## Watching changes

A table tells you what changed, so a screen or a cache updates only what
moved instead of reading everything again. You choose how much each change
says and how often it arrives; neither is decided for you.

- `ChangeDetail.columns`: rows added and removed, and which columns were
  edited, added or removed.
- `ChangeDetail.rows`: all of that plus each step at its row position,
  enough to update a list row by row.
- `ChangeDetail.oldValues`: all of that plus what each step replaced: the
  rows a delete removed and the cells an edit overwrote, enough for an
  audit log or a sync.
- Delivery `eachChange`, `eachTurn` of the event loop, `every(duration)` at
  most, or `manual` when you call `flush`.

```dart
final ticker = Column.strings('ticker');
final quote = Column.doubles('quote');
final quotes = DataFrame([ticker, quote]);

final watch = quotes.watch(detail: ChangeDetail.rows, delivery: Delivery.manual);
final seen = <FrameChange>[];
watch.changes.listen(seen.add);

quotes.add((row) => row..set(ticker, 'ACME')..set(quote, 10.5));
quotes.add((row) => row..set(ticker, 'INIT')..set(quote, 3.2));
quotes.set(quote, 0, 11.0);
quotes.deleteRow(1);

watch.flush();
await Future<void>(() {});
seen.single.steps;     // [RowsAdded(0, 2), RowEdited(0, {quote}), RowsRemoved(1, 1)]
seen.single.isCurrent; // true
```

Steps give positions as they were at each step, so applying them in order
keeps a copy exact. `isCurrent` says the table has not moved on since, so
reading just the touched rows gives their latest values. Windows, deletes,
edits and rows streamed in from files all report the same way.

## Undo and redo

Ask a table for a history and every call that adds, deletes or edits rows
becomes a step you can undo and redo. Undo puts deleted rows back where
they were and edited cells back to their old values, and everything kept
current follows: totals, quantiles, sorted indexes, live groups and
watches.

```dart
final note = Column.strings('note');
final notes = DataFrame([note]);
final history = notes.history(limit: 100);

notes.add((row) => row..set(note, 'buy milk'));
notes.add((row) => row..set(note, 'call mum'));
notes.set(note, 0, 'buy oat milk');
notes.deleteRow(1);

history.undo();     // 'call mum' is back
history.undo();     // and it says 'buy milk' again
notes.values(note); // [buy milk, call mum]
history.redo();
notes.values(note); // [buy oat milk, call mum]
```

You set how many steps are kept, and a step costs only what it changed: a
deleted row is a few numbers, an edit its old values. Rows a window lets
go of are not steps and stay gone, and `compact` clears the history, as
it moves every row.

## Rules that refuse bad rows

Give a table rules, as a database has, and it refuses any change that
would break one: a new row, an edit or a streamed batch. The table stays as
it was, so a mistake is caught where it happens instead of turning up in a
total later.

```dart
final sku = Column.strings('sku');
final stock = Column.ints('stock');
final items = DataFrame([sku, stock]);
items.unique([sku]);
items.require(stock.gte(0), name: 'stock is never negative');

items.add((row) => row..set(sku, 'A1')..set(stock, 5));
try {
  items.set(stock, 0, -1);
} on ConstraintViolation catch (error) {
  print(error.message); // Editing row 0 would break stock is never negative
}
items.get(stock, 0); // 5
```

`require` takes any condition, so `customer.foundIn(customers)` keeps
every order pointing at a known customer. Each rule is checked on every
change, which costs about a microsecond per added row, so add only the
rules you need; `drop` removes one.

## Medians and quantiles

The median is the middle value, and the average of the two middle values
when the count is even. A quantile generalizes it: `0.75` is the value
three quarters of the way up, between two values in a straight line. Ask
once and Vectored finds it without sorting the column; track it and it
stays correct on every edit:

```dart
final delay = Column.doubles('delay');
final queue = DataFrame.of([delay.of([4.0, 1.0, 9.0, 7.0])]);

queue.median(delay); // 5.5

queue.track(delay.median()); // kept up to date from now on
queue.add((row) => row.set(delay, 2.0));
queue.median(delay); // 4.0
queue.quantile(delay, 0.75); // 7.0

final perTeam = staff.groupBy([team]).agg([salary.median()]);
perTeam.rowAt(0); // {team: web, salary_median: 70.0}

final quarters = staff.groupBy([team]).agg([salary.quantile(0.25, as: 'low')]);
quarters.rowAt(0); // {team: web, low: 60.0}
```

A tracked quantile keeps every value in two heaps, so it costs memory the
size of the column; it is only kept for the quantiles you track. For a
stream, `RunningMedian` and `RunningQuantile` add and remove values one at
a time:

```dart
final recent = RunningMedian();
final slow = RunningQuantile(0.75);
for (final ms in [120, 340, 95, 80]) {
  recent.add(ms);
  slow.add(ms);
}
slow.value; // 175.0
recent.remove(340);
slow.remove(340);
recent.value; // 95.0
slow.value; // 107.5
```

## Top values of a stream

`RunningTop` keeps the largest values seen so far, and `RunningBottom` the
smallest, in memory that never grows past the count you ask for. A new
value costs at most about `log count` steps:

```dart
final longest = RunningTop<int>(3);
for (final ms in [120, 340, 95, 800, 101, 450]) {
  longest.add(ms);
}
longest.values; // [800, 450, 340]

final worst = RunningTop<(String, int)>(1,
    compare: (a, b) => a.$2.compareTo(b.$2));
worst.addAll([('login', 120), ('search', 900), ('cart', 300)]);
worst.values; // [(search, 900)]
```

## Multisets

`Multiset` counts copies of values, adding and removing in constant time,
and combines with the same multiset logic as tables. `bag[x]` reads how
many copies of `x` it holds, `<=` and `>=` compare as subsets and
supersets, and `==` compares counts.

```dart
final tags = Multiset.of(['dart', 'flutter', 'dart', 'web']);
tags['dart'];                              // 2
tags.union(Multiset.of(['dart', 'dart', 'dart'])).toMap(); // {dart: 3, flutter: 1, web: 1}
tags.mostCommon(1);                        // [(dart, 2)]
Multiset.of(['dart', 'web']) < tags;       // true: a subset holding less
tags == Multiset.of(['web', 'dart', 'flutter', 'dart']); // true
```

For the most frequent values of a stream, `Multiset.ranked()` keeps its
values ranked as counts rise and fall, so `mostCommon` is instant. Each
change costs a little more, so ranking is yours to switch on:

```dart
final codes = Multiset<int>.ranked();
for (final code in [500, 404, 500, 200, 500, 404]) {
  codes.add(code);
}
codes.remove(500, 2); // events leaving a window
codes.mostCommon(2);  // [(404, 2), (200, 1)]
```

Equal counts rank by how long a value has held its count: `200` has had
one copy longer than `500`, which only just dropped to one.

Tables count into one directly, as in `orders.multiset(country)`.

## Vectors

`Vector` does vector maths with operators: add, subtract, scale and take
dot products.

```dart
final a = Vector([1, 2, 3]);
final b = Vector([4, 5, 6]);

a + b;                    // Vector([5.0, 7.0, 9.0])
a * 2;                    // Vector([2.0, 4.0, 6.0])
a.dot(b);                 // 32.0
Vector([3, 4]).length;    // 5.0
Vector([1, 0]).proj(Vector([2, 3])); // Vector([2.0, 0.0])
```

Vectors work on SIMD lanes, two numbers at a time, so dot products over
long vectors run about twice as fast as a plain loop.

Tables and vectors meet both ways. A column becomes one long vector, a row
across several columns becomes a point, and a vector fills a row.

```dart
final px = Column.doubles('px');
final py = Column.doubles('py');
final plane = DataFrame([px, py]);

plane.add((row) => row.setVector([px, py], Vector([3, 4])));
plane.add((row) => row.setVector([px, py], Vector([6, 8])));

plane.rowVector([px, py], 1);            // Vector([6.0, 8.0])
plane.vector(px).dot(plane.vector(py));   // 60.0
plane.rowVectors([px, py]).last.length;   // 10.0
```


## License

Vectored is free software under the
[GNU Affero General Public License v3](LICENSE). Use it, change it and
share it, in commercial work too, as long as the program using it is
released under the AGPL as well, including programs people only reach over
a network.

For closed-source apps and services, a commercial license is available
instead: open an issue on
[GitHub](https://github.com/hshmp/vectored/issues) titled "Commercial
license" to talk terms.

Contributions are welcome under the terms in
[CONTRIBUTING.md](CONTRIBUTING.md).
