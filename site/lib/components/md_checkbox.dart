import 'package:jaspr/jaspr.dart';

import 'md_icon.dart';

/// Material Design 2 / MUI checkbox with circular MDC ripple touch target.
class MdCheckbox extends StatelessComponent {
  final bool checked;
  final bool indeterminate;
  final VoidCallback onChanged;
  final String ariaLabel;

  const MdCheckbox({
    required this.checked,
    this.indeterminate = false,
    required this.onChanged,
    required this.ariaLabel,
    super.key,
  });

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final active = checked || indeterminate;
    final boxClasses = [
      'md-checkbox__box',
      if (active) 'md-checkbox__box--checked',
    ].join(' ');

    yield button(
      type: ButtonType.button,
      classes: 'md-checkbox md-ripple-host md-btn--icon',
      attributes: {
        'role': 'checkbox',
        'aria-checked': indeterminate ? 'mixed' : '$checked',
        'aria-label': ariaLabel,
      },
      events: {
        'click': (_) => onChanged(),
      },
      [
        span(classes: boxClasses, [
          if (indeterminate)
            const MdIcon('remove', size: 15, classes: 'md-checkbox__icon')
          else if (checked)
            const MdIcon('check', size: 15, classes: 'md-checkbox__icon'),
        ]),
      ],
    );
  }
}
