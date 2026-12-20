import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/analytics/domain/series.dart';
import 'package:mobile/features/analytics/domain/series_math.dart';

final t0 = DateTime.utc(2026, 11, 1);

SeriesPoint raw(int sec, double v) =>
    SeriesPoint(ts: t0.add(Duration(seconds: sec)), min: v, max: v, avg: v);

SeriesPoint agg(int minute, double mn, double mx, double av, [int n = 6]) => SeriesPoint(
    ts: t0.add(Duration(minutes: minute)), min: mn, max: mx, avg: av, count: n);

void main() {
  group('выбор бакета по диапазону (bucket=auto), 8 кейсов', () {
    final cases = <(Duration, SeriesBucket, int?)>[
      (const Duration(minutes: 30), SeriesBucket.raw, null),
      (const Duration(hours: 1), SeriesBucket.raw, null),
      (const Duration(hours: 1, seconds: 1), SeriesBucket.m1, 61),
      (const Duration(hours: 6), SeriesBucket.m1, 360),
      (const Duration(hours: 24), SeriesBucket.m15, 96),
      (const Duration(days: 7), SeriesBucket.m15, 672),
      (const Duration(days: 30), SeriesBucket.h1, 720),
      (const Duration(days: 365), SeriesBucket.d1, 365),
    ];
    for (final (range, bucket, points) in cases) {
      test('$range -> ${bucket.wire}', () {
        final b = BucketPolicy.choose(range);
        expect(b, bucket);
        if (points != null) {
          expect((range.inSeconds / b.width.inSeconds).ceil(), points);
          expect(points, lessThanOrEqualTo(BucketPolicy.defaultMaxPoints));
        }
      });
    }

    test('меньший лимит точек -> более крупный бакет', () {
      expect(BucketPolicy.choose(const Duration(hours: 6), maxPoints: 100), SeriesBucket.m15);
    });
  });

  group('LTTB', () {
    final pts = [for (var i = 0; i < 5000; i++) raw(i, math.sin(i / 20))];

    test('первая и последняя точки сохраняются, число точек = порог', () {
      final out = lttb(pts, 800);
      expect(out.length, 800);
      expect(out.first, pts.first);
      expect(out.last, pts.last);
      for (var i = 1; i < out.length; i++) {
        expect(out[i].ts.isAfter(out[i - 1].ts), isTrue);
      }
    });

    test('одиночный пик не теряется (в отличие от «каждой N-й точки»)', () {
      final flat = [for (var i = 0; i < 3000; i++) raw(i, 22)];
      flat[1777] = raw(1777, 90);
      final everyNth = [for (var i = 0; i < flat.length; i += 4) flat[i]];
      expect(everyNth.map((p) => p.avg).reduce(math.max), 22);
      expect(lttb(flat, 750).map((p) => p.avg).reduce(math.max), 90);
    });

    test('меньше порога — ряд не меняется', () {
      expect(lttb(pts.sublist(0, 10), 800).length, 10);
      expect(lttb(const [], 800), isEmpty);
    });
  });

  group('разбиение на сегменты по разрывам', () {
    const step = Duration(minutes: 1);

    test('gap > 3 × bucket — новый сегмент; ровно 3 × bucket — тот же', () {
      final pts = [
        agg(0, 1, 1, 1), agg(1, 1, 1, 1), agg(2, 1, 1, 1),
        agg(5, 1, 1, 1), // +3 мин = 3 × step — ещё не разрыв
        agg(9, 1, 1, 1), // +4 мин — разрыв
        agg(10, 1, 1, 1),
      ];
      final segs = splitOnGaps(pts, step);
      expect(segs.map((s) => s.length), [4, 2]);
      expect(segs.expand((s) => s).toList(), pts); // ни одна точка не потеряна
    });

    test('ряд без разрывов — один сегмент; пустой — ноль сегментов', () {
      expect(splitOnGaps([for (var i = 0; i < 50; i++) agg(i, 1, 1, 1)], step).length, 1);
      expect(splitOnGaps(const [], step), isEmpty);
    });

    test('одиночная точка между двумя разрывами — отдельный сегмент', () {
      final segs = splitOnGaps([agg(0, 1, 1, 1), agg(30, 1, 1, 1), agg(60, 1, 1, 1)], step);
      expect(segs.map((s) => s.length), [1, 1, 1]);
    });
  });

  group('статистика', () {
    test('min/max/avg/p95/count и доля пропусков', () {
      // час при интервале 10 с = 360 измерений; есть 45 бакетов по 6 = 270
      final pts = [for (var i = 0; i < 45; i++) agg(i, 22.0, 22.4, 22.2)];
      final s = computeStats(pts, range: const Duration(hours: 1), intervalSec: 10);
      expect(s.count, 270);
      expect(s.expected, 360);
      expect(s.missingRatio, closeTo(0.25, 1e-9));
      expect(s.min, 22.0);
      expect(s.max, 22.4);
      expect(s.avg, closeTo(22.2, 1e-9));
      expect(s.p95, closeTo(22.2, 1e-9));
      expect(s.p95Approximate, isTrue); // посчитан по средним бакетов
    });

    test('avg скрывает аварию, max — показывает', () {
      final pts = [for (var i = 0; i < 60; i++) agg(i, 22.0, 22.4, 22.2)];
      pts[30] = agg(30, 22.0, 90.0, 33.5); // пик 90 °C на одну точку из шести
      final s = computeStats(pts, range: const Duration(hours: 1), intervalSec: 10);
      expect(s.max, 90.0);
      expect(s.avg, lessThan(23));
    });

    test('пустой период: 100 % пропусков, значения — null (на экране «—», не 0)', () {
      final s = computeStats(const [], range: const Duration(hours: 1), intervalSec: 10);
      expect(s.count, 0);
      expect(s.missingRatio, 1);
      expect(s.avg, isNull);
      expect(s.min, isNull);
    });

    test('«значение не менялось» ≠ «данных не было»', () {
      final flat = [for (var i = 0; i < 360; i++) raw(i * 10, 21.0)];
      final s = computeStats(flat, range: const Duration(hours: 1), intervalSec: 10);
      expect(s.missingRatio, 0); // точки есть — пропусков нет
      expect(s.min, s.max); // хотя линия ровная
      expect(s.p95Approximate, isFalse);
    });

    test('percentile — линейная интерполяция, как percentile_cont', () {
      expect(percentile([for (var i = 1; i <= 100; i++) i.toDouble()], 0.95), closeTo(95.05, 1e-9));
      expect(percentile(const [], 0.95), isNull);
    });
  });

  group('агрегация сырых точек в бакеты', () {
    test('min/max/avg/count по минутам, пустые бакеты не создаются', () {
      final pts = [
        raw(0, 20), raw(10, 22), raw(20, 24), // минута 0
        raw(180, 30), // минута 3 (минуты 1–2 пусты)
      ];
      final out = aggregate(pts, const Duration(minutes: 1));
      expect(out.length, 2);
      expect(out[0].min, 20);
      expect(out[0].max, 24);
      expect(out[0].avg, 22);
      expect(out[0].count, 3);
      expect(out[1].ts, t0.add(const Duration(minutes: 3)));
    });
  });

  group('EWMA-детектор аномалий на ряде', () {
    List<SeriesPoint> normal(int n, {int seed = 1}) {
      final r = math.Random(seed);
      return [
        for (var i = 0; i < n; i++)
          raw(i * 10, 22 + 2 * math.sin(i / 60) + (r.nextDouble() - 0.5) * 0.3),
      ];
    }

    test('выброс по среднему находится', () {
      final pts = normal(300)..[200] = raw(2000, 60);
      expect(detectAnomalies(pts), contains(200));
    });

    test('пик внутри бакета: среднее в норме, но max — аномалия', () {
      final pts = [for (var i = 0; i < 200; i++) agg(i, 21.9, 22.1, 22.0)];
      pts[150] = agg(150, 21.9, 90.0, 22.3); // avg почти не сдвинулся
      expect(detectAnomalies(pts), contains(150));
    });

    test('на обычном сигнале ложных срабатываний < 1 %', () {
      var total = 0, flagged = 0;
      for (var seed = 1; seed <= 5; seed++) {
        final pts = normal(2000, seed: seed);
        total += pts.length;
        flagged += detectAnomalies(pts).length;
      }
      expect(flagged / total, lessThan(0.01));
    });

    test('постоянный сигнал с шумом в последнем знаке — не аномалия', () {
      final pts = [for (var i = 0; i < 300; i++) raw(i * 10, i.isEven ? 21.00 : 21.01)];
      expect(detectAnomalies(pts), isEmpty);
    });

    test('короткий ряд (меньше прогрева) — пусто', () {
      expect(detectAnomalies(normal(10)), isEmpty);
    });
  });

  test('выход за пороги определяется по min/max бакета, а не по среднему', () {
    final pts = [agg(0, 20, 22, 21), agg(1, 20, 31, 22), agg(2, 14, 22, 21), agg(3, 20, 22, 21)];
    expect(thresholdBreaches(pts, high: 30), [1]);
    expect(thresholdBreaches(pts, low: 15), [2]);
    expect(thresholdBreaches(pts, low: 15, high: 30), [1, 2]);
    expect(thresholdBreaches(pts), isEmpty);
  });

  group('стабильная ось Y (niceMin/niceMax с гистерезисом)', () {
    test('границы округляются до «красивого» шага', () {
      final axis = NiceAxis();
      final (lo, hi) = axis.fit(21.3, 23.8);
      expect(lo, 21);
      expect(hi, 24);
      expect(axis.step, 1);
    });

    test('небольшое изменение данных ось не двигает', () {
      final axis = NiceAxis()..fit(20.2, 27.9); // 20..28
      final before = (axis.min, axis.max);
      axis.fit(21.0, 26.5); // данные внутри и занимают > 50 % диапазона
      expect((axis.min, axis.max), before);
    });

    test('выход за границу расширяет сразу, сужение — только при сильном сжатии', () {
      final axis = NiceAxis()..fit(20.2, 27.9);
      axis.fit(20.5, 33.0);
      expect(axis.max, greaterThanOrEqualTo(33));
      expect(axis.min, 20); // нижняя граница не «прыгнула»
      final wide = (axis.min, axis.max);
      axis.fit(21.0, 29.0); // всё ещё > 50 % — остаёмся
      expect((axis.min, axis.max), wide);
      axis.fit(22.0, 23.0); // < 50 % — ось подстраивается
      expect(axis.max - axis.min, lessThan(wide.$2 - wide.$1));
    });

    test('постоянное значение не даёт нулевой диапазон', () {
      final axis = NiceAxis();
      final (lo, hi) = axis.fit(21, 21);
      expect(hi, greaterThan(lo));
    });
  });
}
