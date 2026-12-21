// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

/// The smallest input, in bytes, that readers split across a worker pool;
/// smaller inputs read faster on one core. Not exported: tests lower it.
int poolReadThreshold = 1 << 22;
