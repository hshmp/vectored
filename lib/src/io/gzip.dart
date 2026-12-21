// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

// GZIP decoding through dart:io where it exists.
export 'gzip_web.dart' if (dart.library.io) 'gzip_io.dart';
