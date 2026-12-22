import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;

import 'package:web/web.dart' as web;

bool _rippleInitialized = false;

/// Installs a global Material Design 2 press-and-hold ripple controller.
///
/// Any element with `.md-ripple-host` gets pointer-origin bounded waves that
/// expand smoothly on `pointerdown`, stay active while pressed, and fade out
/// cleanly on `pointerup`, `pointercancel`, or `pointerleave`.
void initMdRipple() {
  if (_rippleInitialized) return;
  _rippleInitialized = true;

  web.document.addEventListener(
    'pointerdown',
    ((web.Event rawEvent) {
      final target = rawEvent.target;
      if (target == null || !target.isA<web.Element>()) return;
      final element = target as web.Element;

      final hostNode = element.closest('.md-ripple-host');
      if (hostNode == null || !hostNode.isA<web.HTMLElement>()) return;
      final host = hostNode as web.HTMLElement;

      if (host.hasAttribute('disabled')) return;

      final rect = host.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0) return;

      final isUnbounded = host.classList.contains('md-btn--icon');
      final isLight = host.classList.contains('md-btn--contained');

      double originX = rect.width / 2;
      double originY = rect.height / 2;

      if (!isUnbounded && rawEvent.isA<web.PointerEvent>()) {
        final pe = rawEvent as web.PointerEvent;
        if (pe.clientX != 0 || pe.clientY != 0) {
          originX = (pe.clientX - rect.left).clamp(0.0, rect.width);
          originY = (pe.clientY - rect.top).clamp(0.0, rect.height);
        }
      }

      // Compute exact radius to the farthest corner (MDC Ripple geometry).
      final dx = math.max(originX, rect.width - originX);
      final dy = math.max(originY, rect.height - originY);
      final radius = isUnbounded
          ? math.max(rect.width, rect.height) * 0.56
          : math.sqrt(dx * dx + dy * dy) + 6;
      final diameter = radius * 2;

      final wave = web.document.createElement('span') as web.HTMLElement;
      wave.className = isLight
          ? 'mdc-ripple-wave mdc-ripple-wave--light'
          : 'mdc-ripple-wave';
      wave.style.width = '${diameter}px';
      wave.style.height = '${diameter}px';
      wave.style.left = '${originX - radius}px';
      wave.style.top = '${originY - radius}px';

      host.appendChild(wave);

      // Force style flush so the browser animates from scale(0) to scale(1).
      wave.offsetWidth;
      wave.classList.add('mdc-ripple-wave--active');

      var released = false;
      final startTime = DateTime.now().millisecondsSinceEpoch;

      void release() {
        if (released) return;
        released = true;
        final elapsed = DateTime.now().millisecondsSinceEpoch - startTime;
        final minHold = math.max(0, 150 - elapsed);
        Timer(Duration(milliseconds: minHold), () {
          wave.classList.add('mdc-ripple-wave--fade');
          Timer(const Duration(milliseconds: 280), () {
            wave.remove();
          });
        });
      }

      late JSFunction onRelease;
      onRelease = ((web.Event _) {
        web.window.removeEventListener('pointerup', onRelease);
        web.window.removeEventListener('pointercancel', onRelease);
        host.removeEventListener('pointerleave', onRelease);
        release();
      }).toJS;

      web.window.addEventListener('pointerup', onRelease);
      web.window.addEventListener('pointercancel', onRelease);
      host.addEventListener('pointerleave', onRelease);
    }).toJS,
  );
}
