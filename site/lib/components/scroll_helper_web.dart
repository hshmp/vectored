import 'dart:js_interop';

import 'package:web/web.dart' as web;

void scrollToElementById(String id) {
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
  web.window.scrollTo(web.ScrollToOptions(top: 0, behavior: 'smooth'));
}
