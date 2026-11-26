// GZIP decoding through dart:io where it exists.
export 'gzip_web.dart' if (dart.library.io) 'gzip_io.dart';
