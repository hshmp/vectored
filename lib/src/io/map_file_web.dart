import 'dart:typed_data';

/// Whether files can be mapped into memory here.
const bool canMapFiles = false;

/// Mapping needs dart:ffi; on the web, read the bytes instead.
Uint8List mapFile(String path) =>
    throw UnsupportedError('Files cannot be mapped into memory on the web');
