import 'dart:convert';
import 'dart:math' as math;

import 'package:dio/dio.dart';

import '../../../core/errors/app_failure.dart';
import '../../../core/network/api_error_mapper.dart';
import '../../../core/network/api_paths.dart';
import '../domain/series.dart';
import '../domain/series_math.dart';
import 'series_cache.dart';

/// Источник рядов «за сетью»: backend или мок.
abstract interface class SeriesRemote {
  Future<TelemetrySeries> fetch(SeriesQuery q);
}

/// GET /devices/{id}/telemetry/series — агрегация и прореживание на сервере.
class HistoryRemoteDataSource implements SeriesRemote {
  HistoryRemoteDataSource(this._dio,
      {ApiErrorMapper mapper = const ApiErrorMapper(), DateTime Function()? clock})
      : _mapper = mapper,
        _clock = clock ?? DateTime.now;

  final Dio _dio;
  final ApiErrorMapper _mapper;
  final DateTime Function() _clock;

  @override
  Future<TelemetrySeries> fetch(SeriesQuery q) async {
    try {
      // строкой, а не Map: нужен точный размер ответа в байтах (измерение 14b)
      final res = await _dio.get<String>(
        ApiPaths.telemetrySeries(q.deviceId),
        queryParameters: {
          'metric': q.metric,
          'from': q.from.toUtc().toIso8601String(),
          'to': q.to.toUtc().toIso8601String(),
          'bucket': q.bucket?.wire ?? 'auto',
          'max_points': q.maxPoints,
        },
        options: Options(responseType: ResponseType.plain),
      );
      final body = res.data ?? '{}';
      return SeriesCodec.fromJson(
        jsonDecode(body) as Map<String, dynamic>,
        fetchedAt: _clock().toUtc(),
        payloadBytes: utf8.encode(body).length,
      );
    } on DioException catch (e) {
      final data = _tryJson(e.response?.data);
      final detail = data is Map ? data['detail'] : null;
      if (e.response?.statusCode == 422 &&
          detail is Map &&
          detail['code'] == 'raw_range_too_large') {
        throw RawRangeTooLargeFailure(
            suggested: SeriesBucket.fromWire(detail['suggested_bucket']));
      }
      throw _mapper.map(e);
    } on FormatException catch (e) {
      throw UnknownFailure(debugMessage: 'series: $e');
    }
  }

  static Object? _tryJson(Object? v) {
    if (v is! String) return v;
    try {
      return jsonDecode(v);
    } on FormatException {
      return null;
    }
  }
}

/// Репозиторий истории с кешем (drift):
///  * ключ — device + metric + from + to + bucket;
///  * период уже завершён -> запись вечная (данные не изменятся);
///  * период «по сейчас» -> TTL [freshTtl] (60 с);
///  * сеть недоступна -> отдаём устаревший кеш с пометкой [SeriesOrigin.staleCache].
class CachedHistoryRepository implements TelemetryHistoryRepository {
  CachedHistoryRepository({
    required SeriesRemote remote,
    required SeriesCacheStore cache,
    this.freshTtl = const Duration(seconds: 60),
    this.retention = const Duration(days: 7),
    DateTime Function()? clock,
  })  : _remote = remote,
        _cache = cache,
        _clock = clock ?? DateTime.now;

  final SeriesRemote _remote;
  final SeriesCacheStore _cache;
  final Duration freshTtl;
  final Duration retention;
  final DateTime Function() _clock;
  bool _pruned = false;

  /// Сколько раз ходили в сеть / взяли из кеша (экран диагностики и тесты).
  int networkCalls = 0;
  int cacheHits = 0;

  bool _isFresh(CachedSeries e, DateTime now) =>
      e.complete || now.difference(e.fetchedAt) < freshTtl;

  @override
  Future<TelemetrySeries> getSeries(SeriesQuery q, {bool forceRefresh = false}) async {
    final now = _clock().toUtc();
    final key = q.cacheKey;
    final cached = await _safeRead(key);
    if (cached != null && !forceRefresh && _isFresh(cached, now)) {
      cacheHits++;
      return SeriesCodec.decode(cached, origin: SeriesOrigin.cache);
    }
    try {
      networkCalls++;
      final fresh = await _remote.fetch(q);
      // «завершён» — правая граница минимум на бакет раньше момента загрузки:
      // последний бакет больше не пополнится
      final complete = !q.to.toUtc().isAfter(now.subtract(fresh.step));
      await _safeWrite(CachedSeries(
        key: key,
        deviceId: q.deviceId,
        payload: SeriesCodec.encode(fresh),
        fetchedAt: fresh.fetchedAt,
        complete: complete,
      ));
      if (!_pruned) {
        _pruned = true;
        await _safePrune(now);
      }
      return fresh;
    } on NetworkFailure {
      if (cached == null) rethrow;
      return SeriesCodec.decode(cached, origin: SeriesOrigin.staleCache);
    } on ServerFailure {
      if (cached == null) rethrow;
      return SeriesCodec.decode(cached, origin: SeriesOrigin.staleCache);
    }
  }

  @override
  Future<void> invalidateDevice(String deviceId) => _cache.deleteDevice(deviceId);

  // Кеш — оптимизация: его поломка (битая БД, нет места) не должна ломать экран.
  Future<CachedSeries?> _safeRead(String key) async {
    try {
      return await _cache.read(key);
    } on Object {
      return null;
    }
  }

  Future<void> _safeWrite(CachedSeries e) async {
    try {
      await _cache.write(e);
    } on Object {
      // игнорируем
    }
  }

  Future<void> _safePrune(DateTime now) async {
    try {
      await _cache.prune(olderThan: now.subtract(retention));
    } on Object {
      // игнорируем
    }
  }
}

/// Мок сервера аналитики (USE_MOCK): синтетический сырой ряд с суточным
/// циклом, шумом, разрывом и пиком — и те же правила bucket/LTTB, что на
/// backend. [benchPoints] > 0 — отдать столько точек без прореживания
/// (замер рендеринга 14c).
class MockSeriesRemote implements SeriesRemote {
  MockSeriesRemote({
    this.intervalSec = 10,
    this.latency = const Duration(milliseconds: 350),
    this.benchPoints = 0,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final double intervalSec;
  final Duration latency;
  final int benchPoints;
  final DateTime Function() _clock;

  static (double base, double amp, double noise, String unit) _shape(String metric) =>
      switch (metric) {
        'humidity' => (55, 12, 0.5, '%'),
        'pressure' => (1013, 3, 0.2, 'hPa'),
        'co2' => (700, 250, 15, 'ppm'),
        'power' => (350, 250, 15, 'W'),
        'battery' => (80, 5, 0.05, '%'),
        'light' || 'illuminance' => (400, 380, 20, 'lx'),
        _ => (22, 4, 0.15, '°C'),
      };

  /// Детерминированное значение в момент [t] (без состояния — одинаково
  /// при любом бакете и повторном запросе).
  static double valueAt(String metric, DateTime t) {
    final (base, amp, noise, _) = _shape(metric);
    final secs = t.millisecondsSinceEpoch / 1000;
    final h = (secs * 12.9898).remainder(1) * 43758.5453;
    final n = (math.sin(h) * 43758.5453).remainder(1); // псевдошум -1..1
    return base + amp * math.sin(2 * math.pi * secs / 86400) + noise * n;
  }

  /// Разрыв: 02:10–03:40 UTC каждые третьи сутки (устройство было без сети).
  static bool inGap(DateTime t) =>
      (t.millisecondsSinceEpoch ~/ 86400000) % 3 == 0 &&
      t.hour * 60 + t.minute >= 130 &&
      t.hour * 60 + t.minute < 220;

  /// Авария: 30-секундный пик раз в сутки в 14:00 UTC (+60 % от базы).
  static bool inSpike(DateTime t) => t.hour == 14 && t.minute == 0 && t.second < 30;

  @override
  Future<TelemetrySeries> fetch(SeriesQuery q) async {
    await Future<void>.delayed(latency);
    final now = _clock().toUtc();
    final from = q.from.toUtc();
    final to = q.to.toUtc().isAfter(now) ? now : q.to.toUtc();
    final range = to.difference(from);
    final bucket = q.bucket ?? BucketPolicy.choose(range, maxPoints: q.maxPoints);
    if (bucket.isRaw && range > BucketPolicy.rawMaxRange && benchPoints == 0) {
      throw RawRangeTooLargeFailure(suggested: BucketPolicy.choose(range));
    }
    final (base, _, _, unit) = _shape(q.metric);

    // Для длинных периодов сырые точки берём реже — как если бы агрегат уже
    // был посчитан; иначе год по 10 с — это 3 млн точек на телефоне.
    final stepSec = benchPoints > 0
        ? math.max(range.inSeconds / benchPoints, 0.001)
        : (bucket.isRaw ? intervalSec : math.max(intervalSec, bucket.width.inSeconds / 6));
    final raw = <SeriesPoint>[];
    final startMs = (from.millisecondsSinceEpoch / (stepSec * 1000)).ceil() * stepSec * 1000;
    for (var ms = startMs; ms < to.millisecondsSinceEpoch; ms += stepSec * 1000) {
      final t = DateTime.fromMillisecondsSinceEpoch(ms.round(), isUtc: true);
      if (benchPoints == 0 && inGap(t)) continue;
      var v = valueAt(q.metric, t);
      if (inSpike(t)) v += base.abs() * 0.6;
      raw.add(SeriesPoint(ts: t, min: v, max: v, avg: v));
    }

    var points = bucket.isRaw || benchPoints > 0 ? raw : aggregate(raw, bucket.width);
    final rows = points.length;
    final stats = computeStats(points, range: range, intervalSec: stepSec.toDouble());
    if (benchPoints == 0 && points.length > q.maxPoints) points = lttb(points, q.maxPoints);
    final series = TelemetrySeries(
      deviceId: q.deviceId,
      metric: q.metric,
      unit: unit,
      from: from,
      to: to,
      bucket: benchPoints > 0 ? SeriesBucket.raw : bucket,
      source: bucket.isRaw ? 'mock raw' : 'mock ${bucket.wire}',
      points: points,
      stats: stats,
      fetchedAt: now,
      intervalSec: stepSec.toDouble(),
      rowsRead: rows,
      downsampled: points.length < rows,
    );
    return TelemetrySeries(
      deviceId: series.deviceId,
      metric: series.metric,
      unit: series.unit,
      from: series.from,
      to: series.to,
      bucket: series.bucket,
      source: series.source,
      points: series.points,
      stats: series.stats,
      fetchedAt: series.fetchedAt,
      intervalSec: series.intervalSec,
      rowsRead: series.rowsRead,
      downsampled: series.downsampled,
      payloadBytes: SeriesCodec.encode(series).length,
    );
  }
}
