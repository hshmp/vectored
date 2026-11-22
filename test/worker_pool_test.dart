@TestOn('vm')
@Tags(['pool'])
library;

import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vectored/src/parallel/native.dart';
import 'package:vectored/vectored.dart';

// a job that sums part of shared native memory into its own result slot
void Function() _sumJob(
        int data, int length, int results, int slot, int start, int end) =>
    () {
      final values = viewFloat64(data, length);
      var sum = 0.0;
      for (var i = start; i < end; i++) {
        sum += values[i];
      }
      viewFloat64(results, 8)[slot] = sum;
    };

void main() {
  late WorkerPool pool;
  setUpAll(() async => pool = await WorkerPool.start(4));
  tearDownAll(() => pool.close());

  test('blocking jobs read shared memory and report through it', () {
    const length = 100000;
    final data = ownedFloat64(length);
    for (var i = 0; i < length; i++) {
      data[i] = i.toDouble();
    }
    final results = ownedFloat64(8);
    final dataAddress = addressOf(data)!;
    final resultsAddress = addressOf(results)!;
    for (var round = 0; round < 20; round++) {
      results.fillRange(0, 8, 0);
      pool.runAndWait([
        for (var slot = 0; slot < 8; slot++)
          _sumJob(dataAddress, length, resultsAddress, slot, slot * length ~/ 8,
              (slot + 1) * length ~/ 8),
      ]);
      expect(
          results.reduce((a, b) => a + b), equals(length * (length - 1) / 2));
    }
    // native memory lives as long as its list: keep it reachable until
    // the workers are done, or it may be freed under them
    expect(data[length - 1], equals(length - 1));
  });

  test('a failing job throws once every job is done', () {
    expect(
        () => pool.runAndWait([
              () {},
              () => throw StateError('boom'),
              () {},
            ]),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('boom'))));
    // the pool still works afterwards
    pool.runAndWait([() {}, () {}]);
  });

  test('async jobs return their results in order', () async {
    final results = await pool.run([for (var i = 0; i < 10; i++) () => i * i]);
    expect(results, equals([for (var i = 0; i < 10; i++) i * i]));
    await expectLater(pool.run([() => throw ArgumentError('bad')]),
        throwsA(isA<StateError>()));
  });

  test('native lists are ordinary typed lists', () {
    final list = ownedInt32(5)..setAll(0, [1, 2, 3, 4, 5]);
    expect(list, isA<Int32List>());
    expect(list.reduce((a, b) => a + b), equals(15));
    expect(addressOf(Int32List(3)), isNull);
  });
}
