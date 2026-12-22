import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;

import 'package:web/web.dart' as web;

import 'tokens.dart';

const _storageKey = 'vectored-theme';
const _transitionMs = 640.0;
const _maxCircleRadius = 260000.0;

bool _listenerAttached = false;
int _activeTransitionId = 0;

extension type _ViewTransition._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> get ready;
  external JSPromise<JSAny?> get finished;
}

/// Reads the active theme resolved by the head bootstrap script or OS setting.
bool readIsDarkTheme() {
  final attr = web.document.documentElement?.getAttribute('data-theme');
  if (attr == 'dark') return true;
  if (attr == 'light') return false;
  return web.window.matchMedia('(prefers-color-scheme: dark)').matches;
}

void _commitThemeDom(bool dark) {
  final root = web.document.documentElement;
  if (root == null) return;
  root.setAttribute('data-theme', dark ? 'dark' : 'light');

  try {
    web.window.localStorage.setItem(_storageKey, dark ? 'dark' : 'light');
  } catch (_) {}

  final meta = web.document.querySelector('meta[name="theme-color"]');
  if (meta != null) {
    meta.setAttribute(
      'content',
      dark ? MdTheme.darkThemeColor : MdTheme.lightThemeColor,
    );
  }
}

/// Switches theme using the curvature-inversion antagonistic circle pair:
///
/// Phase 1 (s in 0..0.5): `::view-transition-new(root)` expands from the
/// toggle button as a circle whose radius grows to infinity, flattening into
/// a straight line dividing the viewport at s = 0.5.
///
/// Phase 2 (s in 0.5..1): curvature flips sign; `::view-transition-old(root)`
/// swaps on top inside a circle coming in from infinity on the far side and
/// shrinking down to radius 0 at the opposite corner.
void applyThemePreference({
  required bool dark,
  double? originX,
  double? originY,
}) {
  final rootNode = web.document.documentElement;
  if (rootNode == null || !rootNode.isA<web.HTMLElement>()) return;
  final root = rootNode as web.HTMLElement;

  final docObj = web.document as JSObject;
  final hasViewTransition = docObj.hasProperty('startViewTransition'.toJS).toDart;
  if (!hasViewTransition) {
    root.classList.add('theme-transition');
    _commitThemeDom(dark);
    return;
  }

  final w = web.window.innerWidth.toDouble();
  final h = web.window.innerHeight.toDouble();

  double x0 = originX ?? (w - 48);
  double y0 = originY ?? 32;
  if (originX == null || originY == null) {
    final btn = web.document.querySelector('.md-theme-toggle');
    if (btn != null && btn.isA<web.HTMLElement>()) {
      final rect = (btn as web.HTMLElement).getBoundingClientRect();
      x0 = rect.left + rect.width / 2;
      y0 = rect.top + rect.height / 2;
    }
  }

  // Opposite corner of the viewport.
  final x1 = x0 > w / 2 ? 0.0 : w;
  final y1 = y0 > h / 2 ? 0.0 : h;
  final dx = x1 - x0;
  final dy = y1 - y0;
  final diagLen = math.sqrt(dx * dx + dy * dy);
  if (diagLen < 1) {
    _commitThemeDom(dark);
    return;
  }
  final ux = dx / diagLen;
  final uy = dy / diagLen;

  final runId = ++_activeTransitionId;
  root.classList.remove('theme-transition');
  root.classList.remove('vt-phase-2');
  root.classList.add('vt-phase-1');
  root.style.setProperty(
    '--vt-clip',
    'circle(0px at ${x0.toStringAsFixed(1)}px ${y0.toStringAsFixed(1)}px)',
  );

  final rawTransition = docObj.callMethod<JSObject>(
    'startViewTransition'.toJS,
    (() {
      _commitThemeDom(dark);
    }).toJS,
  );
  final transition = _ViewTransition._(rawTransition);

  void cleanup() {
    if (runId != _activeTransitionId) return;
    root.classList.remove('vt-phase-1');
    root.classList.remove('vt-phase-2');
    root.style.removeProperty('--vt-clip');
  }

  transition.ready.toDart.then((_) {
    if (runId != _activeTransitionId) return;
    double? startTs;

    void step(num now) {
      if (runId != _activeTransitionId) return;
      startTs ??= now.toDouble();
      final elapsed = now.toDouble() - startTs!;
      final t = (elapsed / _transitionMs).clamp(0.0, 1.0);

      // Symmetric sine ease-in-out for continuous speed through the midpoint.
      final s = 0.5 - 0.5 * math.cos(math.pi * t);

      // Boundary point moving monotonically from toggle (P0) to far corner (P1).
      final bx = x0 + dx * s;
      final by = y0 + dy * s;

      if (s < 0.5) {
        // Phase 1: new theme grows from P0, flattening into a straight line at s = 0.5.
        final p = s * 2.0; // 0 -> 1
        final denom = math.max(1e-5, 1.0 - p);
        final r = math.min(_maxCircleRadius, 0.5 * diagLen * p / denom);
        final cx = bx - r * ux;
        final cy = by - r * uy;

        root.classList.add('vt-phase-1');
        root.classList.remove('vt-phase-2');
        root.style.setProperty(
          '--vt-clip',
          'circle(${r.toStringAsFixed(1)}px at ${cx.toStringAsFixed(1)}px ${cy.toStringAsFixed(1)}px)',
        );
      } else {
        // Phase 2: curvature flips; old theme shrinks from straight line into P1.
        final q = (1.0 - s) * 2.0; // 1 -> 0
        final denom = math.max(1e-5, 1.0 - q);
        final r = math.min(_maxCircleRadius, 0.5 * diagLen * q / denom);
        final cx = bx + r * ux;
        final cy = by + r * uy;

        root.classList.remove('vt-phase-1');
        root.classList.add('vt-phase-2');
        root.style.setProperty(
          '--vt-clip',
          'circle(${r.toStringAsFixed(1)}px at ${cx.toStringAsFixed(1)}px ${cy.toStringAsFixed(1)}px)',
        );
      }

      if (t < 1.0) {
        web.window.requestAnimationFrame(step.toJS);
      }
    }

    web.window.requestAnimationFrame(step.toJS);
  }).catchError((_) => cleanup());

  transition.finished.toDart.then((_) => cleanup()).catchError((_) => cleanup());
}

/// Syncs with OS theme changes when the user has not explicitly toggled yet.
void listenSystemTheme(void Function(bool isDark) onChange) {
  if (_listenerAttached) return;
  _listenerAttached = true;

  final query = web.window.matchMedia('(prefers-color-scheme: dark)');
  query.addEventListener(
    'change',
    ((web.Event _) {
      String? stored;
      try {
        stored = web.window.localStorage.getItem(_storageKey);
      } catch (_) {}
      if (stored != null) return;

      final isDark = query.matches;
      web.document.documentElement
          ?.setAttribute('data-theme', isDark ? 'dark' : 'light');
      onChange(isDark);
    }).toJS,
  );
}

/// Releases the initial `html.page-entering` gate once Wasm has hydrated so
/// the first-load cascade plays once uninterrupted on the live DOM.
void releasePageEnter() {
  final root = web.document.documentElement;
  if (root == null) return;
  if (!root.classList.contains('page-entering')) return;

  void remove() {
    web.window.requestAnimationFrame(
      ((num _) {
        root.classList.remove('page-entering');
      }).toJS,
    );
  }

  if (root.classList.contains('fonts-loading')) {
    // Wait briefly until fonts finish; head script will also release on load.
    web.window.setTimeout(remove.toJS, 120.toJS);
    return;
  }

  web.window.requestAnimationFrame(
    ((num _) => remove()).toJS,
  );
}
