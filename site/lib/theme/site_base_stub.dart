/// Server-side static generation always emits root-relative output paths
/// (`/`, `/playground`, `/benchmarks`, `/docs`) into `build/jaspr/`.
const String siteBasePath = '';

String sitePath(String route) => route.startsWith('/') ? route : '/$route';

String stripSiteBase(String location) {
  var path = location;
  final q = path.indexOf('?');
  if (q != -1) path = path.substring(0, q);
  final h = path.indexOf('#');
  if (h != -1) path = path.substring(0, h);
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return path.isEmpty ? '/' : path;
}
