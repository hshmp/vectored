// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

// Reading and writing parts of files, where dart:io exists.
export 'file_access_web.dart' if (dart.library.io) 'file_access_io.dart';
