// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

/// Whether files can be mapped into memory here.
const bool canMapFiles = true;

final bool _windows = Platform.isWindows;

/// The bytes of the file at [path], mapped into memory copy-on-write: no
/// byte is read until it is touched, and writes stay private. The mapping
/// is released once the list, and every view of it, is no longer used.
Uint8List mapFile(String path) {
  final length = File(path).lengthSync();
  if (length == 0) return Uint8List(0);
  return _windows ? _mapWindows(path, length) : _mapPosix(path, length);
}

// Windows

final DynamicLibrary _kernel = DynamicLibrary.open('kernel32.dll');

final _createFile = _kernel.lookupFunction<
    IntPtr Function(
        Pointer<Uint16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
    int Function(Pointer<Uint16>, int, int, Pointer<Void>, int, int,
        int)>('CreateFileW');

final _createMapping = _kernel.lookupFunction<
    IntPtr Function(
        IntPtr, Pointer<Void>, Uint32, Uint32, Uint32, Pointer<Uint16>),
    int Function(int, Pointer<Void>, int, int, int,
        Pointer<Uint16>)>('CreateFileMappingW');

final _mapView = _kernel.lookupFunction<
    Pointer<Uint8> Function(IntPtr, Uint32, Uint32, Uint32, IntPtr),
    Pointer<Uint8> Function(int, int, int, int, int)>('MapViewOfFile');

final _closeHandle = _kernel
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

// UnmapViewOfFile takes the view's address alone, so it can be the
// finalizer itself
final Pointer<NativeFunction<Void Function(Pointer<Void>)>> _unmapView =
    _kernel.lookup('UnmapViewOfFile');

final _localAlloc = _kernel.lookupFunction<
    Pointer<Uint16> Function(Uint32, IntPtr),
    Pointer<Uint16> Function(int, int)>('LocalAlloc');
final _localFree = _kernel.lookupFunction<
    Pointer<Void> Function(Pointer<Uint16>),
    Pointer<Void> Function(Pointer<Uint16>)>('LocalFree');

Uint8List _mapWindows(String path, int length) {
  final units = File(path).absolute.path.codeUnits;
  final name = _localAlloc(0x40, (units.length + 1) * 2); // zeroed
  if (name.address == 0) throw const OSError('Out of memory');
  final List<int> handles = [];
  try {
    name.asTypedList(units.length + 1).setAll(0, units);
    // read access, others may read, write and delete, open existing
    final file = _createFile(name, 0x80000000, 7, nullptr, 3, 0x80, 0);
    if (file == -1) throw FileSystemException('Cannot open', path);
    handles.add(file);
    // copy-on-write pages
    final mapping = _createMapping(file, nullptr, 0x08, 0, 0, nullptr);
    if (mapping == 0) throw FileSystemException('Cannot map', path);
    handles.add(mapping);
    final view = _mapView(mapping, 0x0001, 0, 0, 0);
    if (view.address == 0) throw FileSystemException('Cannot map', path);
    return view.asTypedList(length,
        finalizer: _unmapView.cast(), token: view.cast());
  } finally {
    for (final handle in handles) {
      _closeHandle(handle); // the view keeps the mapping alive
    }
    _localFree(name);
  }
}

// POSIX

final DynamicLibrary _libc = DynamicLibrary.process();

final _open = _libc.lookupFunction<Int32 Function(Pointer<Uint8>, Int32),
    int Function(Pointer<Uint8>, int)>('open');
final _close =
    _libc.lookupFunction<Int32 Function(Int32), int Function(int)>('close');
final _mmap = _libc.lookupFunction<
    Pointer<Uint8> Function(Pointer<Void>, IntPtr, Int32, Int32, Int32, IntPtr),
    Pointer<Uint8> Function(Pointer<Void>, int, int, int, int, int)>('mmap');
final _munmap = _libc.lookupFunction<Int32 Function(Pointer<Void>, IntPtr),
    int Function(Pointer<Void>, int)>('munmap');
final _malloc = _libc.lookupFunction<Pointer<Uint8> Function(IntPtr),
    Pointer<Uint8> Function(int)>('malloc');
final _free = _libc.lookupFunction<Void Function(Pointer<Uint8>),
    void Function(Pointer<Uint8>)>('free');

// munmap needs the length too, so a Dart finalizer releases mappings
final Finalizer<(int, int)> _unmapper = Finalizer(
    (mapping) => _munmap(Pointer.fromAddress(mapping.$1), mapping.$2));

Uint8List _mapPosix(String path, int length) {
  final bytes = utf8.encode(File(path).absolute.path);
  final name = _malloc(bytes.length + 1);
  try {
    name.asTypedList(bytes.length + 1)
      ..setAll(0, bytes)
      ..[bytes.length] = 0;
    final fd = _open(name, 0); // read only
    if (fd < 0) throw FileSystemException('Cannot open', path);
    try {
      // readable and writable, private: writes never reach the file
      final view = _mmap(nullptr, length, 3, 2, fd, 0);
      if (view.address == -1 || view.address == 0) {
        throw FileSystemException('Cannot map', path);
      }
      final list = view.asTypedList(length);
      _unmapper.attach(list, (view.address, length));
      return list;
    } finally {
      _close(fd);
    }
  } finally {
    _free(name);
  }
}
