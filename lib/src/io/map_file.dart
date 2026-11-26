// Mapping files into memory, where dart:ffi exists.
export 'map_file_web.dart' if (dart.library.ffi) 'map_file_io.dart';
