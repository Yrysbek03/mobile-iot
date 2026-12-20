/// Бакет агрегации. Совпадает с backend (`app/analytics.py`).
enum SeriesBucket {
  raw('raw', Duration.zero, 'Сырые данные'),
  m1('1m', Duration(minutes: 1), '1 минута'),
  m15('15m', Duration(minutes: 15), '15 минут'),
  h1('1h', Duration(hours: 1), '1 час'),
  d1('1d', Duration(days: 1), '1 день');

  const SeriesBucket(this.wire, this.width, this.label);
  final String wire;
  final Duration width;
  final String label;

  bool get isRaw => this == raw;

  static SeriesBucket fromWire(Object? v) =>
      values.firstWhere((b) => b.wire == '$v', orElse: () => raw);
}

/// Один бакет ряда. Для сырых данных min == max == avg, count == 1.
class SeriesPoint {
  const SeriesPoint({
    required this.ts,
    required this.min,
    required this.max,
    required this.avg,
    this.count = 1,
  });

  /// Начало бакета, всегда UTC.
  final DateTime ts;
  final double min;
  final double max;
  final double avg;
  final int count;

  @override
  bool operator ==(Object other) =>
      other is SeriesPoint &&
      other.ts == ts &&
      other.min == min &&
      other.max == max &&
      other.avg == avg &&
      other.count == count;

  @override
  int get hashCode => Object.hash(ts, min, max, avg, count);

  @override
  String toString() => 'SeriesPoint($ts, $min..$max, avg $avg, n=$count)';
}

class SeriesStats {
  const SeriesStats({
    this.min,
    this.max,
    this.avg,
    this.p95,
    this.p95Approximate = false,
    this.count = 0,
    this.expected = 0,
    this.missingRatio = 0,
  });

  final double? min;
  final double? max;
  final double? avg;
  final double? p95;

  /// true — p95 посчитан по средним бакетов (длинный период), а не по сырым.
  final bool p95Approximate;
  final int count;
  final int expected;

  /// Доля пропусков: 1 - actual / expected, 0..1.
  final double missingRatio;

  static const empty = SeriesStats(missingRatio: 1);
}

class SeriesQuery {
  const SeriesQuery({
    required this.deviceId,
    required this.metric,
    required this.from,
    required this.to,
    this.bucket,
    this.maxPoints = 800,
  });

  final String deviceId;
  final String metric;
  final DateTime from;
  final DateTime to;

  /// null — `bucket=auto`, выбирает сервер.
  final SeriesBucket? bucket;
  final int maxPoints;

  Duration get range => to.difference(from);

  /// Ключ кеша: устройство + метрика + границы + бакет (+ лимит точек).
  String get cacheKey => [
        deviceId,
        metric,
        from.toUtc().millisecondsSinceEpoch,
        to.toUtc().millisecondsSinceEpoch,
        bucket?.wire ?? 'auto',
        maxPoints,
      ].join('|');
}

/// Откуда взят показанный ряд — для индикатора на экране.
enum SeriesOrigin {
  /// Только что с сервера.
  network,

  /// Из кеша, ещё свежий (TTL не истёк или период завершён).
  cache,

  /// Сеть недоступна — показан устаревший кеш.
  staleCache,
}

class TelemetrySeries {
  const TelemetrySeries({
    required this.deviceId,
    required this.metric,
    required this.unit,
    required this.from,
    required this.to,
    required this.bucket,
    required this.source,
    required this.points,
    required this.stats,
    required this.fetchedAt,
    this.intervalSec = 10,
    this.rowsRead = 0,
    this.downsampled = false,
    this.origin = SeriesOrigin.network,
    this.payloadBytes,
    this.serverDbMs,
  });

  final String deviceId;
  final String metric;
  final String unit;
  final DateTime from;
  final DateTime to;

  /// Фактический бакет, выбранный сервером.
  final SeriesBucket bucket;

  /// Таблица/агрегат, из которого читал сервер.
  final String source;
  final List<SeriesPoint> points;
  final SeriesStats stats;

  /// Когда ряд получен с сервера (а не когда прочитан из кеша).
  final DateTime fetchedAt;
  final double intervalSec;
  final int rowsRead;
  final bool downsampled;
  final SeriesOrigin origin;

  /// Размер JSON-ответа — для измерения 14b.
  final int? payloadBytes;
  final double? serverDbMs;

  /// Шаг ряда: ширина бакета, для сырых данных — интервал телеметрии.
  Duration get step => bucket.isRaw
      ? Duration(milliseconds: (intervalSec * 1000).round())
      : bucket.width;

  TelemetrySeries withOrigin(SeriesOrigin o) => TelemetrySeries(
        deviceId: deviceId,
        metric: metric,
        unit: unit,
        from: from,
        to: to,
        bucket: bucket,
        source: source,
        points: points,
        stats: stats,
        fetchedAt: fetchedAt,
        intervalSec: intervalSec,
        rowsRead: rowsRead,
        downsampled: downsampled,
        origin: o,
        payloadBytes: payloadBytes,
        serverDbMs: serverDbMs,
      );
}

/// Сервер отказал отдавать сырые данные за длинный период (HTTP 422).
class RawRangeTooLargeFailure implements Exception {
  const RawRangeTooLargeFailure({this.suggested});
  final SeriesBucket? suggested;
}

abstract interface class TelemetryHistoryRepository {
  /// [forceRefresh] — игнорировать свежий кеш (pull-to-refresh).
  Future<TelemetrySeries> getSeries(SeriesQuery query, {bool forceRefresh = false});

  /// Сбросить кеш устройства (например, после удаления устройства).
  Future<void> invalidateDevice(String deviceId);
}
