// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';
import 'dart:typed_data';

/// The bytes compressed in GZIP or zlib [data].
Uint8List gunzip(Uint8List data) {
  final isGzip = data.length > 1 && data[0] == 0x1F && data[1] == 0x8B;
  final out = isGzip ? gzip.decode(data) : zlib.decode(data);
  return out is Uint8List ? out : Uint8List.fromList(out);
}
