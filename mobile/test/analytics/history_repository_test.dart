import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/errors/app_failure.dart';
import 'package:mobile/features/analytics/data/drift_series_cache.dart';
import 'package:mobile/features/analytics/data/history_repository_impl.dart';
import 'package:mobile/features/analytics/data/series_cache.dart';
import 'package:mobile/features/analytics/domain/series.dart';
import 'package:mobile/features/analytics/presentation/analytics_controller.dart';

import '../helpers.dart';

/// Ответ backend в том виде, как его отдаёт GET /telemetry/series.
Map<String, Object?> serverJson({String bucket = '15m', int points = 3}) => {
      'device_id': 'dev-000',
      'metric': 'temperature',
      'unit': 'C',
      'from': '2026-11-09T12:00:00+00:00',
      'to': '2026-11-10T12:00:00+00:00',
      'requested_bucket': 'auto',
      'bucket': bucket,
      'bucket_sec': 900,
      'source': 'telemetry_15m',
      'interval_sec': 10.0,
      'max_points': 800,
      'rows_read': points,
      'downsampled': false,
      'db_ms': 3.21,
      'columns': ['ts_ms', 'min', 'max', 'avg', 'n'],
      'points': [
        for (var i = 0; i < points; i++)
          [DateTime.utc(2026, 11, 9, 12).millisecondsSinceEpoch + i * 900000, 21.0, 23.5, 22.1 + i, 90],
      ],
      'stats': {
        'min': 21.0, 'max': 23.5, 'avg': 22.4, 'p95': 23.1, 'p95_basis': 'raw',
        'count': 270, 'expected': 8640, 'missing_ratio': 0.9688,
      },
      'plan': null,
    };

class FakeRemote implements SeriesRemote {
  FakeRemote(this.clock);
  final DateTime Function() clock;
  int calls = 0;
  Object? fail;

  @override
  Future<TelemetrySeries> fetch(SeriesQuery q) async {
    calls++;
    if (fail != null) throw fail!;
    return SeriesCodec.fromJson(
      {...serverJson(), 'from': q.from.toIso8601String(), 'to': q.to.toIso8601String()},
      fetchedAt: clock().toUtc(),
    );
  }
}

void main() {
  var now = DateTime.utc(2026, 11, 10, 12, 0, 20);
  DateTime clock() => now;
  setUp(() => now = DateTime.utc(2026, 11, 10, 12, 0, 20));

  SeriesQuery liveQuery() => buildQuery(
        deviceId: 'dev-000',
        metric: 'temperature',
        period: AnalyticsPeriod.h24,
        now: now,
      );

  group('разбор ответа сервера', () {
    test('компактные точки [ts_ms,min,max,avg,n] и статистика', () {
      final s = SeriesCodec.fromJson(
        jsonDecode(jsonEncode(serverJson())) as Map<String, dynamic>,
        fetchedAt: now,
        payloadBytes: 512,
      );
      expect(s.bucket, SeriesBucket.m15);
      expect(s.source, 'telemetry_15m');
      expect(s.points.length, 3);
      expect(s.points.first.ts, DateTime.utc(2026, 11, 9, 12));
      expect(s.points.first.ts.isUtc, isTrue); // UTC, не локальное время
      expect(s.points.first.min, 21.0);
      expect(s.points.first.max, 23.5);
      expect(s.points.first.count, 90);
      expect(s.stats.p95, 23.1);
      expect(s.stats.p95Approximate, isFalse);
      expect(s.stats.missingRatio, 0.9688);
      expect(s.step, const Duration(minutes: 15));
      expect(s.payloadBytes, 512);
    });

    test('битые строки точек пропускаются, а не роняют экран', () {
      final j = serverJson()
        ..['points'] = [
          [1, 2.0], // короткая
          ['x', 1.0, 2.0, 1.5, 1], // время не число
          [1794225600000, 21.0, 22.0, null, 6], // null вместо среднего
          [1794225600000, 21.0, 22.0, 21.5, 6],
        ];
      final s = SeriesCodec.fromJson(jsonDecode(jsonEncode(j)) as Map<String, dynamic>,
          fetchedAt: now);
      expect(s.points.length, 1);
    });

    test('кодек кеша: encode -> decode без потерь', () {
      final s = SeriesCodec.fromJson(jsonDecode(jsonEncode(serverJson())) as Map<String, dynamic>,
          fetchedAt: now);
      final back = SeriesCodec.decode(
        CachedSeries(
            key: 'k', deviceId: 'dev-000', payload: SeriesCodec.encode(s), fetchedAt: now, complete: false),
        origin: SeriesOrigin.cache,
      );
      expect(back.points, s.points);
      expect(back.stats.p95, s.stats.p95);
      expect(back.bucket, s.bucket);
      expect(back.origin, SeriesOrigin.cache);
      expect(back.fetchedAt, now);
    });
  });

  group('HTTP', () {
    Dio dio(FakeAdapter a) => Dio(BaseOptions(baseUrl: 'http://x/api/v1'))..httpClientAdapter = a;

    test('запрос: bucket=auto, max_points, время в UTC ISO-8601', () async {
      final adapter = FakeAdapter((_) async => jsonBody(200, serverJson()));
      final remote = HistoryRemoteDataSource(dio(adapter), clock: clock);
      final s = await remote.fetch(liveQuery());
      final q = adapter.requests.single.queryParameters;
      expect(adapter.requests.single.path, '/devices/dev-000/telemetry/series');
      expect(q['bucket'], 'auto');
      expect(q['max_points'], 800);
      expect(q['from'], endsWith('Z'));
      expect(s.payloadBytes, greaterThan(100)); // размер ответа для измерения 14b
    });

    test('422 raw_range_too_large -> RawRangeTooLargeFailure с подсказкой бакета', () async {
      final adapter = FakeAdapter((_) async => jsonBody(422, {
            'detail': {
              'code': 'raw_range_too_large',
              'message': '…',
              'max_range_sec': 21600,
              'suggested_bucket': '15m',
            },
          }));
      final remote = HistoryRemoteDataSource(dio(adapter));
      await expectLater(
        remote.fetch(SeriesQuery(
          deviceId: 'dev-000',
          metric: 'temperature',
          from: now.subtract(const Duration(days: 2)),
          to: now,
          bucket: SeriesBucket.raw,
        )),
        throwsA(isA<RawRangeTooLargeFailure>()
            .having((e) => e.suggested, 'suggested', SeriesBucket.m15)),
      );
    });

    test('404 чужого устройства -> NotFoundFailure', () async {
      final adapter = FakeAdapter((_) async => jsonBody(404, {'detail': 'Device not found'}));
      await expectLater(HistoryRemoteDataSource(dio(adapter)).fetch(liveQuery()),
          throwsA(isA<NotFoundFailure>()));
    });
  });

  group('кеш', () {
    test('ключ стабилен в пределах шага выравнивания и меняется после него', () {
      final a = liveQuery();
      now = now.add(const Duration(minutes: 3)); // 24 ч -> бакет 15m -> шаг 15 мин
      expect(liveQuery().cacheKey, a.cacheKey);
      now = now.add(const Duration(minutes: 15));
      expect(liveQuery().cacheKey, isNot(a.cacheKey));
      // другой период/метрика/бакет — другой ключ
      expect(
        buildQuery(deviceId: 'dev-000', metric: 'humidity', period: AnalyticsPeriod.h24, now: now)
            .cacheKey,
        isNot(liveQuery().cacheKey),
      );
    });

    test('свежий период: повтор в пределах TTL 60 с — из кеша, после — снова сеть', () async {
      final remote = FakeRemote(clock);
      final repo = CachedHistoryRepository(
          remote: remote, cache: MemorySeriesCacheStore(), clock: clock);
      final q = liveQuery();

      expect((await repo.getSeries(q)).origin, SeriesOrigin.network);
      now = now.add(const Duration(seconds: 30));
      final cached = await repo.getSeries(q);
      expect(cached.origin, SeriesOrigin.cache);
      expect(cached.fetchedAt, DateTime.utc(2026, 11, 10, 12, 0, 20)); // «обновлено 30 с назад»
      expect(remote.calls, 1);

      now = now.add(const Duration(seconds: 31)); // TTL истёк
      expect((await repo.getSeries(q)).origin, SeriesOrigin.network);
      expect(remote.calls, 2);
    });

    test('завершённый период кешируется бессрочно', () async {
      final remote = FakeRemote(clock);
      final repo = CachedHistoryRepository(
          remote: remote, cache: MemorySeriesCacheStore(), clock: clock);
      final q = SeriesQuery(
        deviceId: 'dev-000',
        metric: 'temperature',
        from: DateTime.utc(2026, 11, 1),
        to: DateTime.utc(2026, 11, 2), // вчерашние сутки уже не изменятся
      );
      await repo.getSeries(q);
      now = now.add(const Duration(days: 3));
      expect((await repo.getSeries(q)).origin, SeriesOrigin.cache);
      expect(remote.calls, 1);
    });

    test('pull-to-refresh идёт в сеть мимо свежего кеша', () async {
      final remote = FakeRemote(clock);
      final repo = CachedHistoryRepository(
          remote: remote, cache: MemorySeriesCacheStore(), clock: clock);
      final q = liveQuery();
      await repo.getSeries(q);
      await repo.getSeries(q, forceRefresh: true);
      expect(remote.calls, 2);
    });

    test('сеть пропала: показываем устаревший кеш с пометкой, без кеша — ошибка', () async {
      final remote = FakeRemote(clock);
      final repo = CachedHistoryRepository(
          remote: remote, cache: MemorySeriesCacheStore(), clock: clock);
      final q = liveQuery();
      await repo.getSeries(q);

      remote.fail = const NetworkFailure(debugMessage: 'offline');
      now = now.add(const Duration(minutes: 3));
      final stale = await repo.getSeries(q);
      expect(stale.origin, SeriesOrigin.staleCache);
      expect(now.difference(stale.fetchedAt), const Duration(minutes: 3));

      final other = SeriesQuery(
          deviceId: 'dev-001', metric: 'temperature', from: q.from, to: q.to);
      await expectLater(repo.getSeries(other), throwsA(isA<NetworkFailure>()));
    });

    test('удаление устройства сбрасывает его записи; prune чистит старые незавершённые', () async {
      final store = MemorySeriesCacheStore();
      final repo = CachedHistoryRepository(remote: FakeRemote(clock), cache: store, clock: clock);
      await repo.getSeries(liveQuery());
      expect(store.length, 1);
      await repo.invalidateDevice('dev-000');
      expect(store.length, 0);

      await store.write(CachedSeries(
          key: 'old', deviceId: 'd', payload: '{}', fetchedAt: now.subtract(const Duration(days: 9)), complete: false));
      await store.write(CachedSeries(
          key: 'done', deviceId: 'd', payload: '{}', fetchedAt: now.subtract(const Duration(days: 9)), complete: true));
      expect(await store.prune(olderThan: now.subtract(const Duration(days: 7))), 1);
      expect(await store.read('done'), isNotNull);
    });

    test('сломанный кеш не ломает загрузку', () async {
      final remote = FakeRemote(clock);
      final repo = CachedHistoryRepository(remote: remote, cache: _BrokenStore(), clock: clock);
      expect((await repo.getSeries(liveQuery())).points, isNotEmpty);
    });
  });

  group('drift (SQLite) как хранилище кеша', () {
    late AnalyticsDatabase db;
    late DriftSeriesCacheStore store;
    setUp(() {
      db = AnalyticsDatabase.memory();
      store = DriftSeriesCacheStore(db);
    });
    tearDown(() => db.close());

    CachedSeries entry(String key, {String device = 'dev-000', int ageMin = 0, bool complete = false}) =>
        CachedSeries(
          key: key,
          deviceId: device,
          payload: '{"k":"$key"}',
          fetchedAt: now.subtract(Duration(minutes: ageMin)),
          complete: complete,
        );

    test('write/read, перезапись по ключу, удаление по устройству', () async {
      expect(await store.read('a'), isNull);
      await store.write(entry('a'));
      await store.write(entry('b', device: 'dev-001'));
      final a = (await store.read('a'))!;
      expect(a.payload, '{"k":"a"}');
      expect(a.fetchedAt, now);
      expect(a.complete, isFalse);

      await store.write(CachedSeries(
          key: 'a', deviceId: 'dev-000', payload: 'new', fetchedAt: now, complete: true));
      expect((await store.read('a'))!.payload, 'new');
      expect((await store.read('a'))!.complete, isTrue);

      await store.deleteDevice('dev-000');
      expect(await store.read('a'), isNull);
      expect(await store.read('b'), isNotNull);
    });

    test('prune: старые незавершённые и всё сверх лимита', () async {
      await store.write(entry('stale', ageMin: 60 * 24 * 10));
      await store.write(entry('archive', ageMin: 60 * 24 * 10, complete: true));
      for (var i = 0; i < 5; i++) {
        await store.write(entry('f$i', ageMin: i));
      }
      final removed = await store.prune(olderThan: now.subtract(const Duration(days: 7)), keep: 3);
      expect(removed, 4); // stale + (archive, f4, f3) сверх трёх самых свежих
      expect(await store.read('f0'), isNotNull);
      expect(await store.read('f2'), isNotNull);
      expect(await store.read('f3'), isNull);
      expect(await store.read('stale'), isNull);
    });

    test('репозиторий поверх drift: второй запрос не идёт в сеть', () async {
      final remote = FakeRemote(clock);
      final repo = CachedHistoryRepository(remote: remote, cache: store, clock: clock);
      final q = liveQuery();
      final first = await repo.getSeries(q);
      final second = await repo.getSeries(q);
      expect(remote.calls, 1);
      expect(second.origin, SeriesOrigin.cache);
      expect(second.points, first.points);
    });
  });

  group('мок сервера (USE_MOCK) следует тем же правилам', () {
    test('24 ч -> 15m, не более 800 точек, есть полоса min–max', () async {
      final remote = MockSeriesRemote(latency: Duration.zero, clock: clock);
      final s = await remote.fetch(liveQuery());
      expect(s.bucket, SeriesBucket.m15);
      expect(s.points.length, lessThanOrEqualTo(800));
      expect(s.points.any((p) => p.max > p.min), isTrue);
    });

    test('год -> 1d; raw за 2 суток -> отказ, как у сервера', () async {
      final remote = MockSeriesRemote(latency: Duration.zero, clock: clock);
      final year = await remote.fetch(
          buildQuery(deviceId: 'd', metric: 'temperature', period: AnalyticsPeriod.y1, now: now));
      expect(year.bucket, SeriesBucket.d1);
      expect(year.points.length, lessThanOrEqualTo(800));
      await expectLater(
        remote.fetch(SeriesQuery(
          deviceId: 'd',
          metric: 'temperature',
          from: now.subtract(const Duration(days: 2)),
          to: now,
          bucket: SeriesBucket.raw,
        )),
        throwsA(isA<RawRangeTooLargeFailure>()),
      );
    });

    test('в данных есть разрыв — он остаётся разрывом после агрегации', () async {
      final remote = MockSeriesRemote(latency: Duration.zero, clock: clock);
      // 2026-11-09 — сутки с разрывом 02:10–03:40 UTC? проверяем по самому правилу мока
      final day = DateTime.utc(2026, 11, 1);
      DateTime? gapDay;
      for (var i = 0; i < 6; i++) {
        final d = day.add(Duration(days: i));
        if (MockSeriesRemote.inGap(d.add(const Duration(hours: 3)))) gapDay = d;
      }
      expect(gapDay, isNotNull);
      final s = await remote.fetch(SeriesQuery(
        deviceId: 'd',
        metric: 'temperature',
        from: gapDay!,
        to: gapDay.add(const Duration(hours: 6)),
        bucket: SeriesBucket.m1,
      ));
      final inside = s.points.where((p) =>
          p.ts.isAfter(gapDay!.add(const Duration(hours: 2, minutes: 15))) &&
          p.ts.isBefore(gapDay.add(const Duration(hours: 3, minutes: 35))));
      expect(inside, isEmpty); // пустые бакеты не выдумываются
      expect(s.stats.missingRatio, greaterThan(0.2));
    });
  });
}

class _BrokenStore implements SeriesCacheStore {
  @override
  Future<void> deleteDevice(String deviceId) async => throw StateError('db is corrupt');
  @override
  Future<int> prune({required DateTime olderThan, int keep = 200}) async =>
      throw StateError('db is corrupt');
  @override
  Future<CachedSeries?> read(String key) async => throw StateError('db is corrupt');
  @override
  Future<void> write(CachedSeries entry) async => throw StateError('db is corrupt');
}
