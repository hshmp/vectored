import 'package:jaspr/jaspr.dart';

import 'md_icon.dart';

enum MdButtonVariant { contained, outlined, text, tonal, icon }

/// Material Design 2 button with MDC press-and-hold ripple via `.md-ripple-host`.
class MdButton extends StatelessComponent {
  final String? label;
  final String? icon;
  final String? trailingIcon;
  final MdButtonVariant variant;
  final VoidCallback? onPressed;
  final String? tooltip;
  final bool dense;
  final bool danger;
  final String? classes;

  const MdButton({
    this.label,
    this.icon,
    this.trailingIcon,
    this.variant = MdButtonVariant.contained,
    this.onPressed,
    this.tooltip,
    this.dense = false,
    this.danger = false,
    this.classes,
    super.key,
  });

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final variantClass = switch (variant) {
      MdButtonVariant.contained => 'md-btn--contained',
      MdButtonVariant.outlined => 'md-btn--outlined',
      MdButtonVariant.text => 'md-btn--text',
      MdButtonVariant.tonal => 'md-btn--tonal',
      MdButtonVariant.icon => 'md-btn--icon',
    };

    final classList = [
      'md-btn',
      'md-ripple-host',
      variantClass,
      if (dense) 'md-btn--dense',
      if (danger) 'md-btn--danger',
      if (classes != null && classes!.isNotEmpty) classes!,
    ].join(' ');

    yield button(
      classes: classList,
      type: ButtonType.button,
      disabled: onPressed == null,
      attributes: {
        if (tooltip != null) 'title': tooltip!,
        if (tooltip != null && label == null) 'aria-label': tooltip!,
      },
      events: {
        'click': (_) => onPressed?.call(),
      },
      [
        if (icon != null) MdIcon(icon!, size: dense ? 18 : 20),
        if (label != null) span(classes: 'md-btn__label', [text(label!)]),
        if (trailingIcon != null) MdIcon(trailingIcon!, size: dense ? 18 : 20),
      ],
    );
  }
}
