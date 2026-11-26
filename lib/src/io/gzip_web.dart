import 'dart:typed_data';

/// GZIP needs dart:io; on the web, decompress before reading.
Uint8List gunzip(Uint8List data) =>
    throw UnsupportedError('GZIP data cannot be read on the web');
