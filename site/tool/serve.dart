import 'dart:io';

/// Local static preview server with correct MIME types for `.mjs` and `.wasm`.
///
/// Python's `http.server` on Windows serves `.mjs` as `text/plain`, which
/// blocks Chrome from loading Dart's WebAssembly ES module loader.
Future<void> main(List<String> args) async {
  final port = args.isNotEmpty ? int.tryParse(args.first) ?? 3000 : 3000;
  final root = Directory('build/jaspr').absolute;
  if (!root.existsSync()) {
    stderr.writeln('Missing ${root.path}. Run jaspr build first.');
    exit(1);
  }

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
  stdout.writeln('Serving ${root.path} at http://localhost:$port/');

  await for (final request in server) {
    final rawPath = request.uri.path;
    final cleanPath = rawPath.startsWith('/') ? rawPath.substring(1) : rawPath;
    var target = File('${root.path}${Platform.pathSeparator}$cleanPath');

    if (cleanPath.isEmpty || Directory(target.path).existsSync()) {
      final prefix = cleanPath.isEmpty ? '' : '$cleanPath${Platform.pathSeparator}';
      target = File('${root.path}${Platform.pathSeparator}${prefix}index.html');
    }

    if (!target.existsSync()) {
      final fallback = File('${root.path}${Platform.pathSeparator}index.html');
      if (fallback.existsSync()) {
        target = fallback;
      } else {
        request.response
          ..statusCode = HttpStatus.notFound
          ..write('Not found');
        await request.response.close();
        continue;
      }
    }

    request.response.headers
      ..contentType = _contentTypeFor(target.path)
      ..set('Cache-Control', 'no-cache');
    await target.openRead().pipe(request.response);
  }
}

ContentType _contentTypeFor(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.html')) return ContentType.html;
  if (lower.endsWith('.css')) return ContentType('text', 'css', charset: 'utf-8');
  if (lower.endsWith('.js') || lower.endsWith('.mjs')) {
    return ContentType('application', 'javascript', charset: 'utf-8');
  }
  if (lower.endsWith('.wasm')) return ContentType('application', 'wasm');
  if (lower.endsWith('.json') || lower.endsWith('.map')) return ContentType.json;
  if (lower.endsWith('.svg')) return ContentType('image', 'svg+xml');
  if (lower.endsWith('.png')) return ContentType('image', 'png');
  return ContentType.binary;
}
