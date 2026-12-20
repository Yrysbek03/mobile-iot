import 'dart:math';

/// Экспоненциальный backoff с FULL jitter:
///   delay = random(0, min(max, base * 2^attempt))
/// Jitter разносит переподключения клиентов во времени — после рестарта
/// backend они не приходят все одновременно (нет «синхронной лавины»).
class Backoff {
  Backoff({
    this.base = const Duration(milliseconds: 500),
    this.max = const Duration(seconds: 30),
    Random? random,
  }) : _random = random ?? Random();

  final Duration base;
  final Duration max;
  final Random _random;
  int _attempt = 0;

  int get attempt => _attempt;

  /// Верхняя граница для попытки [attempt] (без jitter).
  Duration ceilingFor(int attempt) {
    final ms = base.inMilliseconds * pow(2, attempt.clamp(0, 20));
    return Duration(milliseconds: min(ms.toInt(), max.inMilliseconds));
  }

  Duration next() {
    final ceil = ceilingFor(_attempt);
    _attempt++;
    if (ceil.inMilliseconds <= 0) return Duration.zero;
    return Duration(milliseconds: _random.nextInt(ceil.inMilliseconds + 1));
  }

  void reset() => _attempt = 0;
}
