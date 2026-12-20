import 'dart:convert';

import '../domain/series.dart';

/// Запись кеша: сериализованный ряд + когда получен + завершён ли период.
class CachedSeries {
  const CachedSeries({
    required this.key,
    required this.deviceId,
    required this.payload,
    required this.fetchedAt,
    required this.complete,
  });

  final String key;
  final String deviceId;

  /// JSON ряда (см. [SeriesCodec]).
  final String payload;
  final DateTime fetchedAt;

  /// Период закончился до момента загрузки: данные уже не изменятся,
  /// TTL для такой записи бесконечный.
  final bool complete;
}

/// Хранилище кеша рядов. Реализации: drift/SQLite (приложение) и память (тесты).
abstract interface class SeriesCacheStore {
  Future<CachedSeries?> read(String key);
  Future<void> write(CachedSeries entry);
  Future<void> deleteDevice(String deviceId);

  /// Удалить незавершённые записи старше [olderThan] и всё сверх [keep] самых
  /// свежих — кеш не должен расти бесконечно.
  Future<int> prune({required DateTime olderThan, int keep = 200});
}

class MemorySeriesCacheStore implements SeriesCacheStore {
  final Map<String, CachedSeries> _m = {};

  int get length => _m.length;

  @override
  Future<CachedSeries?> read(String key) async => _m[key];

  @override
  Future<void> write(CachedSeries entry) async => _m[entry.key] = entry;

  @override
  Future<void> deleteDevice(String deviceId) async =>
      _m.removeWhere((_, e) => e.deviceId == deviceId);

  @override
  Future<int> prune({required DateTime olderThan, int keep = 200}) async {
    final before = _m.length;
    _m.removeWhere((_, e) => !e.complete && e.fetchedAt.isBefore(olderThan));
    if (_m.length > keep) {
      final byAge = _m.values.toList()..sort((a, b) => b.fetchedAt.compareTo(a.fetchedAt));
      for (final e in byAge.skip(keep)) {
        _m.remove(e.key);
      }
    }
    return before - _m.length;
  }
}

/// Ряд <-> JSON. Формат точек тот же, что у сервера: компактные массивы.
class SeriesCodec {
  const SeriesCodec._();

  static double? _d(Object? v) => v is num ? v.toDouble() : null;

  /// Разбор ответа `GET /devices/{id}/telemetry/series` (и записи кеша).
  static TelemetrySeries fromJson(
    Map<String, dynamic> j, {
    required DateTime fetchedAt,
    int? payloadBytes,
    SeriesOrigin origin = SeriesOrigin.network,
  }) {
    final points = <SeriesPoint>[];
    for (final row in (j['points'] as List? ?? const [])) {
      if (row is! List || row.length < 4) continue;
      final ts = row[0], mn = _d(row[1]), mx = _d(row[2]), av = _d(row[3]);
      if (ts is! num || mn == null || mx == null || av == null) continue;
      if (!mn.isFinite || !mx.isFinite || !av.isFinite) continue;
      points.add(SeriesPoint(
        ts: DateTime.fromMillisecondsSinceEpoch(ts.toInt(), isUtc: true),
        min: mn,
        max: mx,
        avg: av,
        count: row.length > 4 && row[4] is num ? (row[4] as num).toInt() : 1,
      ));
    }
    final st = j['stats'] is Map ? Map<String, dynamic>.from(j['stats'] as Map) : const {};
    return TelemetrySeries(
      deviceId: '${j['device_id'] ?? ''}',
      metric: '${j['metric'] ?? ''}',
      unit: '${j['unit'] ?? ''}',
      // время сервера — всегда UTC; локальным оно становится только при показе
      from: DateTime.parse('${j['from']}').toUtc(),
      to: DateTime.parse('${j['to']}').toUtc(),
      bucket: SeriesBucket.fromWire(j['bucket']),
      source: '${j['source'] ?? ''}',
      points: points,
      stats: SeriesStats(
        min: _d(st['min']),
        max: _d(st['max']),
        avg: _d(st['avg']),
        p95: _d(st['p95']),
        p95Approximate: st['p95_basis'] != null && st['p95_basis'] != 'raw',
        count: (st['count'] as num?)?.toInt() ?? 0,
        expected: (st['expected'] as num?)?.toInt() ?? 0,
        missingRatio: _d(st['missing_ratio']) ?? 0,
      ),
      fetchedAt: fetchedAt,
      intervalSec: _d(j['interval_sec']) ?? 10,
      rowsRead: (j['rows_read'] as num?)?.toInt() ?? points.length,
      downsampled: j['downsampled'] == true,
      origin: origin,
      payloadBytes: payloadBytes,
      serverDbMs: _d(j['db_ms']),
    );
  }

  static Map<String, dynamic> toJson(TelemetrySeries s) => {
        'device_id': s.deviceId,
        'metric': s.metric,
        'unit': s.unit,
        'from': s.from.toUtc().toIso8601String(),
        'to': s.to.toUtc().toIso8601String(),
        'bucket': s.bucket.wire,
        'source': s.source,
        'interval_sec': s.intervalSec,
        'rows_read': s.rowsRead,
        'downsampled': s.downsampled,
        'db_ms': s.serverDbMs,
        'points': [
          for (final p in s.points)
            [p.ts.millisecondsSinceEpoch, p.min, p.max, p.avg, p.count],
        ],
        'stats': {
          'min': s.stats.min,
          'max': s.stats.max,
          'avg': s.stats.avg,
          'p95': s.stats.p95,
          'p95_basis': s.stats.p95Approximate ? 'bucket_avg' : 'raw',
          'count': s.stats.count,
          'expected': s.stats.expected,
          'missing_ratio': s.stats.missingRatio,
        },
      };

  static String encode(TelemetrySeries s) => jsonEncode(toJson(s));

  static TelemetrySeries decode(CachedSeries e, {required SeriesOrigin origin}) => fromJson(
        jsonDecode(e.payload) as Map<String, dynamic>,
        fetchedAt: e.fetchedAt,
        payloadBytes: e.payload.length,
        origin: origin,
      );
}
