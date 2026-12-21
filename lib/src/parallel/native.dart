// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

// Native memory and cross-isolate waiting, or a stand-in without dart:ffi.
export 'native_web.dart' if (dart.library.io) 'native_io.dart';
