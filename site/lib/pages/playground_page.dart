import 'package:jaspr/jaspr.dart';

import '../components/editable_workbench.dart';
import '../components/md_cascade.dart';

class PlaygroundPage extends StatelessComponent {
  const PlaygroundPage({super.key});

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final cascade = CascadeTrack(stepMs: 75);

    yield div(classes: 'md-page', [
      cascade.item(
        div(classes: 'section__header', [
          div([
            h1(classes: 'section__title', [text('Playground')]),
            p(classes: 'section__desc', [
              text('Live '),
              code(classes: 'md-inline-code', [text('DataFrame')]),
              text(' compiled to WebAssembly. Test in-place edits, live '),
              code(classes: 'md-inline-code', [text('groupBy')]),
              text(', sorted indexes, and segment-tree ranges on up to 100,000 submissions.'),
            ]),
          ]),
        ]),
      ),
      cascade.item(const EditableWorkbench()),
    ]);
  }
}
