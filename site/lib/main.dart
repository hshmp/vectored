import 'dart:io';

import 'package:jaspr/server.dart';

import 'app.dart';
import 'jaspr_options.dart';
import 'theme/tokens.dart';

/// Blocking head script that resolves system/saved dark mode before first paint,
/// holds reveal until fonts are ready (0ms when cached), and drives a single
/// load entrance transition on `html.page-entering` that never replays on Wasm
/// hydration.
const _bootstrapScript = '''
(function(){
  var baseEl = document.querySelector('base');
  var base = baseEl ? (baseEl.getAttribute('href') || '/') : '/';
  if (base.length > 1 && base.charAt(base.length - 1) !== '/') base += '/';
  var p = window.location.pathname;
  if (base !== '/' && p === base.slice(0, -1)) {
    try { history.replaceState(null, '', base + window.location.search + window.location.hash); } catch (e) {}
  } else if (p.length > base.length && p.charAt(p.length - 1) === '/') {
    try { history.replaceState(null, '', p.slice(0, -1) + window.location.search + window.location.hash); } catch (e) {}
  }

  var root = document.documentElement;
  var stored = null;
  try { stored = localStorage.getItem('vectored-theme'); } catch (e) {}
  var dark = stored ? stored === 'dark'
    : (window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches);
  root.setAttribute('data-theme', dark ? 'dark' : 'light');
  var meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.setAttribute('content', dark ? '${MdTheme.darkThemeColor}' : '${MdTheme.lightThemeColor}');

  root.classList.add('page-entering');
  // Fallback release if Wasm is slow or disabled; normally MdShell releases
  // this immediately after hydration so the cascade plays once uninterrupted.
  var fallbackRelease = function(){ root.classList.remove('page-entering'); };

  if (!document.fonts) { setTimeout(fallbackRelease, 450); return; }
  var specs = [
    '400 16px "Google Sans Flex"',
    '600 16px "Google Sans Flex"',
    '400 14px "JetBrains Mono"',
    '24px "Material Symbols Rounded"'
  ];
  var allReady = specs.every(function(s){ return document.fonts.check(s); });
  if (allReady) { setTimeout(fallbackRelease, 450); return; }

  root.classList.add('fonts-loading', 'icons-loading');
  var revealed = false;
  var reveal = function(){
    if (revealed) return;
    revealed = true;
    root.classList.remove('fonts-loading');
    if (document.fonts.check('24px "Material Symbols Rounded"')) {
      root.classList.remove('icons-loading');
    }
    setTimeout(fallbackRelease, 350);
  };
  var revealIcons = function(){ root.classList.remove('icons-loading'); };

  Promise.all(specs.map(function(s){ return document.fonts.load(s); }))
    .then(function(){ reveal(); revealIcons(); }, function(){ reveal(); revealIcons(); });

  document.fonts.load('24px "Material Symbols Rounded"').then(revealIcons, revealIcons);
  setTimeout(reveal, 650);
  setTimeout(revealIcons, 2000);
})();
''';

void main() {
  Jaspr.initializeApp(options: defaultJasprOptions);

  final baseHref = Platform.environment['SITE_BASE'] ?? '/';

  runApp(Document(
    title: 'Vectored',
    lang: 'en',
    base: baseHref,
    meta: {
      'viewport': 'width=device-width, initial-scale=1.0',
      'description': 'Vectored interactive live WebAssembly DataFrame and docs.',
      'theme-color': MdTheme.lightThemeColor,
    },
    head: [
      link(rel: 'preconnect', href: 'https://fonts.googleapis.com'),
      link(
        rel: 'preconnect',
        href: 'https://fonts.gstatic.com',
        attributes: {'crossorigin': ''},
      ),
      link(rel: 'stylesheet', href: MdTheme.fontsStylesheetUrl),
      link(rel: 'stylesheet', href: MdTheme.materialSymbolsUrl),
      link(rel: 'stylesheet', href: 'styles.css'),
      raw('<script>$_bootstrapScript</script>'),
    ],
    body: const App(),
  ));
}
