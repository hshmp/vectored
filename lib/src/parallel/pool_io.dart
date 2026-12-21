// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:isolate';

import 'native_io.dart';

/// A fixed set of worker isolates that tables use to spread work across
/// CPU cores.
///
/// A pool is always explicit: tables only use one when given it, as in
/// `DataFrame.of(columns, workers: pool)`, and tables made from them, by
/// joins, filters and so on, use it too. Nothing else changes, and results
/// are the same as on one core, in the same order.
///
/// A pool costs its isolates' memory and keeps those cores busy while it
/// works, so start one only where large tables need it, and [close] it
/// when done.
///
/// ```dart
/// final workers = await WorkerPool.start(8);
/// final sales = DataFrame.of([...], workers: workers);
/// sales.filter(amount.gt(100)); // the same call, on 8 cores
/// await workers.close();
/// ```
final class WorkerPool {
  final List<Isolate> _isolates;
  final List<SendPort> _workers;
  final Latch _latch;
  int _next = 0;
  bool _closed = false;

  // what running jobs reach only by address; see [runAndWait]
  final List<Object?> _held = [];

  WorkerPool._(this._isolates, this._workers, this._latch);

  /// Starts [size] worker isolates; one per CPU core suits most work.
  static Future<WorkerPool> start(int size) async {
    RangeError.checkValueInInterval(size, 1, 1024, 'size');
    final isolates = <Isolate>[];
    final workers = <SendPort>[];
    for (var i = 0; i < size; i++) {
      final ready = ReceivePort();
      isolates.add(await Isolate.spawn(_work, ready.sendPort,
          debugName: 'vectored worker $i'));
      workers.add(await ready.first as SendPort);
    }
    return WorkerPool._(isolates, workers, Latch());
  }

  /// The number of worker isolates.
  int get size => _workers.length;

  /// Whether [close] was called.
  bool get isClosed => _closed;

  /// Runs every job on the workers and blocks until all are done.
  ///
  /// Each job is sent to a worker isolate, so it must be sendable: it can
  /// capture numbers, strings, lists and plain objects, but not open
  /// ports, native pointers or finalizers. Jobs report back through
  /// native memory they were given the address of. The first job to fail
  /// throws here, once every job has finished.
  ///
  /// Native memory is freed once the lists that own it are no longer used,
  /// and a job's bare address doesn't count as a use, so pass the lists the
  /// jobs read or write as [keepAlive]: the pool holds them until every job
  /// is done.
  void runAndWait(List<void Function()> jobs, {Object? keepAlive}) {
    _checkOpen();
    if (jobs.isEmpty) return;
    _latch.reset(jobs.length);
    _held.add(keepAlive);
    for (final job in jobs) {
      _workers[_next++ % _workers.length].send((_latch.address, job));
    }
    final error = _latch.wait();
    _held.removeLast();
    if (error != null) {
      throw StateError('A worker job failed: ${utf8.decode(error)}');
    }
  }

  /// Runs every job on the workers, completing with their results in job
  /// order; this isolate stays free meanwhile.
  ///
  /// Jobs must be sendable, as for [runAndWait], and so must their
  /// results. The first job to fail completes the future with its error.
  Future<List<R>> run<R>(List<R Function()> jobs) async {
    _checkOpen();
    if (jobs.isEmpty) return [];
    final replies = ReceivePort();
    try {
      for (var i = 0; i < jobs.length; i++) {
        _workers[_next++ % _workers.length]
            .send((replies.sendPort, i, jobs[i]));
      }
      final results = List<R?>.filled(jobs.length, null);
      var left = jobs.length;
      await for (final reply in replies) {
        final (index, result, error) = reply as (int, Object?, String?);
        if (error != null) throw StateError('A worker job failed: $error');
        results[index] = result as R;
        if (--left == 0) break;
      }
      return results.cast<R>();
    } finally {
      replies.close();
    }
  }

  /// Stops the workers. Work already running finishes first; tables that
  /// used this pool go back to one core.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final isolate in _isolates) {
      isolate.kill(priority: Isolate.beforeNextEvent);
    }
  }

  void _checkOpen() {
    if (_closed) throw StateError('This worker pool was closed');
  }
}

/// A worker isolate: runs each job it is sent, then reports back.
void _work(SendPort ready) {
  final inbox = RawReceivePort();
  inbox.handler = (Object? message) {
    switch (message) {
      case (int latch, void Function() job):
        List<int>? error;
        try {
          job();
        } catch (e, stack) {
          error = utf8.encode('$e\n$stack');
        }
        Latch.at(latch).countDown(error: error);
      case (SendPort reply, int index, Object? Function() job):
        try {
          reply.send((index, job(), null));
        } catch (e, stack) {
          reply.send((index, null, '$e\n$stack'));
        }
    }
  };
  ready.send(inbox.sendPort);
}
