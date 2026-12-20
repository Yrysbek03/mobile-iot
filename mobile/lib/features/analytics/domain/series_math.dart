import 'dart:math' as math;

import '../../../core/rules/ewma.dart';
import 'series.dart';

/// Правила выбора бакета и прореживания — зеркало backend (`app/analytics.py`).
/// На клиенте они нужны мок-режиму и для того, чтобы один и тот же набор
/// кейсов проверялся тестами с обеих сторон.
class BucketPolicy {
  const BucketPolicy._();

  static const defaultMaxPoints = 800;
  static const rawAutoMaxRange = Duration(hours: 1);
  static const rawMaxRange = Duration(hours: 6);

  /// 1 ч -> raw, 6 ч -> 1m, 24 ч -> 15m, 7 д -> 15m, 30 д -> 1h, 1 год -> 1d.
  static SeriesBucket choose(Duration range, {int maxPoints = defaultMaxPoints}) {
    if (range <= rawAutoMaxRange) return SeriesBucket.raw;
    for (final b in SeriesBucket.values.skip(1)) {
      if (range.inSeconds / b.width.inSeconds <= maxPoints) return b;
    }
    return SeriesBucket.d1;
  }
}

/// Largest-Triangle-Three-Buckets: до [threshold] точек с сохранением формы.
/// Первая и последняя точки остаются всегда; в отличие от «каждой N-й»
/// одиночный пик не пропадает.
List<SeriesPoint> lttb(List<SeriesPoint> points, int threshold) {
  final n = points.length;
  if (threshold >= n || threshold <= 2) return List.of(points);
  double x(int i) => points[i].ts.millisecondsSinceEpoch.toDouble();
  double y(int i) => points[i].avg;
  final every = (n - 2) / (threshold - 2);
  final out = <SeriesPoint>[points.first];
  var a = 0;
  for (var i = 0; i < threshold - 2; i++) {
    final start = ((i + 1) * every).floor() + 1;
    final end = math.min(((i + 2) * every).floor() + 1, n);
    final span = math.max(end - start, 1);
    var avgX = 0.0, avgY = 0.0;
    for (var j = start; j < end; j++) {
      avgX += x(j);
      avgY += y(j);
    }
    avgX /= span;
    avgY /= span;
    final rs = (i * every).floor() + 1;
    final re = math.min(((i + 1) * every).floor() + 1, n);
    var best = -1.0, bestIdx = rs;
    for (var j = rs; j < re; j++) {
      final area = ((x(a) - avgX) * (y(j) - y(a)) - (x(a) - x(j)) * (avgY - y(a))).abs() * 0.5;
      if (area > best) {
        best = area;
        bestIdx = j;
      }
    }
    out.add(points[bestIdx]);
    a = bestIdx;
  }
  out.add(points.last);
  return out;
}

/// Сырые точки -> бакеты [width] с min/max/avg/count (то же, что
/// `time_bucket` + агрегаты в SQL). Пустые бакеты НЕ создаются.
List<SeriesPoint> aggregate(List<SeriesPoint> raw, Duration width) {
  if (width <= Duration.zero) return List.of(raw);
  final w = width.inMilliseconds;
  final out = <SeriesPoint>[];
  int? key;
  var mn = 0.0, mx = 0.0, sum = 0.0;
  var n = 0;
  void flush() {
    if (key == null) return;
    out.add(SeriesPoint(
      ts: DateTime.fromMillisecondsSinceEpoch(key * w, isUtc: true),
      min: mn,
      max: mx,
      avg: sum / n,
      count: n,
    ));
  }

  for (final p in raw) {
    final k = p.ts.millisecondsSinceEpoch ~/ w;
    if (k != key) {
      flush();
      key = k;
      mn = p.min;
      mx = p.max;
      sum = 0;
      n = 0;
    }
    mn = math.min(mn, p.min);
    mx = math.max(mx, p.max);
    sum += p.avg * p.count;
    n += p.count;
  }
  flush();
  return out;
}

/// Разбиение ряда на сегменты по разрывам: линия не должна соединять точки
/// через пропуск данных. Разрыв — расстояние больше [factor] × [step].
List<List<SeriesPoint>> splitOnGaps(
  List<SeriesPoint> points,
  Duration step, {
  double factor = 3,
}) {
  if (points.isEmpty) return const [];
  final maxGapMs = step.inMilliseconds * factor;
  final out = <List<SeriesPoint>>[];
  var cur = <SeriesPoint>[points.first];
  for (var i = 1; i < points.length; i++) {
    final gap = points[i].ts.difference(points[i - 1].ts).inMilliseconds;
    if (maxGapMs > 0 && gap > maxGapMs) {
      out.add(cur);
      cur = <SeriesPoint>[];
    }
    cur.add(points[i]);
  }
  out.add(cur);
  return out;
}

double? percentile(List<double> sorted, double q) {
  if (sorted.isEmpty) return null;
  if (sorted.length == 1) return sorted.first;
  final pos = q * (sorted.length - 1);
  final lo = pos.floor();
  final hi = math.min(lo + 1, sorted.length - 1);
  return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo);
}

/// Статистика периода по точкам ряда. [intervalSec] — штатный интервал
/// телеметрии устройства: по нему считается, сколько измерений ожидалось.
SeriesStats computeStats(
  List<SeriesPoint> points, {
  required Duration range,
  required double intervalSec,
}) {
  final expected =
      intervalSec > 0 ? math.max((range.inMilliseconds / 1000 / intervalSec).floor(), 1) : 0;
  if (points.isEmpty) return SeriesStats(expected: expected, missingRatio: 1);
  var mn = double.infinity, mx = double.negativeInfinity, sum = 0.0;
  var count = 0;
  var aggregated = false;
  for (final p in points) {
    mn = math.min(mn, p.min);
    mx = math.max(mx, p.max);
    sum += p.avg * p.count;
    count += p.count;
    if (p.count > 1) aggregated = true;
  }
  final sorted = [for (final p in points) p.avg]..sort();
  return SeriesStats(
    min: mn,
    max: mx,
    avg: count == 0 ? null : sum / count,
    p95: percentile(sorted, 0.95),
    p95Approximate: aggregated,
    count: count,
    expected: expected,
    missingRatio: expected == 0 ? 0 : (1 - count / expected).clamp(0.0, 1.0),
  );
}

/// «Красивая» ось Y с гистерезисом.
///
/// Границы округляются до шага 1/2/5·10ⁿ, а при обновлении данных ось
/// расширяется сразу, но сужается только когда данные заняли меньше
/// [shrinkBelow] текущего диапазона. Иначе при каждом обновлении шкала
/// «дышит», и одинаковые значения оказываются на разной высоте.
class NiceAxis {
  NiceAxis({this.targetTicks = 4, this.shrinkBelow = 0.5});

  final int targetTicks;
  final double shrinkBelow;
  double? _min;
  double? _max;
  double _step = 1;

  double get min => _min ?? 0;
  double get max => _max ?? 1;
  double get step => _step;

  static double niceStep(double range, int ticks) {
    if (range <= 0 || !range.isFinite) return 1;
    final rough = range / ticks;
    final mag = math.pow(10, (math.log(rough) / math.ln10).floor()).toDouble();
    final norm = rough / mag;
    final nice = norm <= 1 ? 1 : (norm <= 2 ? 2 : (norm <= 5 ? 5 : 10));
    return nice * mag;
  }

  void reset() {
    _min = null;
    _max = null;
  }

  /// Обновить ось под данные [lo]..[hi]; вернуть (min, max).
  (double, double) fit(double lo, double hi) {
    if (!lo.isFinite || !hi.isFinite) return (min, max);
    if (hi - lo < 1e-9) {
      final pad = lo.abs() < 1e-9 ? 1.0 : lo.abs() * 0.05;
      lo -= pad;
      hi += pad;
    }
    final step = niceStep(hi - lo, targetTicks);
    final nMin = (lo / step).floor() * step;
    final nMax = (hi / step).ceil() * step;
    final curMin = _min, curMax = _max;
    if (curMin == null || curMax == null) {
      _min = nMin;
      _max = nMax;
      _step = step;
      return (nMin, nMax);
    }
    final outside = lo < curMin || hi > curMax;
    final tooLoose = (hi - lo) < (curMax - curMin) * shrinkBelow;
    if (outside || tooLoose) {
      _min = outside && !tooLoose ? math.min(nMin, curMin) : nMin;
      _max = outside && !tooLoose ? math.max(nMax, curMax) : nMax;
      _step = niceStep(_max! - _min!, targetTicks);
    }
    return (_min!, _max!);
  }
}

/// Аномалии ряда: EWMA z-score (детектор из Lab 2). Проверяется не только
/// среднее бакета, но и его min/max — иначе короткий пик внутри бакета
/// (который среднее сглаживает) останется незамеченным.
///
/// [minStdFraction] — нижняя граница σ как доля размаха ряда: на почти
/// постоянном сигнале σ стремится к нулю, и без границы аномалией стал бы
/// любой шум в последнем знаке (ложные срабатывания).
List<int> detectAnomalies(
  List<SeriesPoint> points, {
  double alpha = 0.1,
  double k = 4,
  int warmup = 20,
  double minStdFraction = 0.01,
}) {
  if (points.length <= warmup) return const [];
  var lo = double.infinity, hi = double.negativeInfinity;
  for (final p in points) {
    lo = math.min(lo, p.avg);
    hi = math.max(hi, p.avg);
  }
  final floor = math.max((hi - lo) * minStdFraction, 1e-6);
  final det = EwmaAnomalyDetector(alpha: alpha, k: k, warmup: warmup, minStd: floor);
  final out = <int>[];
  for (var i = 0; i < points.length; i++) {
    final p = points[i];
    final ready = det.count >= warmup;
    final sigma = math.max(det.std, floor);
    final spike = ready &&
        ((p.max - det.mean).abs() > k * sigma || (p.min - det.mean).abs() > k * sigma);
    final byAvg = det.update(p.avg) != null;
    if (byAvg || spike) out.add(i);
  }
  return out;
}

/// Индексы точек, вышедших за пороги (по min/max бакета, а не по среднему).
List<int> thresholdBreaches(List<SeriesPoint> points, {double? low, double? high}) => [
      for (var i = 0; i < points.length; i++)
        if ((high != null && points[i].max >= high) || (low != null && points[i].min <= low)) i,
    ];
