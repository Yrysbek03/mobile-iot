import 'dart:async';
import 'dart:collection';

class WindowStats {
  const WindowStats({
    required this.min,
    required this.max,
    required this.avg,
    required this.count,
  });

  final double min;
  final double max;
  final double avg;
  final int count;

  @override
  String toString() =>
      'min=${min.toStringAsFixed(2)} max=${max.toStringAsFixed(2)} '
      'avg=${avg.toStringAsFixed(2)} n=$count';
}

/// Скользящее окно N последних значений. Сумма ведётся инкрементально,
/// min/max пересчитываются за O(N) (N небольшое).
class MovingWindow {
  MovingWindow(this.size) : assert(size > 0);

  final int size;
  final ListQueue<double> _values = ListQueue<double>();
  double _sum = 0;

  int get length => _values.length;

  WindowStats add(double v) {
    _values.addLast(v);
    _sum += v;
    if (_values.length > size) {
      _sum -= _values.removeFirst();
    }
    return stats;
  }

  WindowStats get stats {
    if (_values.isEmpty) {
      return const WindowStats(min: double.nan, max: double.nan, avg: double.nan, count: 0);
    }
    var mn = double.infinity;
    var mx = double.negativeInfinity;
    for (final v in _values) {
      if (v < mn) mn = v;
      if (v > mx) mx = v;
    }
    return WindowStats(
      min: mn,
      max: mx,
      avg: _sum / _values.length,
      count: _values.length,
    );
  }
}

StreamTransformer<double, WindowStats> movingWindow(int n) {
  return StreamTransformer<double, WindowStats>.fromBind((source) {
    final w = MovingWindow(n);
    return source.map(w.add);
  });
}
