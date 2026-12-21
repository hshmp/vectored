// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

/// Reads and writes parts of one open file.
abstract interface class FileAccess {
  int get length;
  Uint8List read(int start, int count);
  void write(Uint8List bytes);
  void writeAt(int position, Uint8List bytes);
  void flush();
  void close();
}

/// Files need dart:io; on the web, work with bytes instead.
FileAccess openFile(String path, {bool write = false, bool create = false}) =>
    throw UnsupportedError('Files cannot be opened on the web');

bool fileExists(String path) => false;

void replaceFile(String from, String to) =>
    throw UnsupportedError('Files cannot be moved on the web');
