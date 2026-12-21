// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

/// GZIP needs dart:io; on the web, decompress before reading.
Uint8List gunzip(Uint8List data) =>
    throw UnsupportedError('GZIP data cannot be read on the web');
