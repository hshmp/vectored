import 'package:jaspr/jaspr.dart';

import '../components/md_cascade.dart';

class _BenchBar {
  final String engine;
  final double ms;
  final bool primary;

  const _BenchBar(this.engine, this.ms, {this.primary = false});
}

class _BenchEntry {
  final String name;
  final String highlight;
  final List<_BenchBar> bars;

  const _BenchEntry({
    required this.name,
    required this.highlight,
    required this.bars,
  });
}

// Measured on 1,000,000 rows (median of 7 runs; edits: 200 per run).
// Source: benchmarks/results/frontier-20261123-181457.md
const _liveBenchmarks = [
  _BenchEntry(
    name: 'Edit a cell then read sum and max (1M rows)',
    highlight: '149x faster than Polars',
    bars: [
      _BenchBar('Vectored', 0.024, primary: true),
      _BenchBar('Polars 1.44', 3.579),
      _BenchBar('DuckDB 1.5', 5.097),
      _BenchBar('Pandas 3.0', 5.102),
    ],
  ),
  _BenchEntry(
    name: 'Sum over rows 250k to 750k (1M rows)',
    highlight: '153x faster than DuckDB',
    bars: [
      _BenchBar('Vectored', 0.011, primary: true),
      _BenchBar('Polars 1.44', 0.075),
      _BenchBar('Pandas 3.0', 0.751),
      _BenchBar('DuckDB 1.5', 1.682),
    ],
  ),
];

const _singleCoreBenchmarks = [
  _BenchEntry(
    name: 'Group by id sum (1M rows, 100k groups, 1 core)',
    highlight: 'Faster than Polars and DuckDB',
    bars: [
      _BenchBar('Vectored', 30.4, primary: true),
      _BenchBar('Polars 1.44', 35.8),
      _BenchBar('DuckDB 1.5', 39.6),
      _BenchBar('Pandas 3.0', 111.4),
    ],
  ),
  _BenchEntry(
    name: 'Distinct whole rows (1M rows, 1 core)',
    highlight: 'Fastest single-core engine',
    bars: [
      _BenchBar('Vectored', 178.8, primary: true),
      _BenchBar('Polars 1.44', 183.1),
      _BenchBar('DuckDB 1.5', 201.1),
      _BenchBar('Pandas 3.0', 303.5),
    ],
  ),
  _BenchEntry(
    name: 'Join 1M x 100k every left row (1 core)',
    highlight: '1.8x faster than Pandas',
    bars: [
      _BenchBar('Vectored', 97.3, primary: true),
      _BenchBar('DuckDB 1.5', 101.7),
      _BenchBar('Pandas 3.0', 170.9),
    ],
  ),
  _BenchEntry(
    name: 'Join 1M x 200k producing 2M rows (1 core)',
    highlight: '1.9x faster than DuckDB',
    bars: [
      _BenchBar('Vectored', 237.4, primary: true),
      _BenchBar('Pandas 3.0', 325.5),
      _BenchBar('DuckDB 1.5', 439.1),
    ],
  ),
];

const _vsPandasBenchmarks = [
  _BenchEntry(
    name: 'Text key join 1M x 50k',
    highlight: '4.7x faster',
    bars: [
      _BenchBar('Vectored', 115.7, primary: true),
      _BenchBar('Pandas 3.0', 539.1),
    ],
  ),
  _BenchEntry(
    name: 'Sort 1M text keys',
    highlight: '4.5x faster',
    bars: [
      _BenchBar('Vectored', 724.0, primary: true),
      _BenchBar('Pandas 3.0', 3222.1),
    ],
  ),
  _BenchEntry(
    name: 'Join 1M x 200k producing 2M rows',
    highlight: '4.4x faster',
    bars: [
      _BenchBar('Vectored', 73.6, primary: true),
      _BenchBar('Pandas 3.0', 325.5),
    ],
  ),
  _BenchEntry(
    name: 'Group by id sum (100k groups)',
    highlight: '3.7x faster',
    bars: [
      _BenchBar('Vectored', 30.4, primary: true),
      _BenchBar('Pandas 3.0', 111.4),
    ],
  ),
  _BenchEntry(
    name: 'Compare filter 1M rows (keeps half)',
    highlight: '3.0x faster',
    bars: [
      _BenchBar('Vectored', 7.2, primary: true),
      _BenchBar('Pandas 3.0', 21.5),
    ],
  ),
];

class BenchmarksPage extends StatefulComponent {
  const BenchmarksPage({super.key});

  @override
  State<BenchmarksPage> createState() => _BenchmarksPageState();
}

class _BenchmarksPageState extends State<BenchmarksPage> {
  int _tab = 0;
  int _tabSwitchCount = 0;

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final entries = switch (_tab) {
      0 => _liveBenchmarks,
      1 => _singleCoreBenchmarks,
      _ => _vsPandasBenchmarks,
    };

    final pageCascade = CascadeTrack(stepMs: 65);
    final rowCascade = CascadeTrack(
      start: _tabSwitchCount == 0 ? 2 : 0,
      stepMs: 65,
    );

    yield div(classes: 'md-page', [
      pageCascade.item(
        div(classes: 'section__header', [
          div([
            h1(classes: 'section__title', [text('Benchmarks')]),
            p(classes: 'section__desc', [
              text(
                'Measured on 1,000,000 rows (median of 7 runs, results materialized). '
                'Lower is faster.',
              ),
            ]),
          ]),
        ]),
      ),
      pageCascade.item(
        div(classes: 'md-tabs', attributes: {'role': 'tablist'}, [
          _tabButton('Live edits and ranges', 0),
          _tabButton('Single-core 1M queries', 1),
          _tabButton('1M-row batch vs Pandas', 2),
        ]),
      ),
      div(
        key: ValueKey('bench-tab-$_tab-$_tabSwitchCount'),
        classes: _tabSwitchCount > 0
            ? 'md-card md-card--elevated bench-list md-cascade-play'
            : 'md-card md-card--elevated bench-list',
        rowCascade.items([for (final entry in entries) _benchRow(entry)]),
      ),
    ]);
  }

  Component _tabButton(String label, int index) {
    final active = _tab == index;
    return button(
      type: ButtonType.button,
      classes: active
          ? 'md-tab md-tab--active md-ripple-host'
          : 'md-tab md-ripple-host',
      events: {
        'click': (_) {
          if (_tab == index) return;
          setState(() {
            _tab = index;
            _tabSwitchCount++;
          });
        },
      },
      [text(label)],
    );
  }

  Component _benchRow(_BenchEntry entry) {
    final maxMs = entry.bars.map((b) => b.ms).reduce((a, b) => a > b ? a : b);

    String fmt(double v) =>
        v < 1 ? '${v.toStringAsFixed(3)} ms' : '${v.toStringAsFixed(1)} ms';
    String pct(double v) =>
        '${(v / maxMs * 100).clamp(1.6, 100).toStringAsFixed(1)}%';

    return div(classes: 'bench-row', [
      div(classes: 'bench-row__label', [
        span([text(entry.name)]),
        span(classes: 'bench-badge', [text(entry.highlight)]),
      ]),
      for (final bar in entry.bars)
        div(classes: 'bench-series', [
          span(
            classes: bar.primary ? 'bench-series__primary' : null,
            [text(bar.engine)],
          ),
          div(classes: 'bench-bar-track', [
            div(
              classes: bar.primary
                  ? 'bench-bar bench-bar--vectored'
                  : 'bench-bar bench-bar--other',
              styles: Styles(raw: {'width': pct(bar.ms)}),
              [],
            ),
          ]),
          span(
            classes: bar.primary ? 'num bench-series__primary' : 'num',
            styles: Styles(raw: {'text-align': 'right'}),
            [text(fmt(bar.ms))],
          ),
        ]),
    ]);
  }
}
