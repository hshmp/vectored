import 'package:web/web.dart' as web;

void copyTextToClipboard(String text) {
  try {
    web.window.navigator.clipboard.writeText(text);
  } catch (_) {}
}
