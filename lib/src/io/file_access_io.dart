// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';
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

/// The file at [path], open for reading, or for writing at its end when
/// [write] is set; [create] starts it afresh.
FileAccess openFile(String path, {bool write = false, bool create = false}) {
  final file = File(path);
  final mode = create
      ? FileMode.write
      : write
          ? FileMode.append
          : FileMode.read;
  return _FileAccess(file.openSync(mode: mode));
}

bool fileExists(String path) => File(path).existsSync();

/// Moves the file at [from] over the one at [to].
void replaceFile(String from, String to) => File(from).renameSync(to);

final class _FileAccess implements FileAccess {
  final RandomAccessFile _file;

  _FileAccess(this._file);

  @override
  int get length => _file.lengthSync();

  @override
  Uint8List read(int start, int count) {
    _file.setPositionSync(start);
    return _file.readSync(count);
  }

  @override
  void write(Uint8List bytes) {
    _file.setPositionSync(_file.lengthSync());
    _file.writeFromSync(bytes);
  }

  @override
  void writeAt(int position, Uint8List bytes) {
    _file.setPositionSync(position);
    _file.writeFromSync(bytes);
  }

  @override
  void flush() => _file.flushSync();

  @override
  void close() => _file.closeSync();
}
