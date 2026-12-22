import 'package:jaspr/jaspr.dart';

/// Auto-incrementing stagger helper for cascading entrance animations.
///
/// Use one [CascadeTrack] per page or section so elements stagger cleanly in
/// visual order without manually maintaining hardcoded index numbers:
///
/// ```dart
/// final cascade = CascadeTrack();
/// yield div([
///   cascade.item(heroCopy),
///   cascade.item(codeCard),
///   div(classes: 'feature-grid', cascade.items(cards)),
/// ]);
/// ```
class CascadeTrack {
  int _index;
  final int stepMs;
  final int baseMs;
  final int? offsetY;
  final int? durationMs;

  CascadeTrack({
    int start = 0,
    this.stepMs = 65,
    this.baseMs = 0,
    this.offsetY,
    this.durationMs,
  }) : _index = start;

  /// Wraps a single [child] at the next cascade slot.
  Component item(
    Component child, {
    String? classes,
    Key? key,
  }) {
    final i = _index++;
    return MdCascade(
      index: i,
      stepMs: stepMs,
      baseMs: baseMs,
      offsetY: offsetY,
      durationMs: durationMs,
      classes: classes,
      key: key,
      child: child,
    );
  }

  /// Wraps every component in [children] with sequential cascade slots.
  List<Component> items(Iterable<Component> children, {String? classes}) {
    return [for (final child in children) item(child, classes: classes)];
  }
}

/// Marks a subtree as participating in the site-wide cascade entrance engine.
///
/// Works seamlessly across:
/// - Initial page load (`html.page-entering` removed once after fonts settle)
/// - Client-side route changes (`.md-route-enter` wrapper in `MdShell`)
/// - Dynamic tab / section switches (`.md-cascade-play` container)
class MdCascade extends StatelessComponent {
  final int index;
  final int stepMs;
  final int baseMs;
  final int? offsetY;
  final int? durationMs;
  final String? classes;
  final Component child;

  const MdCascade({
    required this.index,
    required this.child,
    this.stepMs = 65,
    this.baseMs = 0,
    this.offsetY,
    this.durationMs,
    this.classes,
    super.key,
  });

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final raw = <String, String>{
      '--cascade-i': '$index',
      if (stepMs != 65) '--cascade-step': '${stepMs}ms',
      if (baseMs != 0) '--cascade-base': '${baseMs}ms',
      if (offsetY != null) '--cascade-y': '${offsetY}px',
      if (durationMs != null) '--cascade-dur': '${durationMs}ms',
    };

    final classList = classes == null || classes!.isEmpty
        ? 'md-cascade'
        : 'md-cascade $classes';

    yield div(
      classes: classList,
      styles: Styles(raw: raw),
      [child],
    );
  }
}
