import 'package:jaspr/jaspr.dart';
import 'package:jaspr_router/jaspr_router.dart';

import '../components/dart_code_block.dart';
import '../components/editable_workbench.dart';
import '../components/md_cascade.dart';
import '../components/md_icon.dart';
import '../theme/site_base.dart';

const _quickStartSnippet = '''final price = Column.doubles('price');
final qty = Column.ints('qty');

final orders = DataFrame.of([
  price.of([2.5, 4.0, 10.0]),
  qty.of([4, 1, 3]),
]);

final revenue = price * qty;
orders.track(revenue);
orders.set(qty, 1, 5);
orders.sum(revenue); // instant''';

class HomePage extends StatelessComponent {
  const HomePage({super.key});

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final cascade = CascadeTrack(stepMs: 70);

    yield div(classes: 'md-page', [
      section(classes: 'hero', [
        cascade.item(
          div([
            h1(classes: 'hero__title', [
              text('The Dart data table that '),
              span(classes: 'hero__accent', [text('keeps up')]),
            ]),
            p(classes: 'hero__subtitle', [
              text(
                'Edit rows in place while totals, sorted indexes, live groups, '
                'and range queries stay current automatically. Pure Dart with '
                'compile-time column types.',
              ),
            ]),
            div(classes: 'hero__actions', [
              Link(
                to: sitePath('/playground'),
                classes: 'md-btn md-btn--contained md-ripple-host',
                child: span(
                  styles: Styles(raw: {
                    'display': 'inline-flex',
                    'align-items': 'center',
                    'gap': '8px',
                  }),
                  [
                    const MdIcon('play_arrow', size: 20),
                    text('Open playground'),
                  ],
                ),
              ),
              Link(
                to: sitePath('/docs'),
                classes: 'md-btn md-btn--outlined md-ripple-host',
                child: span(
                  styles: Styles(raw: {
                    'display': 'inline-flex',
                    'align-items': 'center',
                    'gap': '8px',
                  }),
                  [
                    const MdIcon('description', size: 18),
                    text('Read docs'),
                  ],
                ),
              ),
            ]),
          ]),
        ),
        cascade.item(
          const DartCodeBlock(
            title: 'Quick start',
            filename: 'lib/main.dart',
            source: _quickStartSnippet,
          ),
        ),
      ]),
      section(classes: 'section', [
        cascade.item(
          div(classes: 'section__header', [
            div([
              h2(classes: 'section__title', [text('Live WebAssembly DataFrame')]),
              p(classes: 'section__desc', [
                text('Powered directly by '),
                code(classes: 'md-inline-code', [text('package:vectored')]),
                text(
                  ' running in your browser. Edit submissions, switch up to '
                  '100,000 rows, burst 250 live mutations, or scrub the segment tree sliders.',
                ),
              ]),
            ]),
            Link(
              to: sitePath('/playground'),
              classes: 'md-btn md-btn--text md-ripple-host',
              child: span(
                styles: Styles(raw: {
                  'display': 'inline-flex',
                  'align-items': 'center',
                  'gap': '6px',
                }),
                [
                  text('Full playground'),
                  const MdIcon('arrow_forward', size: 18),
                ],
              ),
            ),
          ]),
        ),
        cascade.item(const EditableWorkbench(compact: true)),
      ]),
      section(classes: 'section', [
        cascade.item(
          div(classes: 'section__header', [
            div([
              h2(classes: 'section__title', [text('Built around live updates')]),
              p(classes: 'section__desc', [
                text('Core capabilities running natively in WebAssembly.'),
              ]),
            ]),
          ]),
        ),
        div(
          classes: 'feature-grid',
          cascade.items([
            _featureCard(
              icon: 'edit',
              title: 'In-place editing',
              body:
                  'Add, update, and delete rows without rebuilding the table. '
                  'Chunked storage isolates mutations cleanly.',
            ),
            _featureCard(
              icon: 'functions',
              title: 'Algebraic aggregates',
              body:
                  'Monoids, commutative groups, and selective folds keep sums, '
                  'averages, minimums, and custom formulas up to date.',
            ),
            _featureCard(
              icon: 'speed',
              title: 'Microsecond range trees',
              body:
                  'Mirror iterative segment trees answer arbitrary row slices '
                  'and chart buckets immediately as data changes.',
            ),
          ]),
        ),
      ]),
    ]);
  }

  Component _featureCard({
    required String icon,
    required String title,
    required String body,
  }) {
    return div(classes: 'md-card md-card--interactive feature-card', [
      MdIcon(icon, size: 24, classes: 'feature-card__glyph'),
      h3(classes: 'feature-card__title', [text(title)]),
      p(classes: 'feature-card__body', [text(body)]),
    ]);
  }
}
