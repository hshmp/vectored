import 'dart:math';

import 'package:test/test.dart';
import 'package:vectored/vectored.dart';

void main() {
  final seen = Column.ints('seen');
  final speed = Column.doubles('speed').nullable;
  final route = Column.strings('route');

  test('deleteWhere keeps a sliding window exact', () {
    final random = Random(21);
    final frame = DataFrame([seen, speed, route], chunkSize: 64);
    final rows = <(int, double?, String)>[];
    final bySpeed = frame.index(speed);
    var clock = 0;
    for (var step = 0; step < 200; step++) {
      for (var i = 0; i < random.nextInt(40); i++) {
        final row = (
          clock + random.nextInt(5),
          random.nextInt(6) == 0 ? null : random.nextInt(800) / 8,
          'r${random.nextInt(9)}',
        );
        frame.add((r) => r
          ..set(seen, row.$1)
          ..set(speed, row.$2)
          ..set(route, row.$3));
        rows.add(row);
      }
      clock += 3;
      // warm totals first, so the deletes must keep them current
      frame.sum(speed);
      frame.max(speed);
      final cutoff = clock - 60;
      final expected = rows.where((r) => r.$1 < cutoff).length;
      expect(frame.deleteWhere(seen.lt(cutoff)), equals(expected));
      rows.removeWhere((r) => r.$1 < cutoff);
      if (step % 37 == 0) frame.compact();

      final speeds = [for (final r in rows) r.$2].whereType<double>().toList();
      expect(frame.length, equals(rows.length));
      expect(frame.count(speed), equals(speeds.length));
      expect(
          frame.sum(speed), closeTo(speeds.fold(0.0, (a, b) => a + b), 1e-6));
      expect(
          frame.min(speed), equals(speeds.isEmpty ? null : speeds.reduce(min)));
      expect(
          frame.max(speed), equals(speeds.isEmpty ? null : speeds.reduce(max)));
      expect(frame.values(seen), equals([for (final r in rows) r.$1]));
      expect(bySpeed.ordered().column(speed).toList(), equals(speeds..sort()));
      expect(frame.deletedCount + frame.length, equals(frame.physicalLength));
      expect(
          frame.deadRatio,
          frame.physicalLength == 0
              ? 0
              : frame.deletedCount / frame.physicalLength);
    }
    expect(frame.deleteWhere(seen.lt(0)), equals(0));
  });
}
