// Stands in for native_io.dart where dart:ffi doesn't exist, such as on
// the web: there is no native memory, so work stays on one core.
import 'dart:typed_data';

/// Whether native memory and cross-isolate waiting are available.
const bool nativeAvailable = false;

Never _unsupported() =>
    throw UnsupportedError('Worker pools need dart:ffi, which the web lacks');

int? addressOf(TypedData list) => null;

Int32List ownedInt32(int length) => _unsupported();
Int64List ownedInt64(int length) => _unsupported();
Float32List ownedFloat32(int length) => _unsupported();
Float64List ownedFloat64(int length) => _unsupported();
Uint32List ownedUint32(int length) => _unsupported();
Uint8List ownedUint8(int length) => _unsupported();

int rawCopy(TypedData data) => _unsupported();

Int32List adoptInt32(int address, int length) => _unsupported();
Int64List adoptInt64(int address, int length) => _unsupported();
Float32List adoptFloat32(int address, int length) => _unsupported();
Float64List adoptFloat64(int address, int length) => _unsupported();
Uint32List adoptUint32(int address, int length) => _unsupported();
Uint8List adoptUint8(int address, int length) => _unsupported();

Int32List viewInt32(int address, int length) => _unsupported();
Int64List viewInt64(int address, int length) => _unsupported();
Float32List viewFloat32(int address, int length) => _unsupported();
Float64List viewFloat64(int address, int length) => _unsupported();
Uint32List viewUint32(int address, int length) => _unsupported();
Uint8List viewUint8(int address, int length) => _unsupported();

final class Latch {
  final int address = 0;

  factory Latch() => _unsupported();

  factory Latch.at(int address) => _unsupported();

  void reset(int count) => _unsupported();

  void countDown({List<int>? error}) => _unsupported();

  Uint8List? wait() => _unsupported();
}
