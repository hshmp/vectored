import 'package:jaspr/jaspr.dart';

import '../components/dart_code_block.dart';
import '../components/md_button.dart';
import '../components/md_cascade.dart';
import '../components/md_icon.dart';

class _DocBlock {
  final String? heading;
  final List<Component> body;
  final String? codeTitle;
  final String? codeFilename;
  final String? snippet;
  final List<String>? tableHeaders;
  final List<List<String>>? tableRows;

  const _DocBlock({
    this.heading,
    required this.body,
    this.codeTitle,
    this.codeFilename,
    this.snippet,
    this.tableHeaders,
    this.tableRows,
  });
}

class _DocSection {
  final String id;
  final String title;
  final String icon;
  final List<Component> lead;
  final List<_DocBlock> blocks;

  const _DocSection({
    required this.id,
    required this.title,
    required this.icon,
    required this.lead,
    required this.blocks,
  });
}

Component _ic(String source) => code(classes: 'md-inline-code', [text(source)]);

final _docSections = [
  _DocSection(
    id: 'getting-started',
    title: 'Getting started',
    icon: 'play_arrow',
    lead: [
      text('Declare typed '),
      _ic('Column'),
      text(' handles once, build a '),
      _ic('DataFrame'),
      text(', and catch schema or type mistakes at compile time with zero runtime dependencies.'),
    ],
    blocks: [
      _DocBlock(
        heading: 'Declare columns and create a table',
        body: [
          text('Each column carries its Dart type. Passing a '),
          _ic('String'),
          text(' into an '),
          _ic('ints'),
          text(' column or calling text filters on numbers fails at compile time.'),
        ],
        codeTitle: 'Typed schema and DataFrame.of',
        codeFilename: 'lib/example.dart',
        snippet: '''import 'package:vectored/vectored.dart';

final age = Column.ints('age');
final name = Column.strings('name');

final people = DataFrame.of([
  age.of([36, 45, 29]),
  name.of(['ada', 'grace', 'linus']),
]);

people.schema;               // {age: int, name: String}
people.get(age, 0);          // 36
people.rowAt(0);             // {age: 36, name: ada}
people.column(name).toList(); // [ada, grace, linus]''',
      ),
      _DocBlock(
        heading: 'Column storage types',
        body: [
          text('Pick 32-bit packed columns for speed or 64-bit columns for full precision and timestamps. Mark any column '),
          _ic('.nullable'),
          text(' when values can be missing.'),
        ],
        tableHeaders: ['Constructor', 'Backing store', 'Typical use'],
        tableRows: [
          ['Column.ints', '32-bit Int32List', 'Counts, ages, compact IDs'],
          ['Column.longs', '64-bit Int64List', 'Large IDs, microsecond timestamps'],
          ['Column.floats', '32-bit Float32List (SIMD)', 'Fast numeric columns, vectors'],
          ['Column.doubles', '64-bit Float64List', 'Prices, exact decimal math'],
          ['Column.strings', 'Packed UTF-8 bytes + offsets', 'Labels, text search, keys'],
          ['Column.bools', '1-bit Bitset', 'Flags, masks, accepted status'],
          ['Column.dateTimes / dates / durations', 'Packed 64-bit ints', 'Calendar & time-series queries'],
        ],
      ),
    ],
  ),
  _DocSection(
    id: 'live-editing',
    title: 'Live editing & totals',
    icon: 'edit',
    lead: [
      text('Edit cells, append rows, and delete matching rows in place. Tracked totals, live '),
      _ic('groupBy'),
      text(', sorted indexes, and range trees stay current without rebuilding the table.'),
    ],
    blocks: [
      _DocBlock(
        heading: 'In-place mutations',
        body: [
          text('Use '),
          _ic('add'),
          text(', '),
          _ic('set'),
          text(', '),
          _ic('update'),
          text(', '),
          _ic('deleteRow'),
          text(', and '),
          _ic('deleteWhere'),
          text('. Multi-cell '),
          _ic('update'),
          text(' validates every value first so bad inputs leave the table unchanged.'),
        ],
        codeTitle: 'Live edits with instant aggregates',
        codeFilename: 'dart',
        snippet: '''people.add((row) => row
  ..set(age, 52)
  ..set(name, 'barbara'));

people.set(age, 0, 37);
people.update(1, (row) => row
  ..set(age, 60)
  ..set(name, 'barbara liskov'));

people.deleteWhere(age.gt(55));
people.compact(); // rebuilds only chunks with deleted rows

people.count(age); // O(1) once warm
people.sum(age);   // O(1)
people.mean(age);  // O(1)
people.max(age);   // O(1)''',
      ),
      _DocBlock(
        heading: 'Selective tracking',
        body: [
          text('Numeric columns are tracked lazily on first read. Pass '),
          _ic('tracked:'),
          text(' when creating a table to restrict default tracking, or toggle anytime with '),
          _ic('track'),
          text(' and '),
          _ic('untrack'),
          text('.'),
        ],
        codeTitle: 'Control which columns stay warm',
        codeFilename: 'dart',
        snippet: '''final sensor = Column.ints('sensor');
final reading = Column.doubles('reading');

final log = DataFrame([sensor, reading], tracked: [reading]);
log.track(reading * 2);
log.untrack(reading);''',
      ),
    ],
  ),
  _DocSection(
    id: 'filtering-sorting',
    title: 'Filtering & sorting',
    icon: 'filter_list',
    lead: [
      text('Build typed conditions straight from column handles with '),
      _ic('&'),
      text(', '),
      _ic('|'),
      text(', and '),
      _ic('~'),
      text('. Use '),
      _ic('view'),
      text(' instead of '),
      _ic('filter'),
      text(' when you only need to read results without copying.'),
    ],
    blocks: [
      _DocBlock(
        heading: 'Typed conditions and zero-copy views',
        body: [
          text('Text columns offer '),
          _ic('contains'),
          text(' (plain '),
          _ic('String'),
          text(' or '),
          _ic('RegExp'),
          text('), '),
          _ic('startsWith'),
          text(', and '),
          _ic('endsWith'),
          text('. Nullable columns expose '),
          _ic('isNull'),
          text(' and '),
          _ic('isNotNull'),
          text('; boolean columns expose '),
          _ic('isTrue'),
          text(' and '),
          _ic('isFalse'),
          text('.'),
        ],
        codeTitle: 'Filter, view, sort, and top-K',
        codeFilename: 'dart',
        snippet: '''final active = people.filter(
  age.gt(30) & name.contains(RegExp(r'^[ab]')),
);

// Zero-copy view for fast read-only aggregates
final totalOver30 = people.view(age.gt(30)).sum(age);

// Multi-column stable sort and partial top-K
final ordered = people.sort([age.desc, name.asc.nullsFirst]);
final youngest5 = people.top(5, [age.asc]);''',
      ),
    ],
  ),
  _DocSection(
    id: 'expressions',
    title: 'Expressions & formulas',
    icon: 'functions',
    lead: [
      text('Combine columns with normal Dart arithmetic to build virtual '),
      _ic('Expr<T>'),
      text(' columns and live derived formulas over aggregates.'),
    ],
    blocks: [
      _DocBlock(
        heading: 'Virtual column math and conditionals',
        body: [
          text('Expressions work anywhere a column works: in '),
          _ic('filter'),
          text(', '),
          _ic('sort'),
          text(', '),
          _ic('top'),
          text(', '),
          _ic('index'),
          text(', '),
          _ic('groupBy'),
          text(', and '),
          _ic('track'),
          text('. Materialize one as a stored column anytime with '),
          _ic('addColumnFrom'),
          text('.'),
        ],
        codeTitle: 'Column expressions and derived formulas',
        codeFilename: 'dart',
        snippet: '''final price = Column.doubles('price');
final qty = Column.ints('qty');
final revenue = price * qty;

orders.track(revenue);
orders.filter(revenue > 100);
orders.sort([revenue.desc]);

// Conditional expression and null fallback
final charged = (revenue * 0.9).where(qty >= 3, otherwise: revenue);

// Live formulas over tracked aggregates
final spread = price.max() - price.min();
final weightedAvg = revenue.sum() / qty.sum();
orders.compute(spread);
orders.compute(weightedAvg);''',
      ),
    ],
  ),
  _DocSection(
    id: 'indexes-ranges',
    title: 'Indexes, groups & ranges',
    icon: 'tune',
    lead: [
      text('Keep sorted order, grouped aggregations, and arbitrary row-range queries live as mutations arrive.'),
    ],
    blocks: [
      _DocBlock(
        heading: 'Live sorted indexes and live groupBy',
        body: [
          _ic('DataFrame.index'),
          text(' maintains a live '),
          _ic('SortedIndex'),
          text(' for instant '),
          _ic('highest'),
          text(', '),
          _ic('lowest'),
          text(', and '),
          _ic('between'),
          text(' views. '),
          _ic('groupBy(...).live(...)'),
          text(' updates only the touched group on each edit.'),
        ],
        codeTitle: 'SortedIndex and LiveGroupBy',
        codeFilename: 'dart',
        snippet: '''final leaders = board.index(points);
leaders.highest(10);
leaders.between(40, 95);

final average = salary.mean();
final byTeam = staff.groupBy([team]).live([
  Agg.count(),
  average,
  (salary.max() - salary.min()).named('spread'),
]);

staff.set(salary, 0, 125);
byTeam.toFrame(); // already updated''',
      ),
      _DocBlock(
        heading: 'Segment-tree range queries',
        body: [
          _ic('DataFrame.ranges(agg)'),
          text(' backs any aggregation with a '),
          _ic('MirrorSegmentTree'),
          text(' (one leaf per chunk), answering arbitrary slices with '),
          _ic('over(first, last)'),
          text(' and chart histograms with '),
          _ic('buckets(count)'),
          text(' in microseconds.'),
        ],
        codeTitle: 'RangeTotals over any aggregation',
        codeFilename: 'dart',
        snippet: '''final peaks = readings.ranges(level.max());
peaks.over(250000, 750000); // microseconds on 1M rows
peaks.buckets(24);          // 24 equal contiguous slices

// Derived formulas work in ranges too
final spread = readings.ranges(level.max() - level.min());
spread.over(0, 10000);''',
      ),
    ],
  ),
  _DocSection(
    id: 'monoids-windows',
    title: 'Monoids & windows',
    icon: 'speed',
    lead: [
      text('Describe custom aggregations by their algebraic laws so '),
      _ic('DataFrame.track'),
      text(', '),
      _ic('ranges'),
      text(', and '),
      _ic('SlidingWindow'),
      text(' automatically pick the fastest update strategy.'),
    ],
    blocks: [
      _DocBlock(
        heading: 'Algebraic hierarchy',
        body: [
          text('The more laws your aggregation satisfies, the cheaper deletes and sliding windows become. Check your laws with '),
          _ic('Monoids.verify'),
          text('.'),
        ],
        tableHeaders: ['Type', 'Law', 'Delete cost', 'SlidingWindow algorithm'],
        tableRows: [
          ['Monoid', 'Identity + associativity', 'Recompute 1 chunk', 'Two stacks (DABA Lite if steady)'],
          ['CommMonoid', 'Order-independent combine', 'Recompute 1 chunk', 'Two stacks (DABA Lite if steady)'],
          ['CommGroup', 'Every state has an inverse', 'O(1) constant time', 'Single running state (O(1))'],
          ['Selective', 'Result is always a or b', 'O(1) unless extreme deleted', 'Monotonic deque'],
        ],
      ),
      _DocBlock(
        heading: 'Custom CommGroup and steady sliding windows',
        body: [
          text('Pass '),
          _ic('steady: true'),
          text(' to '),
          _ic('SlidingWindow'),
          text(' for worst-case O(1) per step via DABA Lite when tail latency matters.'),
        ],
        codeTitle: 'Custom monoid and SlidingWindow',
        codeFilename: 'dart',
        snippet: '''final acceptedCount = CommGroup<bool, int, int>.of(
  identity: 0,
  lift: (ok) => ok ? 1 : 0,
  combine: (a, b) => a + b,
  inverse: (a) => -a,
  result: (s) => s,
);

runs.track(acceptedCount.over(accepted));
runs.compute(acceptedCount.over(accepted));

final peak = SlidingWindow(Monoids.max<num>(), steady: true);
for (final ms in [120, 340, 95, 80]) {
  peak.add(ms);
  if (peak.length > 3) peak.removeOldest();
}
peak.result; // 340''',
      ),
    ],
  ),
  _DocSection(
    id: 'joins-time',
    title: 'Joins, multisets & time',
    icon: 'table_chart',
    lead: [
      text('Hash joins, zero-copy '),
      _ic('concat'),
      text(', true multiset row algebra (preserving multiplicity), standalone '),
      _ic('Multiset<T>'),
      text(', and packed '),
      _ic('DateTime'),
      text(' / '),
      _ic('Duration'),
      text(' columns.'),
    ],
    blocks: [
      _DocBlock(
        heading: 'Joins and multiset algebra',
        body: [
          text('Tables combine with multiset semantics, not set deduplication: every copy of a row counts. For a row appearing '),
          _ic('a'),
          text(' times on the left and '),
          _ic('b'),
          text(' times on the right, nothing is deduplicated behind your back (call '),
          _ic('distinct'),
          text(' explicitly when needed).'),
        ],
        tableHeaders: ['Operation', 'Multiplicity kept', 'Notes'],
        tableRows: [
          ['union', 'max(a, b)', 'Keeps the larger copy count of each row'],
          ['intersection', 'min(a, b)', 'Keeps the smaller copy count of each row'],
          ['difference', 'a - min(a, b)', 'Removes up to b copies from left'],
          ['symmetricDifference', 'max(a, b) - min(a, b)', 'Gap between copy counts on either side'],
          ['concat', 'a + b', 'Zero-copy stack keeping every copy'],
        ],
        codeTitle: 'Joins, multiset ops, and Multiset<T>',
        codeFilename: 'dart',
        snippet: '''final named = sales.join(
  customers,
  on: [customerId],
  keep: Keep.everyLeftRow,
);

// Anti-join filter
sales.filter(~customerId.foundIn(customers));

// Multiset row operations (counts multiplicity)
monday.union(tuesday);               // max(a, b)
monday.intersection(tuesday);        // min(a, b)
monday.difference(tuesday);          // a - min(a, b)
monday.symmetricDifference(tuesday); // |a - b|
monday.distinct(on: [email]);        // explicit deduplication

// Standalone Multiset and ranked stream top-K
final tags = Multiset.of(['dart', 'flutter', 'dart', 'web']);
tags['dart']; // 2
final codes = Multiset<int>.ranked()..addAll([500, 404, 500, 200]);
codes.mostCommon(1); // [(500, 2)]
orders.multiset(country);''',
      ),
      _DocBlock(
        heading: 'Dates, times, and durations',
        body: [
          text('Extract calendar parts, truncate with '),
          _ic('startOf'),
          text(', shift zones with '),
          _ic('.local'),
          text(' or '),
          _ic('.atOffset'),
          text(', and parse text explicitly via '),
          _ic('toDate(formats:)'),
          text('.'),
        ],
        codeTitle: 'Temporal columns and expressions',
        codeFilename: 'dart',
        snippet: '''final placed = Column.dateTimes('placed');
final wait = Column.durations('wait');

deliveries.filter(placed.hour >= 18);
deliveries.groupBy([placed.local.date]).agg([wait.mean()]);
deliveries.values(placed.format('EEE HH:mm'));

final parsed = raw.toDate(formats: ['yyyy-MM-dd', 'dd/MM/yyyy']);''',
      ),
    ],
  ),
  _DocSection(
    id: 'files-parallel',
    title: 'Files, codecs & parallel',
    icon: 'description',
    lead: [
      text('Read CSV, JSON, Arrow, Parquet (with pure-Dart Zstd, Snappy, LZ4), and the zero-copy '),
      _ic('.vctr'),
      text(' format, optionally scaled across cores with '),
      _ic('WorkerPool'),
      text('.'),
    ],
    blocks: [
      _DocBlock(
        heading: 'Columnar codecs and the .vctr format',
        body: [
          text('Readers decode straight into typed column sinks with no per-row maps. '),
          _ic('.vctr'),
          text(' stores 64-byte-aligned chunks plus tracked totals and supports append-only '),
          _ic('saveChanges()'),
          text('.'),
        ],
        codeTitle: 'CSV, Arrow, Parquet, and .vctr',
        codeFilename: 'dart',
        snippet: '''final weather = DataFrame.fromCsv(csvBytes, [city, temp]);
final fromParquet = DataFrame.fromParquet(parquetBytes);
final arrowBytes = weather.toArrow();

// Append-only zero-copy .vctr files
final onDisk = VectoredFile.open('weather.vctr');
onDisk.add((row) => row..set(city, 'rome')..set(temp, 12.5));
onDisk.saveChanges();''',
      ),
      _DocBlock(
        heading: 'Multi-core execution & WebAssembly',
        body: [
          text('On Dart VM and native builds, pass an explicit '),
          _ic('WorkerPool'),
          text(' to spread readers, filters, joins, and '),
          _ic('groupBy'),
          text(' across CPU cores. On the web, compile with '),
          _ic('dart compile wasm'),
          text(' (native 64-bit '),
          _ic('Int64List'),
          text(' support; single-core mode automatically stubs '),
          _ic('dart:io'),
          text(' and '),
          _ic('dart:ffi'),
          text(').'),
        ],
        codeTitle: 'Explicit multi-core WorkerPool',
        codeFilename: 'dart',
        snippet: '''final pool = await WorkerPool.start(Platform.numberOfProcessors);
try {
  final big = DataFrame.fromParquet(bytes, workers: pool);
  final summary = big.groupBy([region]).agg([amount.sum()]);
} finally {
  await pool.close();
}''',
      ),
    ],
  ),
];

class DocsPage extends StatefulComponent {
  const DocsPage({super.key});

  @override
  State<DocsPage> createState() => _DocsPageState();
}

class _DocsPageState extends State<DocsPage> {
  int _selected = 0;
  int _switchCount = 0;

  void _selectSection(int index) {
    if (_selected == index) return;
    setState(() {
      _selected = index;
      _switchCount++;
    });
  }

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final current = _docSections[_selected];
    final prevSection = _selected > 0 ? _docSections[_selected - 1] : null;
    final nextSection =
        _selected < _docSections.length - 1 ? _docSections[_selected + 1] : null;

    final pageCascade = CascadeTrack(stepMs: 65);
    final articleCascade = CascadeTrack(
      start: _switchCount == 0 ? 2 : 0,
      stepMs: 55,
    );

    yield div(classes: 'md-page', [
      pageCascade.item(
        div(classes: 'section__header', [
          div([
            h1(classes: 'section__title', [text('Documentation')]),
            p(classes: 'section__desc', [
              text('Core concepts, live data structures, codecs, and reference patterns for '),
              _ic('package:vectored'),
              text('.'),
            ]),
          ]),
        ]),
      ),
      div(classes: 'docs-layout', [
        pageCascade.item(
          nav(
            classes: 'md-card docs-nav',
            attributes: {'aria-label': 'Documentation sections'},
            [
              for (var i = 0; i < _docSections.length; i++)
                button(
                  type: ButtonType.button,
                  classes: i == _selected
                      ? 'docs-nav__btn docs-nav__btn--active md-ripple-host'
                      : 'docs-nav__btn md-ripple-host',
                  events: {
                    'click': (_) => _selectSection(i),
                  },
                  [
                    MdIcon(_docSections[i].icon, size: 18),
                    span([text(_docSections[i].title)]),
                  ],
                ),
            ],
          ),
        ),
        article(
          key: ValueKey('${current.id}-$_switchCount'),
          classes: _switchCount > 0
              ? 'md-card md-card--elevated docs-article md-cascade-play'
              : 'md-card md-card--elevated docs-article',
          articleCascade.items([
            div(classes: 'docs-article__header', [
              h2([text(current.title)]),
              p(classes: 'docs-article__lead', current.lead),
            ]),
            for (final block in current.blocks) _buildBlock(block),
            div(classes: 'docs-pager', [
              if (prevSection != null)
                MdButton(
                  label: prevSection.title,
                  icon: 'chevron_left',
                  variant: MdButtonVariant.outlined,
                  onPressed: () => _selectSection(_selected - 1),
                )
              else
                div([]),
              if (nextSection != null)
                MdButton(
                  label: nextSection.title,
                  trailingIcon: 'chevron_right',
                  variant: MdButtonVariant.tonal,
                  onPressed: () => _selectSection(_selected + 1),
                ),
            ]),
          ]),
        ),
      ]),
    ]);
  }

  Component _buildBlock(_DocBlock block) {
    return section(classes: 'docs-block', [
      if (block.heading != null) h3(classes: 'docs-block__heading', [text(block.heading!)]),
      p(classes: 'docs-block__body', block.body),
      if (block.tableHeaders != null && block.tableRows != null)
        div(classes: 'md-card docs-table-wrap', [
          table(classes: 'md-table docs-table', [
            thead([
              tr([
                for (final col in block.tableHeaders!) th([text(col)]),
              ]),
            ]),
            tbody([
              for (final row in block.tableRows!)
                tr([
                  for (var i = 0; i < row.length; i++)
                    td([
                      if (i == 0) _ic(row[i]) else text(row[i]),
                    ]),
                ]),
            ]),
          ]),
        ]),
      if (block.snippet != null)
        DartCodeBlock(
          title: block.codeTitle ?? 'Example',
          filename: block.codeFilename,
          source: block.snippet!,
        ),
    ]);
  }
}
