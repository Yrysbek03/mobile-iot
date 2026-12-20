import 'dart:collection';
import 'dart:math' as math;

/// Скользящая выборка задержек (мс) для p50/p95 и гистограммы.
class LatencyRecorder {
  LatencyRecorder({this.capacity = 500});

  final int capacity;
  final ListQueue<int> _samples = ListQueue<int>();

  int get count => _samples.length;
  List<int> get samples => List.unmodifiable(_samples);

  void add(Duration d) {
    if (d.isNegative) return; // рассинхрон часов — не учитываем
    _samples.addLast(d.inMilliseconds);
    if (_samples.length > capacity) _samples.removeFirst();
  }

  void clear() => _samples.clear();

  int? percentile(double p) {
    if (_samples.isEmpty) return null;
    final sorted = _samples.toList()..sort();
    final idx = ((p / 100) * (sorted.length - 1)).round();
    return sorted[idx.clamp(0, sorted.length - 1)];
  }

  int? get p50 => percentile(50);
  int? get p95 => percentile(95);

  /// Гистограмма: [bucketMs]-корзины, последняя — «и больше».
  List<int> histogram({int bucketMs = 50, int buckets = 10}) {
    final h = List<int>.filled(buckets, 0);
    for (final s in _samples) {
      h[math.min(s ~/ bucketMs, buckets - 1)]++;
    }
    return h;
  }
}
