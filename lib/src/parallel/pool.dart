// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

// The worker pool, or a stand-in where isolates can't share memory.
export 'pool_web.dart' if (dart.library.io) 'pool_io.dart';
