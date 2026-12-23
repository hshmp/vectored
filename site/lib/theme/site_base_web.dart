import 'package:web/web.dart' as web;

/// Normalized base prefix read from `<base href="...">`, without trailing slash.
/// Returns `''` at root (`/`) and `'/vectored'` under `/vectored/`.
final String siteBasePath = _readBasePath();

String _readBasePath() {
  final baseEl = web.document.querySelector('base');
  if (baseEl == null) return '';
  final href = baseEl.getAttribute('href') ?? '/';
  var path = href;
  if (path.startsWith('http://') || path.startsWith('https://')) {
    path = Uri.parse(path).path;
  }
  if (!path.startsWith('/')) path = '/$path';
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return path == '/' ? '' : path;
}

/// Prefixes an app route (`/`, `/docs`, ...) with [siteBasePath] so client
/// navigation (`history.pushState`) stays inside subpath deployments like
/// `https://hshmp.github.io/vectored/`.
String sitePath(String route) {
  final normalized = route.startsWith('/') ? route : '/$route';
  if (siteBasePath.isEmpty) return normalized;
  if (normalized == '/') return '$siteBasePath/';
  return '$siteBasePath$normalized';
}

/// Strips [siteBasePath] and trailing slashes so active-tab checks always
/// compare clean internal routes (`/`, `/playground`, `/benchmarks`, `/docs`).
String stripSiteBase(String location) {
  var path = location;
  final q = path.indexOf('?');
  if (q != -1) path = path.substring(0, q);
  final h = path.indexOf('#');
  if (h != -1) path = path.substring(0, h);

  if (siteBasePath.isNotEmpty && path.startsWith(siteBasePath)) {
    path = path.substring(siteBasePath.length);
    if (path.isEmpty) path = '/';
  }
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return path.isEmpty ? '/' : path;
}
