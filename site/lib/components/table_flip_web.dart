import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Captures the current viewport Y position of every row in [tableId].
Map<String, double> captureTableRowPositions(String tableId) {
  final result = <String, double>{};
  final rows = web.document.querySelectorAll('#$tableId tbody tr[data-row-id]');
  for (var i = 0; i < rows.length; i++) {
    final node = rows.item(i);
    if (node == null || !node.isA<web.HTMLElement>()) continue;
    final el = node as web.HTMLElement;
    final id = el.getAttribute('data-row-id');
    if (id == null) continue;
    result[id] = el.getBoundingClientRect().top;
  }
  return result;
}

/// Runs a FLIP (First, Last, Invert, Play) glide animation after a sort/filter
/// update so humans can visually track each row moving to its new slot.
void animateTableRowReorder(String tableId, Map<String, double> previousTops) {
  if (previousTops.isEmpty) return;

  web.window.requestAnimationFrame(
    ((num _) {
      final rows =
          web.document.querySelectorAll('#$tableId tbody tr[data-row-id]');
      final moved = <(web.HTMLElement, double)>[];

      for (var i = 0; i < rows.length; i++) {
        final node = rows.item(i);
        if (node == null || !node.isA<web.HTMLElement>()) continue;
        final el = node as web.HTMLElement;
        final id = el.getAttribute('data-row-id');
        if (id == null) continue;
        final oldTop = previousTops[id];
        if (oldTop == null) continue;
        final newTop = el.getBoundingClientRect().top;
        final deltaY = oldTop - newTop;
        if (deltaY.abs() > 0.5) {
          moved.add((el, deltaY));
        }
      }

      if (moved.isEmpty) return;

      // Invert: place each moved row back at its previous Y instantly.
      for (final (el, deltaY) in moved) {
        el.style.transition = 'none';
        el.style.transform = 'translateY(${deltaY}px)';
      }

      // Force one layout flush so the inverted position is committed.
      moved.first.$1.offsetHeight;

      // Play: smoothly glide all rows to their new natural positions.
      for (final (el, _) in moved) {
        el.style.transition = 'transform 340ms cubic-bezier(0.4, 0, 0.2, 1)';
        el.style.transform = 'translateY(0)';
      }

      Timer(const Duration(milliseconds: 360), () {
        for (final (el, _) in moved) {
          el.style.transition = '';
          el.style.transform = '';
        }
      });
    }).toJS,
  );
}
