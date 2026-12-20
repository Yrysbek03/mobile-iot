import 'dart:math' as math;

class AnomalyResult {
  const AnomalyResult({
    required this.value,
    required this.mean,
    required this.std,
    required this.zScore,
  });

  final double value;
  final double mean;
  final double std;
  final double zScore;
}

/// Детектор аномалий на экспоненциально взвешенных среднем и дисперсии.
///   mean_t = mean + alpha * (x - mean)
///   var_t  = (1 - alpha) * (var + alpha * (x - mean)^2)
/// Аномалия: |x - mean| > k * std после [warmup] точек.
/// Аномальные точки по умолчанию не «портят» статистику.
class EwmaAnomalyDetector {
  EwmaAnomalyDetector({
    this.alpha = 0.1,
    this.k = 4,
    this.warmup = 20,
    this.minStd = 1e-6,
    this.adaptOnAnomaly = false,
  }) : assert(alpha > 0 && alpha <= 1);

  final double alpha;
  final double k;
  final int warmup;
  final double minStd;
  final bool adaptOnAnomaly;

  double _mean = 0;
  double _var = 0;
  int _n = 0;

  double get mean => _mean;
  double get std => math.sqrt(_var);
  int get count => _n;

  /// Возвращает [AnomalyResult], если [x] — аномалия, иначе null.
  AnomalyResult? update(double x) {
    if (!x.isFinite) return null;
    if (_n == 0) {
      _mean = x;
      _var = 0;
      _n = 1;
      return null;
    }
    final diff = x - _mean;
    final s = math.max(std, minStd);
    final z = diff / s;
    final isAnomaly = _n >= warmup && z.abs() > k;
    if (!isAnomaly || adaptOnAnomaly) {
      final incr = alpha * diff;
      _mean += incr;
      _var = (1 - alpha) * (_var + diff * incr);
      _n++;
    }
    return isAnomaly
        ? AnomalyResult(value: x, mean: _mean, std: s, zScore: z)
        : null;
  }
}
