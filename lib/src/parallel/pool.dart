// The worker pool, or a stand-in where isolates can't share memory.
export 'pool_web.dart' if (dart.library.ffi) 'pool_io.dart';
