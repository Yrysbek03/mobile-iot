// Lab 12: кеш телеметрии (лимит, возраст, дедупликация, порядок по ts) и
// DriftDeviceStore — single source of truth для UI.
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/db/app_database.dart';
import 'package:mobile/core/errors/app_failure.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/domain/repositories/realtime_source.dart';
import 'package:mobile/features/sync/data/drift_device_store.dart';
import 'package:mobile/features/sync/data/telemetry_cache_store.dart';

final now = DateTime.utc(2026, 12, 8, 12);

TelemetryPoint pt(String metric, DateTime ts, double v, {String device = 'dev-000'}) =>
    TelemetryPoint(deviceId: device, metric: metric, value: v, unit: '°C', ts: ts);

Device dev(String id, {String? name}) =>
    Device(id: id, name: name ?? id, type: DeviceType.climate, status: DeviceStatus.online);

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase.memory());
  tearDown(() => db.close());

  group('TelemetryCacheStore', () {
    test('≤ 2000 точек на ряд: остаются самые новые, соседний ряд не трогается', () async {
      final cache = TelemetryCacheStore(db);
      await withClock(Clock.fixed(now), () async {
        final pts = [
          for (var i = 0; i < 2500; i++)
            pt('temperature', now.subtract(Duration(seconds: 10 * (2500 - i))), i.toDouble()),
        ];
        for (var i = 0; i < pts.length; i += 500) {
          await cache.insertBatch(pts.sublist(i, i + 500));
        }
        await cache.insertBatch([pt('humidity', now, 40)]);
      });
      expect(await cache.count(metric: 'temperature'), 2000);
      final s = await cache.series('dev-000', 'temperature');
      expect(s.first.value, 500, reason: 'удалены 500 самых старых');
      expect(s.last.value, 2499);
      expect(await cache.count(metric: 'humidity'), 1);
    });

    test('точки старше 7 дней удаляются (в т.ч. фоновая очистка всех рядов)', () async {
      final cache = TelemetryCacheStore(db);
      await withClock(Clock.fixed(now), () async {
        await cache.insertBatch([
          pt('temperature', now.subtract(const Duration(days: 8)), 1),
          pt('temperature', now.subtract(const Duration(days: 6)), 2),
        ]);
      });
      expect((await cache.series('dev-000', 'temperature')).map((p) => p.value), [2]);

      await withClock(
        Clock.fixed(now),
        () => cache.insertBatch([pt('co2', now.subtract(const Duration(days: 1)), 400)]),
      );
      final removed = await withClock(Clock.fixed(now.add(const Duration(days: 7))), cache.prune);
      expect(removed, 2);
      expect(await cache.count(), 0);
    });

    test('буфер устройства: повтор не дублируется, поздние точки встают по ts', () async {
      final cache = TelemetryCacheStore(db);
      final t = now.subtract(const Duration(minutes: 90)); // 16:00 → 17:30 сценария
      await withClock(Clock.fixed(now), () async {
        await cache.insertBatch([pt('temperature', t.add(const Duration(minutes: 90)), 25)]); // живая
        await cache.insertBatch([
          pt('temperature', t.add(const Duration(minutes: 30)), 23), // из буфера, не по порядку
          pt('temperature', t, 22),
          pt('temperature', t.add(const Duration(minutes: 30)), 23), // дубль QoS 1
        ]);
      });
      final s = await cache.series('dev-000', 'temperature');
      expect(s.map((p) => p.value), [22, 23, 25]);
    });
  });

  group('DriftDeviceStore', () {
    test('пустой кеш до ответа сервера — «загрузка», а не «нет устройств»; ошибка без кеша — ошибка', () async {
      final store = DriftDeviceStore(db, throttleEnabled: false, flushDelay: Duration.zero);
      final events = <Object>[];
      final sub = store.watch().listen(events.add, onError: events.add);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(events, isEmpty);
      store.onFetchFailed(const NetworkFailure());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(events.single, isA<NetworkFailure>());
      await sub.cancel();
      await store.dispose();
    });

    test('есть кеш и нет сети → показываем кеш с fromCache, а не экран ошибки', () async {
      final store = DriftDeviceStore(db, throttleEnabled: false, flushDelay: Duration.zero);
      store.replaceAll([dev('dev-000'), dev('dev-001')]);
      await store.flush();
      store.onFetchFailed(const ServerFailure(statusCode: 503));
      final snap = await store.watch().firstWhere((s) => s.fromCache);
      expect(snap.devices.map((d) => d.id), ['dev-000', 'dev-001']);
      await store.dispose();
    });

    // Точки датированы фиксированным `now`: без withClock лимит 7 дней считается
    // от реального времени и удаляет их сразу после вставки (тест «стареет»).
    test(
      'поздняя точка из буфера не «откатывает» карточку, но попадает в кеш',
      () => withClock(Clock.fixed(now), () async {
        final store = DriftDeviceStore(db, throttleEnabled: false, flushDelay: Duration.zero);
        store.replaceAll([dev('dev-000')]);
        store.apply(TelemetryEvent(pt('temperature', now, 25)));
        store.apply(TelemetryEvent(pt('temperature', now.subtract(const Duration(hours: 1)), 22)));
        await store.flush();
        final d = await store.watchOne('dev-000').first;
        expect(d.readings['temperature']!.value, 25);
        expect(await store.telemetry.count(deviceId: 'dev-000'), 2);
        await store.dispose();
      }),
    );

    test('сервер авторитетен для состояния, но показания из кеша не теряются', () async {
      final store = DriftDeviceStore(db, throttleEnabled: false, flushDelay: Duration.zero);
      store.replaceAll([dev('dev-000').copyWith(actuatorOn: true)]);
      store.apply(TelemetryEvent(pt('temperature', now, 25)));
      // список с сервера: без показаний, реле выключено расписанием
      store.mergeFromServer([dev('dev-000').copyWith(actuatorOn: false)], full: true);
      await store.flush();
      final d = (await store.watch().first).devices.single;
      expect(d.actuatorOn, isFalse);
      expect(d.readings['temperature']!.value, 25);
      await store.dispose();
    });

    test('режимы cloud и ble не смешиваются', () async {
      final cloud = DriftDeviceStore(db, throttleEnabled: false, flushDelay: Duration.zero);
      final ble = DriftDeviceStore(db, scope: 'ble', throttleEnabled: false, flushDelay: Duration.zero);
      cloud.replaceAll([dev('dev-000')]);
      ble.replaceAll([dev('ENV-1-0042')]);
      await cloud.flush();
      await ble.flush();
      expect((await cloud.watch().first).devices.map((d) => d.id), ['dev-000']);
      expect((await ble.watch().first).devices.map((d) => d.id), ['ENV-1-0042']);
      await cloud.dispose();
      await ble.dispose();
    });

    test(
      'поток WS пишется пачкой: 30 точек за окно → одна вставка, один кадр UI',
      () => withClock(Clock.fixed(now), () async {
        final store = DriftDeviceStore(db, throttleEnabled: false, flushDelay: const Duration(milliseconds: 100));
        store.replaceAll([dev('dev-000')]);
        await store.flush();
        final frames = <DevicesSnapshot>[];
        final sub = store.watch().listen(frames.add);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        frames.clear();
        for (var i = 0; i < 30; i++) {
          store.apply(TelemetryEvent(pt('temperature', now.add(Duration(seconds: i)), 20 + i / 10)));
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(frames.length, 1);
        expect(frames.single.devices.single.readings['temperature']!.value, closeTo(22.9, 1e-9));
        expect(await store.telemetry.count(), 30);
        await sub.cancel();
        await store.dispose();
      }),
    );

    test('logout: clearUserData удаляет кеш, очередь, курсор и алерты', () async {
      final store = DriftDeviceStore(db, throttleEnabled: false, flushDelay: Duration.zero);
      store.replaceAll([dev('dev-000')]);
      store.apply(TelemetryEvent(pt('temperature', now, 25)));
      await store.flush();
      await db.clearUserData();
      for (final t in db.allTables) {
        expect(await db.select(t).get(), isEmpty, reason: t.actualTableName);
      }
      await store.dispose();
    });
  });
}
