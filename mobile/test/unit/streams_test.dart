import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/streams/dedupe.dart';
import 'package:mobile/core/streams/gap_detector.dart';
import 'package:mobile/core/streams/moving_window.dart';
import 'package:mobile/core/streams/throttle.dart';

void main() {
  group('dedupe', () {
    test('пропускает только первое вхождение', () async {
      final out = await Stream.fromIterable([1, 2, 2, 3, 1, 3])
          .transform(dedupe<int>((v) => v))
          .toList();
      expect(out, [1, 2, 3]);
    });

    test('окно ограничено: память не растёт (size <= capacity)', () {
      final d = Deduplicator<int>(capacity: 100);
      for (var i = 0; i < 1000000; i++) {
        d.isNew(i);
      }
      expect(d.size, 100);
    });

    test('ключ, вытесненный из окна, снова считается новым', () {
      final d = Deduplicator<int>(capacity: 2);
      expect(d.isNew(1), isTrue);
      expect(d.isNew(2), isTrue);
      expect(d.isNew(1), isFalse);
      expect(d.isNew(3), isTrue); // вытесняет 1
      expect(d.isNew(1), isTrue);
    });
  });

  group('movingWindow', () {
    test('min/max/avg/count по последним N', () async {
      final stats = await Stream.fromIterable([1.0, 5.0, 3.0, 10.0])
          .transform(movingWindow(3))
          .toList();
      final last = stats.last;
      expect(last.count, 3);
      expect(last.min, 3.0);
      expect(last.max, 10.0);
      expect(last.avg, closeTo(6.0, 1e-9)); // double сравниваем через closeTo
    });

    test('пустое окно -> count 0', () {
      expect(MovingWindow(5).stats.count, 0);
    });
  });

  group('gapDetector', () {
    final t0 = DateTime.utc(2026, 1, 1);

    test('вставляет Gap при разрыве > 3x интервала', () async {
      final ts = [0, 10, 20, 2420, 2430].map((s) => t0.add(Duration(seconds: s)));
      final out = await Stream.fromIterable(ts)
          .transform(gapDetector<DateTime>(
            tsOf: (t) => t,
            seriesOf: (_) => 's',
            expectedInterval: const Duration(seconds: 10),
          ))
          .toList();
      final gaps = out.whereType<GapItem<DateTime>>().toList();
      expect(gaps, hasLength(1));
      expect(gaps.single.gap.duration, const Duration(minutes: 40));
      expect(out.whereType<DataItem<DateTime>>(), hasLength(5));
    });

    test('ровно 3x — ещё не разрыв; out-of-order не создаёт gap', () {
      final d = GapDetector(expectedInterval: const Duration(seconds: 10));
      expect(d.observe('s', t0), isNull);
      expect(d.observe('s', t0.add(const Duration(seconds: 30))), isNull);
      expect(d.observe('s', t0.add(const Duration(seconds: 5))), isNull);
      expect(d.observe('s', t0.add(const Duration(seconds: 61))), isNotNull);
    });
  });

  group('throttleLatest', () {
    test('первое сразу, последнее — в конце окна, промежуточные отброшены', () {
      fakeAsync((async) {
        final c = StreamController<int>();
        final got = <int>[];
        c.stream
            .transform(throttleLatest(const Duration(milliseconds: 250)))
            .listen(got.add);
        for (var i = 1; i <= 20; i++) {
          c.add(i);
          async.elapse(const Duration(milliseconds: 10)); // 100 Гц
        }
        async.elapse(const Duration(seconds: 1));
        expect(got.first, 1);
        expect(got.last, 20);
        expect(got.length, lessThanOrEqualTo(3));
        c.close();
      });
    });

    test('при 20 Гц за 10 с выходит ~4 Гц (<= 41 событие)', () {
      fakeAsync((async) {
        final c = StreamController<int>();
        var count = 0;
        c.stream
            .transform(throttleLatest(const Duration(milliseconds: 250)))
            .listen((_) => count++);
        for (var i = 0; i < 200; i++) {
          c.add(i);
          async.elapse(const Duration(milliseconds: 50));
        }
        async.flushTimers();
        expect(count, inInclusiveRange(38, 42));
        c.close();
      });
    });
  });
}
