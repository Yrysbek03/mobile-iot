import 'dart:async';

/// Маркер разрыва: данных по ряду [seriesKey] не было с [from] по [to].
class Gap {
  const Gap({required this.seriesKey, required this.from, required this.to});

  final String seriesKey;
  final DateTime from;
  final DateTime to;

  Duration get duration => to.difference(from);

  @override
  String toString() =>
      'Gap($seriesKey ${from.toIso8601String()} -> ${to.toIso8601String()}, '
      '${duration.inMinutes} min)';
}

sealed class GapOr<T> {
  const GapOr();
}

final class DataItem<T> extends GapOr<T> {
  const DataItem(this.value);
  final T value;
}

final class GapItem<T> extends GapOr<T> {
  const GapItem(this.gap);
  final Gap gap;
}

/// Детектор разрывов по ВРЕМЕНИ СОБЫТИЯ (а не по времени прихода).
/// Разрыв = между соседними точками одного ряда прошло больше
/// [factor] × [expectedInterval]. Точки «из прошлого» (out-of-order)
/// разрыв не создают и не сдвигают отметку последнего времени.
///
/// «Данных не было» -> Gap. «Значение не менялось» -> точки есть,
/// просто с одинаковым value — Gap НЕ создаётся.
class GapDetector {
  GapDetector({required this.expectedInterval, this.factor = 3});

  final Duration expectedInterval;
  final double factor;
  final Map<String, DateTime> _last = {};

  Duration get threshold => expectedInterval * factor;

  Gap? observe(String seriesKey, DateTime ts) {
    final prev = _last[seriesKey];
    if (prev != null && !ts.isAfter(prev)) return null;
    _last[seriesKey] = ts;
    if (prev == null) return null;
    if (ts.difference(prev) > threshold) {
      return Gap(seriesKey: seriesKey, from: prev, to: ts);
    }
    return null;
  }
}

StreamTransformer<T, GapOr<T>> gapDetector<T>({
  required DateTime Function(T) tsOf,
  required String Function(T) seriesOf,
  required Duration expectedInterval,
  double factor = 3,
}) {
  return StreamTransformer<T, GapOr<T>>.fromBind((source) {
    final d = GapDetector(expectedInterval: expectedInterval, factor: factor);
    return source.expand((v) {
      final gap = d.observe(seriesOf(v), tsOf(v));
      return <GapOr<T>>[
        if (gap != null) GapItem<T>(gap),
        DataItem<T>(v),
      ];
    });
  });
}
