// Native memory and cross-isolate waiting, or a stand-in without dart:ffi.
export 'native_web.dart' if (dart.library.ffi) 'native_io.dart';
