// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

// Mapping files into memory, where dart:ffi exists.
export 'map_file_web.dart' if (dart.library.io) 'map_file_io.dart';
