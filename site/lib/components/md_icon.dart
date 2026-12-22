import 'package:jaspr/jaspr.dart';

/// Material Symbols Rounded icon with fixed dimensions and zero-FOUT styling.
class MdIcon extends StatelessComponent {
  final String name;
  final double size;
  final bool filled;
  final String? classes;

  const MdIcon(
    this.name, {
    this.size = 20,
    this.filled = false,
    this.classes,
    super.key,
  });

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final classList = [
      'material-symbols-rounded',
      'md-icon',
      if (filled) 'md-icon--filled',
      if (classes != null && classes!.isNotEmpty) classes!,
    ].join(' ');

    yield span(
      classes: classList,
      attributes: {'aria-hidden': 'true'},
      styles: Styles(raw: {
        '--icon-size': '${size}px',
        'font-size': '${size}px',
      }),
      [text(name)],
    );
  }
}
