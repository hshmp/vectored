import 'package:jaspr/jaspr.dart';

/// Material Design 2 switch (`mdc-switch`) for toggling boolean table cells.
class MdSwitch extends StatelessComponent {
  final bool checked;
  final VoidCallback onChanged;
  final String ariaLabel;

  const MdSwitch({
    required this.checked,
    required this.onChanged,
    required this.ariaLabel,
    super.key,
  });

  @override
  Iterable<Component> build(BuildContext context) sync* {
    yield button(
      type: ButtonType.button,
      classes: checked ? 'md-switch md-switch--checked' : 'md-switch',
      attributes: {
        'role': 'switch',
        'aria-checked': '$checked',
        'aria-label': ariaLabel,
      },
      events: {
        'click': (_) => onChanged(),
      },
      [
        span(classes: 'md-switch__track', []),
        span(classes: 'md-switch__thumb-wrap md-ripple-host md-btn--icon', [
          span(classes: 'md-switch__thumb', []),
        ]),
      ],
    );
  }
}
