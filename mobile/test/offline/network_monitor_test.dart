// Lab 12, п. 6–7, 11: «есть сеть» ≠ «есть интернет», триггер sync при
// появлении сети, «Повторить» просроченной команды.
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/sync/data/network_monitor.dart';
import 'package:mobile/features/sync/domain/outbox.dart';

import '../helpers.dart';
import 'fakes.dart';

class FakeConnectivity implements ConnectivitySource {
  bool up = true;
  final _c = StreamController<bool>.broadcast();
  void set(bool v) {
    up = v;
    _c.add(v);
  }

  @override
  Future<bool> hasTransport() async => up;
  @override
  Stream<bool> get changes => _c.stream;
}

void main() {
  group('classifyHealth', () {
    test('наш ответ {"status":"ok"} → ok', () {
      expect(classifyHealth(status: 200, body: {'status': 'ok'}), HealthResult.ok);
    });
    test('captive portal: редирект, HTML со 200, 511, чужой сертификат', () {
      expect(classifyHealth(status: 302), HealthResult.captive);
      expect(classifyHealth(status: 200, body: '<html>Вход в Wi-Fi</html>'), HealthResult.captive);
      expect(classifyHealth(status: 511), HealthResult.captive);
      expect(classifyHealth(error: DioExceptionType.badCertificate), HealthResult.captive);
    });
    test('сервер недоступен: таймаут, отказ соединения, 502/503', () {
      expect(classifyHealth(error: DioExceptionType.connectionTimeout), HealthResult.unreachable);
      expect(classifyHealth(error: DioExceptionType.connectionError), HealthResult.unreachable);
      expect(classifyHealth(status: 503), HealthResult.unreachable);
    });
  });

  group('healthProbe (через Dio)', () {
    test('редирект портала не следуется и = captive', () async {
      final probe = healthProbe('http://x',
          adapter: FakeAdapter((o) async => ResponseBody.fromString('', 302, headers: {
                'location': ['http://login.portal/']
              })));
      expect(await probe(), HealthResult.captive);
    });
    test('HTML вместо JSON = captive; {"status":"ok"} = ok', () async {
      expect(
          await healthProbe('http://x',
              adapter: FakeAdapter((o) async => ResponseBody.fromString('<html>login</html>', 200, headers: {
                    'content-type': ['text/html']
                  })))(),
          HealthResult.captive);
      expect(await healthProbe('http://x', adapter: FakeAdapter((o) async => jsonBody(200, {'status': 'ok'})))(),
          HealthResult.ok);
    });
  });

  group('NetworkMonitor', () {
    test('offline → online: один сигнал becameOnline; повторный online — без сигнала', () async {
      final conn = FakeConnectivity()..up = false;
      var health = HealthResult.ok;
      final m = NetworkMonitor(connectivity: conn, probe: () async => health);
      var signals = 0;
      m.becameOnline.listen((_) => signals++);
      expect(await m.check(), NetworkState.offline);
      conn.set(true);
      m.start();
      expect(await m.check(), NetworkState.online);
      expect(await m.check(), NetworkState.online);
      await Future<void>.delayed(Duration.zero);
      expect(signals, 1);
      health = HealthResult.captive;
      expect(await m.check(), NetworkState.captivePortal);
      await m.dispose();
    });

    test('пока не online — перепроверка по таймеру (портал пропустил)', () {
      fakeAsync((fa) {
        final conn = FakeConnectivity();
        var health = HealthResult.captive;
        var probes = 0;
        final m = NetworkMonitor(
          connectivity: conn,
          probe: () async {
            probes++;
            return health;
          },
          recheckEvery: const Duration(seconds: 30),
        );
        final states = <NetworkState>[];
        m.states.listen(states.add);
        m.start();
        fa.flushMicrotasks();
        expect(m.current, NetworkState.captivePortal);
        health = HealthResult.ok;
        fa.elapse(const Duration(seconds: 29));
        expect(probes, 1);
        fa.elapse(const Duration(seconds: 1));
        expect(m.current, NetworkState.online);
        fa.elapse(const Duration(minutes: 5));
        expect(probes, 2, reason: 'online — таймер не крутится');
        unawaited(m.dispose());
        fa.flushMicrotasks();
      });
    });

    test('после смены сети маршрута ещё нет → перепроверка через 3 с, а не 30', () {
      fakeAsync((fa) {
        final conn = FakeConnectivity()..up = false;
        var health = HealthResult.unreachable;
        final m = NetworkMonitor(connectivity: conn, probe: () async => health);
        m.start();
        fa.flushMicrotasks();
        expect(m.current, NetworkState.offline);
        conn.set(true); // Wi-Fi «подключён», но сервер ещё не виден
        fa.flushMicrotasks();
        expect(m.current, NetworkState.serverUnreachable);
        health = HealthResult.ok;
        fa.elapse(const Duration(seconds: 3));
        expect(m.current, NetworkState.online);
        unawaited(m.dispose());
        fa.flushMicrotasks();
      });
    });

    test('параллельные check() делят одну пробу', () async {
      var probes = 0;
      final m = NetworkMonitor(
          connectivity: FakeConnectivity(),
          probe: () async {
            probes++;
            await Future<void>.delayed(const Duration(milliseconds: 10));
            return HealthResult.ok;
          });
      await Future.wait([m.check(), m.check(), m.check()]);
      expect(probes, 1);
      await m.dispose();
    });
  });

  group('SyncEngine.retry (п. 11)', () {
    late SyncHarness h;
    setUp(() => h = SyncHarness());
    tearDown(() => h.dispose());

    test('просроченная команда → новая запись с новым id и новым сроком; старая не меняется', () async {
      final t0 = DateTime.utc(2026, 12, 8, 10);
      await withClock(Clock.fixed(t0), () => h.outbox.enqueueCommand(
          commandId: 'old', deviceId: 'dev-000', type: 'relay', params: {'on': true}));
      final t1 = t0.add(const Duration(minutes: 5));
      final next = await withClock(Clock.fixed(t1), () async {
        await h.engine.sync(); // срок вышел → expired, на сервер не ушла
        expect((await h.outbox.byId('old'))!.status, OutboxStatus.expired);
        expect(h.remote.calls.where((c) => c.startsWith('push')), isEmpty);

        final next = (await h.engine.retry('old'))!;
        expect(next.id, isNot('old'));
        expect(next.payload['params'], {'on': true});
        expect(next.expiresAt, t1.add(const Duration(seconds: 120)));
        await h.engine.sync();
        return next;
      });
      expect(h.remote.calls, contains('push:${next.id}'));
      expect(h.remote.calls, isNot(contains('push:old')));
      expect((await h.outbox.byId('old'))!.status, OutboxStatus.expired, reason: 'история не переписывается');
    });

    test('сеть появилась: sync(now: true) отправляет, не дожидаясь backoff', () async {
      final t0 = DateTime.utc(2026, 12, 8, 10);
      await withClock(Clock.fixed(t0), () async {
        await h.outbox.enqueueCommand(commandId: 'b', deviceId: 'dev-000', type: 'relay', params: {'on': true});
        h.remote.onCommand = (_, _) => throw network;
        await h.engine.sync(); // офлайн: попытка, backoff
        final e = (await h.outbox.byId('b'))!;
        expect(e.nextAttemptAt.isAfter(t0), isTrue);
        h.remote.onCommand = (_, b) => {'command_id': b['command_id'], 'status': 'sent'};
        await h.engine.sync(reason: 'timer');
        expect(h.remote.calls.where((c) => c == 'push:b').length, 1, reason: 'таймер уважает backoff');
        await h.engine.sync(reason: 'network', now: true);
        expect(h.remote.calls.where((c) => c == 'push:b').length, 2);
        expect((await h.outbox.byId('b'))!.status, OutboxStatus.sent);
      });
    });

    test('сигнал «сеть есть» во время падающего прохода не теряется', () async {
      await h.outbox.enqueueCommand(commandId: 'r', deviceId: 'dev-000', type: 'relay', params: {'on': true});
      final gate = Completer<void>();
      h.remote.holdCommand = gate;
      var first = true;
      h.remote.onCommand = (_, b) {
        if (first) {
          first = false;
          throw network; // старый проход: сеть ещё лежит
        }
        return {'command_id': b['command_id'], 'status': 'sent'};
      };
      final running = h.engine.sync(reason: 'timer');
      while (!h.remote.calls.contains('push:r')) {
        await Future<void>.delayed(Duration.zero);
      }
      // старый запрос висит — в это время пришёл сигнал от NetworkMonitor
      final again = h.engine.sync(reason: 'network', now: true);
      gate.complete();
      await running;
      await again;
      expect(h.remote.calls.where((c) => c == 'push:r').length, 2);
      expect((await h.outbox.byId('r'))!.status, OutboxStatus.sent);
    });

    test('повторить можно только просроченную/неудачную команду', () async {
      await h.outbox.enqueueCommand(commandId: 'q', deviceId: 'dev-000', type: 'relay', params: {'on': true});
      expect(await h.engine.retry('q'), isNull);
      expect(await h.engine.retry('нет-такой'), isNull);
    });
  });

  test('сервер не отвечает → serverUnreachable, текст баннера', () async {
    final m = NetworkMonitor(connectivity: FakeConnectivity(), probe: () async => HealthResult.unreachable);
    expect(await m.check(), NetworkState.serverUnreachable);
    expect(m.current.banner, 'Сервер недоступен');
    await m.dispose();
  });
}
