import 'package:jaspr/jaspr.dart';

import '../components/editable_workbench.dart';
import '../components/md_cascade.dart';
import '../components/pipeline_studio.dart';

class PlaygroundPage extends StatefulComponent {
  const PlaygroundPage({super.key});

  @override
  State<PlaygroundPage> createState() => _PlaygroundPageState();
}

class _PlaygroundPageState extends State<PlaygroundPage> {
  int _tab = 0;
  int _switchCount = 0;

  void _selectTab(int index) {
    if (_tab == index) return;
    setState(() {
      _tab = index;
      _switchCount++;
    });
  }

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final cascade = CascadeTrack(stepMs: 65);

    yield div(classes: 'md-page', [
      cascade.item(
        div(classes: 'section__header', [
          div([
            h1(classes: 'section__title', [text('Playground')]),
            p(classes: 'section__desc', [
              text('Drop your own Parquet, Arrow, CSV, JSON, or '),
              code(classes: 'md-inline-code', [text('.vctr')]),
              text(' file into WebAssembly, build a live '),
              code(classes: 'md-inline-code', [text('package:vectored')]),
              text(' pipeline, and export directly from the browser.'),
            ]),
          ]),
        ]),
      ),
      cascade.item(
        div(classes: 'md-tabs', attributes: {'role': 'tablist'}, [
          button(
            type: ButtonType.button,
            classes: _tab == 0
                ? 'md-tab md-tab--active md-ripple-host'
                : 'md-tab md-ripple-host',
            events: {'click': (_) => _selectTab(0)},
            [text('Pipeline studio')],
          ),
          button(
            type: ButtonType.button,
            classes: _tab == 1
                ? 'md-tab md-tab--active md-ripple-host'
                : 'md-tab md-ripple-host',
            events: {'click': (_) => _selectTab(1)},
            [text('Live 100k workbench')],
          ),
        ]),
      ),
      div(
        key: ValueKey('playground-tab-$_tab-$_switchCount'),
        classes: _switchCount > 0 ? 'md-cascade-play' : null,
        [
          if (_tab == 0)
            cascade.item(const PipelineStudio())
          else
            cascade.item(const EditableWorkbench()),
        ],
      ),
    ]);
  }
}
