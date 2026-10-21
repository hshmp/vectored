// Native memory and synchronisation for multi-core work, on platforms with
// dart:ffi. Everything here is reached through native.dart, which swaps in
// native_web.dart where dart:ffi doesn't exist.
import 'dart:ffi';
import 'dart:typed_data';

/// Whether native memory and cross-isolate waiting are available.
const bool nativeAvailable = true;

final bool _windows = Abi.current().toString().startsWith('windows');

// C's allocator: ucrtbase on Windows, the process's own libc elsewhere
final DynamicLibrary _libc =
    _windows ? DynamicLibrary.open('ucrtbase.dll') : DynamicLibrary.process();

final Pointer<Void> Function(int) _malloc = _libc.lookupFunction<
    Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc');

final Pointer<NativeFunction<Void Function(Pointer<Void>)>> _freePointer =
    _libc.lookup('free');

// native addresses of typed lists this library allocated
final Expando<int> _addresses = Expando('native address');

Pointer<Void> _allocate(int bytes) {
  final pointer = _malloc(bytes < 1 ? 1 : bytes);
  if (pointer.address == 0) throw StateError('Out of native memory');
  return pointer;
}

/// Where [list]'s values live in native memory, or `null` when they live
/// in Dart memory.
int? addressOf(TypedData list) => _addresses[list];

/// A new zeroed list in native memory, freed when the list is no longer
/// used.
Int32List ownedInt32(int length) {
  final pointer = _allocate(length * 4).cast<Int32>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast())
    ..fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new zeroed list in native memory, freed when the list is no longer
/// used.
Int64List ownedInt64(int length) {
  final pointer = _allocate(length * 8).cast<Int64>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast())
    ..fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new zeroed list in native memory, freed when the list is no longer
/// used.
Float32List ownedFloat32(int length) {
  final pointer = _allocate(length * 4).cast<Float>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast())
    ..fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new zeroed list in native memory, freed when the list is no longer
/// used.
Float64List ownedFloat64(int length) {
  final pointer = _allocate(length * 8).cast<Double>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast())
    ..fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new zeroed list in native memory, freed when the list is no longer
/// used.
Uint32List ownedUint32(int length) {
  final pointer = _allocate(length * 4).cast<Uint32>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast())
    ..fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A new zeroed list in native memory, freed when the list is no longer
/// used.
Uint8List ownedUint8(int length) {
  final pointer = _allocate(length).cast<Uint8>();
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast())
    ..fillRange(0, length, 0);
  _addresses[list] = pointer.address;
  return list;
}

/// A copy of [data] in native memory that nothing owns yet; one isolate
/// must adopt it, as with [adoptInt32], or it is never freed.
int rawCopy(TypedData data) {
  final bytes = data.lengthInBytes;
  final pointer = _allocate(bytes).cast<Uint8>();
  pointer
      .asTypedList(bytes)
      .setAll(0, data.buffer.asUint8List(data.offsetInBytes, bytes));
  return pointer.address;
}

/// Takes ownership of native memory at [address], made by [rawCopy] in
/// any isolate: it is freed once the returned list is no longer used.
Int32List adoptInt32(int address, int length) {
  final pointer = Pointer<Int32>.fromAddress(address);
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  _addresses[list] = address;
  return list;
}

/// Takes ownership of native memory at [address], made by [rawCopy] in
/// any isolate: it is freed once the returned list is no longer used.
Int64List adoptInt64(int address, int length) {
  final pointer = Pointer<Int64>.fromAddress(address);
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  _addresses[list] = address;
  return list;
}

/// Takes ownership of native memory at [address], made by [rawCopy] in
/// any isolate: it is freed once the returned list is no longer used.
Float32List adoptFloat32(int address, int length) {
  final pointer = Pointer<Float>.fromAddress(address);
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  _addresses[list] = address;
  return list;
}

/// Takes ownership of native memory at [address], made by [rawCopy] in
/// any isolate: it is freed once the returned list is no longer used.
Float64List adoptFloat64(int address, int length) {
  final pointer = Pointer<Double>.fromAddress(address);
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  _addresses[list] = address;
  return list;
}

/// Takes ownership of native memory at [address], made by [rawCopy] in
/// any isolate: it is freed once the returned list is no longer used.
Uint32List adoptUint32(int address, int length) {
  final pointer = Pointer<Uint32>.fromAddress(address);
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  _addresses[list] = address;
  return list;
}

/// Takes ownership of native memory at [address], made by [rawCopy] in
/// any isolate: it is freed once the returned list is no longer used.
Uint8List adoptUint8(int address, int length) {
  final pointer = Pointer<Uint8>.fromAddress(address);
  final list = pointer.asTypedList(length,
      finalizer: _freePointer.cast(), token: pointer.cast());
  _addresses[list] = address;
  return list;
}

// views onto memory another isolate owns; they never free it

Int32List viewInt32(int address, int length) =>
    Pointer<Int32>.fromAddress(address).asTypedList(length);

Int64List viewInt64(int address, int length) =>
    Pointer<Int64>.fromAddress(address).asTypedList(length);

Float32List viewFloat32(int address, int length) =>
    Pointer<Float>.fromAddress(address).asTypedList(length);

Float64List viewFloat64(int address, int length) =>
    Pointer<Double>.fromAddress(address).asTypedList(length);

Uint32List viewUint32(int address, int length) =>
    Pointer<Uint32>.fromAddress(address).asTypedList(length);

Uint8List viewUint8(int address, int length) =>
    Pointer<Uint8>.fromAddress(address).asTypedList(length);

// the OS's own lock and condition variable

const int _lockBytes = 128;
const int _errorBytes = 2048;

final class _Windows {
  static final DynamicLibrary _kernel = DynamicLibrary.open('kernel32.dll');
  static final initLock = _kernel.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('InitializeSRWLock');
  static final lock = _kernel.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('AcquireSRWLockExclusive');
  static final unlock = _kernel.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('ReleaseSRWLockExclusive');
  static final initCondition = _kernel.lookupFunction<
      Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('InitializeConditionVariable');
  static final wait = _kernel.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>, Uint32, Uint32),
      int Function(
          Pointer<Void>, Pointer<Void>, int, int)>('SleepConditionVariableSRW');
  static final wakeAll = _kernel.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('WakeAllConditionVariable');
}

final class _Posix {
  static final initLock = _libc.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>),
      int Function(Pointer<Void>, Pointer<Void>)>('pthread_mutex_init');
  static final lock = _libc.lookupFunction<Int32 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('pthread_mutex_lock');
  static final unlock = _libc.lookupFunction<Int32 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('pthread_mutex_unlock');
  static final initCondition = _libc.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>),
      int Function(Pointer<Void>, Pointer<Void>)>('pthread_cond_init');
  static final wait = _libc.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>),
      int Function(Pointer<Void>, Pointer<Void>)>('pthread_cond_wait');
  static final wakeAll = _libc.lookupFunction<Int32 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('pthread_cond_broadcast');
}

/// A countdown one isolate waits on while others count it down, in native
/// memory so every isolate can reach it by [address].
///
/// The lock also orders memory: whatever a worker wrote before counting
/// down is visible to the waiter once [wait] returns.
final class Latch {
  /// Where the latch lives; pass it to other isolates and rebuild it there
  /// with [Latch.at].
  final int address;

  Latch._(this.address);

  /// A new latch. It is never freed; a pool keeps one for its lifetime.
  factory Latch() {
    final memory = _allocate(2 * _lockBytes + 16 + _errorBytes);
    final latch = Latch._(memory.address);
    if (_windows) {
      _Windows.initLock(latch._lock);
      _Windows.initCondition(latch._condition);
    } else {
      _Posix.initLock(latch._lock, nullptr);
      _Posix.initCondition(latch._condition, nullptr);
    }
    latch._count.value = 0;
    latch._errorLength.value = 0;
    return latch;
  }

  /// The latch at [address], made by another isolate.
  factory Latch.at(int address) => Latch._(address);

  Pointer<Void> get _lock => Pointer<Void>.fromAddress(address);

  Pointer<Void> get _condition =>
      Pointer<Void>.fromAddress(address + _lockBytes);

  Pointer<Int64> get _count =>
      Pointer<Int64>.fromAddress(address + 2 * _lockBytes);

  // the first failure's message, as UTF-8
  Pointer<Int64> get _errorLength =>
      Pointer<Int64>.fromAddress(address + 2 * _lockBytes + 8);

  Uint8List get _error =>
      Pointer<Uint8>.fromAddress(address + 2 * _lockBytes + 16)
          .asTypedList(_errorBytes);

  void _acquire() => _windows ? _Windows.lock(_lock) : _Posix.lock(_lock);

  void _release() => _windows ? _Windows.unlock(_lock) : _Posix.unlock(_lock);

  /// Sets the count before handing out [count] jobs.
  void reset(int count) {
    _acquire();
    _count.value = count;
    _errorLength.value = 0;
    _release();
  }

  /// Counts one job done, waking the waiter after the last. A job that
  /// failed passes its [error], and the first one is kept for [wait].
  void countDown({List<int>? error}) {
    _acquire();
    if (error != null && _errorLength.value == 0) {
      final length = error.length < _errorBytes ? error.length : _errorBytes;
      _error.setRange(0, length, error);
      _errorLength.value = length;
    }
    final left = --_count.value;
    if (left == 0) {
      _windows ? _Windows.wakeAll(_condition) : _Posix.wakeAll(_condition);
    }
    _release();
  }

  /// Blocks this isolate until the count reaches zero; returns the first
  /// failure's message, as UTF-8, or `null` when every job succeeded.
  Uint8List? wait() {
    _acquire();
    while (_count.value > 0) {
      if (_windows) {
        _Windows.wait(_condition, _lock, 0xFFFFFFFF, 0);
      } else {
        _Posix.wait(_condition, _lock);
      }
    }
    final length = _errorLength.value;
    final error =
        length == 0 ? null : Uint8List.fromList(_error.sublist(0, length));
    _release();
    return error;
  }
}
