import 'dart:js_interop';

import 'package:web/web.dart' as web;

int _suppressSpyUntilMs = 0;

void scrollToElementById(String id) {
  _suppressSpyUntilMs = DateTime.now().millisecondsSinceEpoch + 550;
  web.window.requestAnimationFrame(
    ((num _) {
      web.window.requestAnimationFrame(
        ((num _) {
          final el = web.document.getElementById(id);
          if (el == null) return;
          final top = el.getBoundingClientRect().top + web.window.scrollY - 84;
          web.window.scrollTo(
            web.ScrollToOptions(
              top: top < 0 ? 0 : top,
              behavior: 'smooth',
            ),
          );
        }).toJS,
      );
    }).toJS,
  );
}

void scrollToTop() {
  _suppressSpyUntilMs = DateTime.now().millisecondsSinceEpoch + 400;
  web.window.scrollTo(web.ScrollToOptions(top: 0, behavior: 'smooth'));
}

/// Tracks which section heading is currently active as the user scrolls and
/// returns a cleanup callback to detach listeners.
void Function() observeDocSections(
  List<String> sectionIds,
  void Function(String activeId) onActiveChanged,
) {
  if (sectionIds.isEmpty) return () {};

  String? lastActive;
  var rafScheduled = false;

  void evaluate() {
    rafScheduled = false;
    if (DateTime.now().millisecondsSinceEpoch < _suppressSpyUntilMs) {
      return;
    }

    final docEl = web.document.documentElement;
    final scrollHeight = docEl?.scrollHeight ?? 0;
    final atBottom = scrollHeight > 0 &&
        (web.window.scrollY + web.window.innerHeight >= scrollHeight - 24);

    String next = sectionIds.first;
    if (atBottom) {
      next = sectionIds.last;
    } else {
      for (final id in sectionIds) {
        final el = web.document.getElementById(id);
        if (el == null) continue;
        if (el.getBoundingClientRect().top <= 132) {
          next = id;
        }
      }
    }

    if (next != lastActive) {
      lastActive = next;
      onActiveChanged(next);
    }
  }

  final onScroll = ((web.Event _) {
    if (rafScheduled) return;
    rafScheduled = true;
    web.window.requestAnimationFrame(((num _) => evaluate()).toJS);
  }).toJS;

  web.window.addEventListener('scroll', onScroll);
  web.window.addEventListener('resize', onScroll);

  return () {
    web.window.removeEventListener('scroll', onScroll);
    web.window.removeEventListener('resize', onScroll);
  };
}
