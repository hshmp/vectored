// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

/// A fixed set of worker isolates that tables use to spread work across
/// CPU cores.
///
/// The web has no shared native memory, so pools can't start there, and
/// tables always run on one core.
final class WorkerPool {
  WorkerPool._();

  /// Throws: worker pools need dart:ffi, which the web lacks.
  static Future<WorkerPool> start(int size) =>
      throw UnsupportedError('Worker pools need dart:ffi, which the web lacks');

  int get size => 0;

  bool get isClosed => true;

  void runAndWait(List<void Function()> jobs, {Object? keepAlive}) =>
      throw UnsupportedError('Worker pools need dart:ffi');

  Future<List<R>> run<R>(List<R Function()> jobs) =>
      throw UnsupportedError('Worker pools need dart:ffi');

  Future<void> close() async {}
}
