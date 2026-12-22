import 'package:jaspr/jaspr.dart';

import 'md_icon.dart';

/// Custom Material Design 2 dropdown menu (replaces native browser `<select>`).
class MdSelect extends StatelessComponent {
  final String value;
  final List<String> options;
  final bool open;
  final bool openUp;
  final VoidCallback onToggle;
  final VoidCallback onClose;
  final void Function(String value) onSelected;
  final String ariaLabel;

  const MdSelect({
    required this.value,
    required this.options,
    required this.open,
    this.openUp = false,
    required this.onToggle,
    required this.onClose,
    required this.onSelected,
    this.ariaLabel = 'Select option',
    super.key,
  });

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final menuClasses = [
      'md-select__menu',
      if (openUp) 'md-select__menu--up',
      if (open) 'md-select__menu--open',
    ].join(' ');

    yield div(
      classes: open ? 'md-select md-select--open' : 'md-select',
      [
        button(
          type: ButtonType.button,
          classes: 'md-select__trigger md-ripple-host',
          attributes: {
            'aria-haspopup': 'listbox',
            'aria-expanded': '$open',
            'aria-label': ariaLabel,
          },
          events: {
            'click': (_) => onToggle(),
          },
          [
            span(classes: 'md-select__value', [text(value)]),
            const MdIcon('arrow_drop_down', size: 20, classes: 'md-select__arrow'),
          ],
        ),
        if (open)
          div(
            classes: 'md-select__backdrop',
            events: {'click': (_) => onClose()},
            [],
          ),
        div(
          classes: menuClasses,
          attributes: {'role': 'listbox'},
          [
            for (final opt in options)
              button(
                type: ButtonType.button,
                classes: opt == value
                    ? 'md-select__option md-select__option--selected md-ripple-host'
                    : 'md-select__option md-ripple-host',
                attributes: {
                  'role': 'option',
                  'aria-selected': '${opt == value}',
                },
                events: {
                  'click': (_) => onSelected(opt),
                },
                [
                  span([text(opt)]),
                  if (opt == value) const MdIcon('check', size: 16),
                ],
              ),
          ],
        ),
      ],
    );
  }
}
