import 'package:clock/clock.dart';
import 'package:drift/drift.dart';

import '../../../core/db/app_database.dart';
import '../../../domain/entities/telemetry_point.dart';

/// Lab 12, п. 2: кеш телеметрии с жёстким лимитом.
///
/// ≤ [maxPerSeries] точек на (устройство, метрика) и ≤ [maxAge]. Очистка — сразу
/// после вставки пачки (только затронутые ряды) и полная — [prune] в фоне.
/// Размер файла ограничен: устройства × метрики × 2000, а не временем работы.
class TelemetryCacheStore {
  TelemetryCacheStore(this._db, {this.maxPerSeries = 2000, this.maxAge = const Duration(days: 7)});

  final AppDatabase _db;
  final int maxPerSeries;
  final Duration maxAge;

  $TelemetryCacheTable get _t => _db.telemetryCache;

  /// Вставка пачки. Повтор (device, metric, ts) игнорируется — дедупликация
  /// точек из буфера устройства, пришедших повторно или не по порядку.
  Future<int> insertBatch(Iterable<TelemetryPoint> points) async {
    final list = points.toList();
    if (list.isEmpty) return 0;
    final series = <(String, String)>{};
    await _db.batch((b) {
      for (final p in list) {
        series.add((p.deviceId, p.metric));
        b.insert(
          _t,
          CachedPoint(
            deviceId: p.deviceId,
            metric: p.metric,
            tsMs: p.ts.millisecondsSinceEpoch,
            value: p.value,
            unit: p.unit,
          ),
          mode: InsertMode.insertOrIgnore,
        );
      }
    });
    var removed = 0;
    for (final (d, m) in series) {
      removed += await _pruneSeries(d, m);
    }
    return removed;
  }

  Future<int> _pruneSeries(String deviceId, String metric) async {
    final cutoff = clock.now().toUtc().subtract(maxAge).millisecondsSinceEpoch;
    var n = await (_db.delete(_t)
          ..where((r) =>
              r.deviceId.equals(deviceId) &
              r.metric.equals(metric) &
              r.tsMs.isSmallerThanValue(cutoff)))
        .go();
    n += await _db.customUpdate(
      'DELETE FROM telemetry_cache WHERE device_id = ?1 AND metric = ?2 AND ts_ms < '
      '(SELECT ts_ms FROM telemetry_cache WHERE device_id = ?1 AND metric = ?2 '
      'ORDER BY ts_ms DESC LIMIT 1 OFFSET ?3)',
      variables: [Variable.withString(deviceId), Variable.withString(metric), Variable.withInt(maxPerSeries - 1)],
      updates: {_t},
      updateKind: UpdateKind.delete,
    );
    return n;
  }

  /// Полная очистка (фон/запуск): все ряды.
  Future<int> prune() async {
    final keys = await (_db.selectOnly(_t, distinct: true)..addColumns([_t.deviceId, _t.metric])).get();
    var n = 0;
    for (final k in keys) {
      n += await _pruneSeries(k.read(_t.deviceId)!, k.read(_t.metric)!);
    }
    return n;
  }

  /// Ряд из кеша, ПО ВРЕМЕНИ (не по порядку прихода).
  Future<List<TelemetryPoint>> series(String deviceId, String metric,
      {DateTime? from, DateTime? to, int limit = 2000}) async {
    final q = _db.select(_t)
      ..where((r) => r.deviceId.equals(deviceId) & r.metric.equals(metric))
      ..orderBy([(r) => OrderingTerm.asc(r.tsMs)])
      ..limit(limit);
    if (from != null) q.where((r) => r.tsMs.isBiggerOrEqualValue(from.millisecondsSinceEpoch));
    if (to != null) q.where((r) => r.tsMs.isSmallerOrEqualValue(to.millisecondsSinceEpoch));
    final rows = await q.get();
    return [
      for (final r in rows)
        TelemetryPoint(
          deviceId: r.deviceId,
          metric: r.metric,
          value: r.value,
          unit: r.unit,
          ts: DateTime.fromMillisecondsSinceEpoch(r.tsMs, isUtc: true),
        ),
    ];
  }

  Future<int> count({String? deviceId, String? metric}) async {
    final c = _t.tsMs.count();
    final q = _db.selectOnly(_t)..addColumns([c]);
    if (deviceId != null) q.where(_t.deviceId.equals(deviceId));
    if (metric != null) q.where(_t.metric.equals(metric));
    return (await q.getSingle()).read(c) ?? 0;
  }
}
