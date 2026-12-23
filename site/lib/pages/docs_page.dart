import 'package:jaspr/jaspr.dart';
import 'package:jaspr_router/jaspr_router.dart';

import '../components/dart_code_block.dart';
import '../components/md_button.dart';
import '../components/md_cascade.dart';
import '../components/md_icon.dart';
import '../components/scroll_helper.dart';
import '../theme/site_base.dart';

class _DocBlock {
  final String id;
  final String heading;
  final List<Component> body;
  final String? codeTitle;
  final String? codeFilename;
  final String? snippet;
  final List<String>? tableHeaders;
  final List<List<String>>? tableRows;

  const _DocBlock({
    required this.id,
    required this.heading,
    required this.body,
    this.codeTitle,
    this.codeFilename,
    this.snippet,
    this.tableHeaders,
    this.tableRows,
  });
}

class _DocChapter {
  final String id;
  final String title;
  final String icon;
  final List<Component> lead;
  final List<_DocBlock> blocks;

  const _DocChapter({
    required this.id,
    required this.title,
    required this.icon,
    required this.lead,
    required this.blocks,
  });
}

Component _ic(String source) => code(classes: 'md-inline-code', [text(source)]);

final _docChapters = [
  _DocChapter(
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
        id: 'schema-tables',
        heading: 'Schema and tables',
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

people.schema;                // {age: int, name: String}
people.get(age, 0);           // 36
people.rowAt(0);              // {age: 36, name: ada}
people.column(name).toList(); // [ada, grace, linus]''',
      ),
      _DocBlock(
        id: 'column-types',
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
          ['Column.dateTimes / dates / durations', 'Packed 64-bit ints', 'Calendar and time-series queries'],
        ],
      ),
    ],
  ),
  _DocChapter(
    id: 'live-mutations',
    title: 'Live mutations',
    icon: 'edit',
    lead: [
      text('Edit cells, append rows, and delete matching rows in place. Tracked totals, live '),
      _ic('groupBy'),
      text(', sorted indexes, and range trees stay current without rebuilding the table.'),
    ],
    blocks: [
      _DocBlock(
        id: 'in-place-mutations',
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
        id: 'selective-tracking',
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
  _DocChapter(
    id: 'queries',
    title: 'Queries',
    icon: 'filter_list',
    lead: [
      text('Build typed predicates directly from column handles, read zero-copy views, and sort or extract top-K rows with explicit null placement.'),
    ],
    blocks: [
      _DocBlock(
        id: 'filtering-views',
        heading: 'Filtering and views',
        body: [
          text('Combine predicates with '),
          _ic('&'),
          text(', '),
          _ic('|'),
          text(', and '),
          _ic('~'),
          text('. Text columns offer '),
          _ic('contains'),
          text(' (plain '),
          _ic('String'),
          text(' or '),
          _ic('RegExp'),
          text('), '),
          _ic('startsWith'),
          text(', and '),
          _ic('endsWith'),
          text('. Use '),
          _ic('view'),
          text(' instead of '),
          _ic('filter'),
          text(' when you only need read-only aggregates without copying.'),
        ],
        codeTitle: 'Typed filters and zero-copy views',
        codeFilename: 'dart',
        snippet: '''final active = people.filter(
  age.gt(30) & name.contains(RegExp(r'^[ab]')),
);

// Zero-copy view for fast read-only aggregates
final totalOver30 = people.view(age.gt(30)).sum(age);''',
      ),
      _DocBlock(
        id: 'sorting-topk',
        heading: 'Sorting and top-K',
        body: [
          text('Sort by any combination of columns or virtual expressions using '),
          _ic('.asc'),
          text(' and '),
          _ic('.desc'),
          text(', with '),
          _ic('.nullsFirst'),
          text(' or '),
          _ic('.nullsLast'),
          text('. When you only need the first K rows, '),
          _ic('top'),
          text(' avoids sorting the rest of the table.'),
        ],
        codeTitle: 'Stable sort and partial top-K',
        codeFilename: 'dart',
        snippet: '''final ordered = people.sort([age.desc, name.asc.nullsFirst]);
final youngest5 = people.top(5, [age.asc]);''',
      ),
    ],
  ),
  _DocChapter(
    id: 'expressions',
    title: 'Expressions',
    icon: 'functions',
    lead: [
      text('Combine columns with standard Dart arithmetic to build virtual '),
      _ic('Expr<T>'),
      text(' columns and live derived formulas over tracked aggregates.'),
    ],
    blocks: [
      _DocBlock(
        id: 'virtual-columns',
        heading: 'Virtual columns',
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
        codeTitle: 'Virtual expressions and conditionals',
        codeFilename: 'dart',
        snippet: '''final price = Column.doubles('price');
final qty = Column.ints('qty');
final revenue = price * qty;

orders.track(revenue);
orders.filter(revenue > 100);
orders.sort([revenue.desc]);

// Conditional expression and null fallback
final charged = (revenue * 0.9).where(qty >= 3, otherwise: revenue);''',
      ),
      _DocBlock(
        id: 'derived-formulas',
        heading: 'Derived formulas',
        body: [
          text('Compose tracked column aggregates with arithmetic operators and evaluate them on demand with '),
          _ic('compute'),
          text(' in constant time.'),
        ],
        codeTitle: 'Tracked aggregate formulas',
        codeFilename: 'dart',
        snippet: '''final spread = price.max() - price.min();
final weightedAvg = revenue.sum() / qty.sum();

orders.compute(spread);
orders.compute(weightedAvg);''',
      ),
    ],
  ),
  _DocChapter(
    id: 'live-structures',
    title: 'Live structures',
    icon: 'tune',
    lead: [
      text('Keep sorted order, grouped aggregations, and arbitrary row-range queries current automatically as mutations arrive.'),
    ],
    blocks: [
      _DocBlock(
        id: 'sorted-indexes',
        heading: 'Sorted indexes',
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
          text(' views as rows change.'),
        ],
        codeTitle: 'Live SortedIndex views',
        codeFilename: 'dart',
        snippet: '''final leaders = board.index(points);
leaders.highest(10);
leaders.between(40, 95);''',
      ),
      _DocBlock(
        id: 'live-groupby',
        heading: 'Live groupBy',
        body: [
          _ic('groupBy(...).live(...)'),
          text(' maintains grouped totals and derived group formulas incrementally, updating only the touched group on each edit.'),
        ],
        codeTitle: 'LiveGroupBy with derived group formulas',
        codeFilename: 'dart',
        snippet: '''final average = salary.mean();
final byTeam = staff.groupBy([team]).live([
  Agg.count(),
  average,
  (salary.max() - salary.min()).named('spread'),
]);

staff.set(salary, 0, 125);
byTeam.toFrame(); // already updated''',
      ),
      _DocBlock(
        id: 'range-trees',
        heading: 'Range trees',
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
  _DocChapter(
    id: 'algebra',
    title: 'Algebra',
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
        id: 'algebraic-hierarchy',
        heading: 'Algebraic hierarchy',
        body: [
          text('The more laws your aggregation satisfies, the cheaper deletes and sliding windows become. Check your laws in tests with '),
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
        id: 'custom-aggregates',
        heading: 'Custom aggregates',
        body: [
          text('Define an invertible '),
          _ic('CommGroup'),
          text(' to track custom counts, moments, or weighted states in O(1) across inserts, edits, and deletes.'),
        ],
        codeTitle: 'Custom CommGroup tracked on a column',
        codeFilename: 'dart',
        snippet: '''final acceptedCount = CommGroup<bool, int, int>.of(
  identity: 0,
  lift: (ok) => ok ? 1 : 0,
  combine: (a, b) => a + b,
  inverse: (a) => -a,
  result: (s) => s,
);

runs.track(acceptedCount.over(accepted));
runs.compute(acceptedCount.over(accepted));''',
      ),
      _DocBlock(
        id: 'sliding-windows',
        heading: 'Sliding windows',
        body: [
          text('Pass '),
          _ic('steady: true'),
          text(' to '),
          _ic('SlidingWindow'),
          text(' for worst-case O(1) per step via DABA Lite when tail latency matters.'),
        ],
        codeTitle: 'Worst-case O(1) SlidingWindow',
        codeFilename: 'dart',
        snippet: '''final peak = SlidingWindow(Monoids.max<num>(), steady: true);
for (final ms in [120, 340, 95, 80]) {
  peak.add(ms);
  if (peak.length > 3) peak.removeOldest();
}
peak.result; // 340''',
      ),
    ],
  ),
  _DocChapter(
    id: 'combining-data',
    title: 'Combining data',
    icon: 'table_chart',
    lead: [
      text('Hash joins, zero-copy '),
      _ic('concat'),
      text(', multiset row algebra that preserves multiplicity, standalone '),
      _ic('Multiset<T>'),
      text(', and packed temporal columns.'),
    ],
    blocks: [
      _DocBlock(
        id: 'hash-joins',
        heading: 'Hash joins',
        body: [
          text('Control unmatched rows explicitly with '),
          _ic('Keep.everyLeftRow'),
          text(', '),
          _ic('Keep.onlyMatches'),
          text(', or '),
          _ic('Keep.everyKey'),
          text('. Semi-joins and anti-joins compose cleanly with '),
          _ic('foundIn'),
          text('.'),
        ],
        codeTitle: 'Hash joins and foundIn filters',
        codeFilename: 'dart',
        snippet: '''final named = sales.join(
  customers,
  on: [customerId],
  keep: Keep.everyLeftRow,
);

// Anti-join filter
sales.filter(~customerId.foundIn(customers));''',
      ),
      _DocBlock(
        id: 'multiset-algebra',
        heading: 'Multiset algebra',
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
        codeTitle: 'Multiset table operations',
        codeFilename: 'dart',
        snippet: '''monday.union(tuesday);               // max(a, b)
monday.intersection(tuesday);        // min(a, b)
monday.difference(tuesday);          // a - min(a, b)
monday.symmetricDifference(tuesday); // |a - b|
monday.distinct(on: [email]);        // explicit deduplication''',
      ),
      _DocBlock(
        id: 'standalone-multiset',
        heading: 'Standalone Multiset',
        body: [
          text('Use '),
          _ic('Multiset<T>'),
          text(' directly for frequency counting or '),
          _ic('Multiset.ranked()'),
          text(' for live top-K queries over changing streams. Extract any column directly via '),
          _ic('table.multiset(column)'),
          text('.'),
        ],
        codeTitle: 'Multiset<T> and ranked top-K',
        codeFilename: 'dart',
        snippet: '''final tags = Multiset.of(['dart', 'flutter', 'dart', 'web']);
tags['dart']; // 2

final codes = Multiset<int>.ranked()..addAll([500, 404, 500, 200]);
codes.mostCommon(1); // [(500, 2)]

orders.multiset(country);''',
      ),
      _DocBlock(
        id: 'dates-durations',
        heading: 'Dates and durations',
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
  _DocChapter(
    id: 'storage',
    title: 'Storage',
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
        id: 'columnar-codecs',
        heading: 'Columnar codecs',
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
        id: 'multicore-wasm',
        heading: 'Multi-core and Wasm',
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
  int _selectedChapter = 0;
  int? _expandedChapter = 0;
  String? _activeBlockId;
  bool _mobileNavOpen = false;
  int _switchCount = 0;
  void Function()? _disposeScrollSpy;

  @override
  void initState() {
    super.initState();
    _bindScrollSpy();
  }

  @override
  void dispose() {
    _disposeScrollSpy?.call();
    super.dispose();
  }

  void _bindScrollSpy() {
    _disposeScrollSpy?.call();
    final ids = [
      for (final b in _docChapters[_selectedChapter].blocks) b.id,
    ];
    _disposeScrollSpy = observeDocSections(ids, (activeId) {
      if (!mounted || _activeBlockId == activeId) return;
      setState(() => _activeBlockId = activeId);
    });
  }

  void _onChapterClick(int index) {
    if (_selectedChapter == index) {
      setState(() {
        _expandedChapter = _expandedChapter == index ? null : index;
      });
      return;
    }
    setState(() {
      _selectedChapter = index;
      _expandedChapter = index;
      _activeBlockId = _docChapters[index].blocks.first.id;
      _mobileNavOpen = false;
      _switchCount++;
    });
    _bindScrollSpy();
    scrollToTop();
  }

  void _selectSubheading(int chapterIndex, String blockId) {
    final switchingChapter = _selectedChapter != chapterIndex;
    setState(() {
      _selectedChapter = chapterIndex;
      _expandedChapter = chapterIndex;
      _activeBlockId = blockId;
      _mobileNavOpen = false;
      if (switchingChapter) _switchCount++;
    });
    if (switchingChapter) {
      _bindScrollSpy();
    }
    scrollToElementById(blockId);
  }

  void _goToChapter(int index) {
    if (_selectedChapter == index) return;
    setState(() {
      _selectedChapter = index;
      _expandedChapter = index;
      _activeBlockId = _docChapters[index].blocks.first.id;
      _mobileNavOpen = false;
      _switchCount++;
    });
    _bindScrollSpy();
    scrollToTop();
  }

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final current = _docChapters[_selectedChapter];
    final prevChapter =
        _selectedChapter > 0 ? _docChapters[_selectedChapter - 1] : null;
    final nextChapter = _selectedChapter < _docChapters.length - 1
        ? _docChapters[_selectedChapter + 1]
        : null;
    final activeBlockId = _activeBlockId ?? current.blocks.first.id;

    final pageCascade = CascadeTrack(stepMs: 65);
    final articleCascade = CascadeTrack(
      start: _switchCount == 0 ? 2 : 0,
      stepMs: 55,
    );

    yield div(classes: 'md-page docs-page', [
      div(classes: 'docs-layout', [
        pageCascade.item(
          div(classes: 'docs-page__header', [
            h1(classes: 'section__title', [text('Documentation')]),
            p(classes: 'section__desc', [
              text('Core concepts, live data structures, codecs, and reference patterns for '),
              _ic('package:vectored'),
              text('.'),
            ]),
          ]),
          classes: 'docs-slot--header',
        ),
        pageCascade.item(
          aside(
            classes: 'docs-rail docs-rail--left',
            attributes: {'aria-label': 'Documentation chapters'},
            [
              nav(
                classes: _mobileNavOpen
                    ? 'md-card docs-nav docs-nav--mobile-open'
                    : 'md-card docs-nav',
                [
                  button(
                    type: ButtonType.button,
                    classes: 'docs-nav__mobile-bar md-ripple-host',
                    attributes: {
                      'aria-expanded': '$_mobileNavOpen',
                    },
                    events: {
                      'click': (_) =>
                          setState(() => _mobileNavOpen = !_mobileNavOpen),
                    },
                    [
                      span(classes: 'docs-nav__mobile-current', [
                        MdIcon(current.icon, size: 18),
                        span(classes: 'docs-nav__label', [text(current.title)]),
                      ]),
                      MdIcon(
                        'expand_more',
                        size: 20,
                        classes: _mobileNavOpen
                            ? 'docs-nav__chevron docs-nav__chevron--open'
                            : 'docs-nav__chevron',
                      ),
                    ],
                  ),
                  div(classes: 'docs-nav__body', [
                    div(classes: 'docs-nav__body-inner', [
                      for (var i = 0; i < _docChapters.length; i++)
                        _buildChapterAccordion(
                          i,
                          _docChapters[i],
                          isSelected: i == _selectedChapter,
                          isExpanded: i == _expandedChapter,
                          activeBlockId: activeBlockId,
                        ),
                    ]),
                  ]),
                ],
              ),
            ],
          ),
          classes: 'docs-slot--left',
        ),
        article(
          key: ValueKey('${current.id}-$_switchCount'),
          classes: _switchCount > 0
              ? 'md-card md-card--elevated docs-article docs-slot--article md-cascade-play'
              : 'md-card md-card--elevated docs-article docs-slot--article',
          articleCascade.items([
            div(classes: 'docs-article__header', [
              h2([text(current.title)]),
              p(classes: 'docs-article__lead', current.lead),
            ]),
            for (final block in current.blocks) _buildBlock(block),
            div(classes: 'docs-pager', [
              if (prevChapter != null)
                MdButton(
                  label: prevChapter.title,
                  icon: 'chevron_left',
                  variant: MdButtonVariant.outlined,
                  onPressed: () => _goToChapter(_selectedChapter - 1),
                )
              else
                div([]),
              if (nextChapter != null)
                MdButton(
                  label: nextChapter.title,
                  trailingIcon: 'chevron_right',
                  variant: MdButtonVariant.tonal,
                  onPressed: () => _goToChapter(_selectedChapter + 1),
                ),
            ]),
          ]),
        ),
        pageCascade.item(
          aside(
            classes: 'docs-rail docs-rail--right',
            attributes: {'aria-label': 'On this page'},
            [
              div(classes: 'md-card docs-toc', [
                div(classes: 'docs-toc__head', [
                  span(classes: 'docs-toc__title', [text('On this page')]),
                  span(classes: 'num docs-toc__count', [
                    text('${_selectedChapter + 1}/${_docChapters.length}'),
                  ]),
                ]),
                div(classes: 'docs-toc__list', [
                  for (final block in current.blocks)
                    button(
                      type: ButtonType.button,
                      classes: activeBlockId == block.id
                          ? 'docs-toc__item docs-toc__item--active md-ripple-host'
                          : 'docs-toc__item md-ripple-host',
                      events: {
                        'click': (_) =>
                            _selectSubheading(_selectedChapter, block.id),
                      },
                      [
                        span(classes: 'docs-nav__label', [text(block.heading)]),
                      ],
                    ),
                ]),
              ]),
              div(classes: 'md-card docs-toc docs-toc--links', [
                div(classes: 'docs-toc__head', [
                  span(classes: 'docs-toc__title', [text('Explore')]),
                ]),
                div(classes: 'docs-toc__actions', [
                  Link(
                    to: sitePath('/playground'),
                    classes: 'docs-toc__link md-ripple-host',
                    child: span(classes: 'docs-toc__link-inner', [
                      const MdIcon('play_arrow', size: 17),
                      span(classes: 'docs-nav__label', [text('Live playground')]),
                    ]),
                  ),
                  Link(
                    to: sitePath('/benchmarks'),
                    classes: 'docs-toc__link md-ripple-host',
                    child: span(classes: 'docs-toc__link-inner', [
                      const MdIcon('bar_chart', size: 17),
                      span(classes: 'docs-nav__label', [text('Benchmarks')]),
                    ]),
                  ),
                  a(
                    href: 'https://github.com/hshmp/vectored',
                    target: Target.blank,
                    attributes: {'rel': 'noopener noreferrer'},
                    classes: 'docs-toc__link md-ripple-host',
                    [
                      span(classes: 'docs-toc__link-inner', [
                        const MdIcon('arrow_forward', size: 17),
                        span(classes: 'docs-nav__label', [text('Source on GitHub')]),
                      ]),
                    ],
                  ),
                ]),
              ]),
            ],
          ),
          classes: 'docs-slot--right',
        ),
      ]),
    ]);
  }

  Component _buildChapterAccordion(
    int index,
    _DocChapter chapter, {
    required bool isSelected,
    required bool isExpanded,
    required String activeBlockId,
  }) {
    return div(
      classes: isExpanded ? 'docs-acc docs-acc--open' : 'docs-acc',
      [
        button(
          type: ButtonType.button,
          classes: isSelected
              ? 'docs-acc__trigger docs-acc__trigger--active md-ripple-host'
              : 'docs-acc__trigger md-ripple-host',
          attributes: {
            'aria-expanded': '$isExpanded',
          },
          events: {
            'click': (_) => _onChapterClick(index),
          },
          [
            MdIcon(chapter.icon, size: 18),
            span(classes: 'docs-nav__label', [text(chapter.title)]),
            MdIcon(
              'expand_more',
              size: 18,
              classes: isExpanded
                  ? 'docs-nav__chevron docs-nav__chevron--open'
                  : 'docs-nav__chevron',
            ),
          ],
        ),
        div(classes: 'docs-acc__panel', [
          div(classes: 'docs-acc__list', [
            for (final block in chapter.blocks)
              button(
                type: ButtonType.button,
                classes: isSelected && activeBlockId == block.id
                    ? 'docs-acc__sub docs-acc__sub--active md-ripple-host'
                    : 'docs-acc__sub md-ripple-host',
                events: {
                  'click': (_) => _selectSubheading(index, block.id),
                },
                [
                  span(classes: 'docs-nav__label', [text(block.heading)]),
                ],
              ),
          ]),
        ]),
      ],
    );
  }

  Component _buildBlock(_DocBlock block) {
    return section(id: block.id, classes: 'docs-block', [
      h3(classes: 'docs-block__heading', [text(block.heading)]),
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
