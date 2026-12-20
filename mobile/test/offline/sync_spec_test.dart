// Lab 12, практика 14 (самостоятельная часть): 6 тестов-спецификаций, которые
// кодируют таблицу решений docs/architecture/offline-sync.md, раздел 2
// (таблица и backend-тесты tests/test_sync.py — до кода; эти — вместе с
// SyncEngine, проверены мутацией). Сценарий — 6 ч offline.
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/errors/app_failure.dart';
import 'package:mobile/domain/entities/device_command.dart';
import 'package:mobile/features/sync/domain/outbox.dart';

import 'fakes.dart';

final t0 = DateTime.utc(2026, 12, 8, 10, 0); // пользователь ушёл в офлайн
final back = t0.add(const Duration(hours: 6)); // сеть вернулась

DeviceCommand relayOn(DateTime at) =>
    DeviceCommand(commandId: 'cmd-relay', deviceId: 'dev-000', name: 'set_power', params: {'on': true}, createdAt: at);

void main() {
  late SyncHarness h;
  late DateTime now;

  setUp(() {
    h = SyncHarness();
    now = t0;
  });
  tearDown(() => h.dispose());

  Future<T> at<T>(DateTime t, Future<T> Function() body) {
    now = t;
    return withClock(Clock(() => now), body);
  }

  group('Включить реле (команда): TTL 120 с, server-authoritative', () {
    test('1. после 6 ч offline команда НЕ отправляется и помечается просроченной', () async {
      await at(t0, () => h.engine.enqueueCommand(relayOn(t0)));
      final r = await at(back, () => h.engine.sync());

      expect(h.remote.commandBodies, isEmpty, reason: 'просроченную команду не отправляем');
      final e = (await h.outbox.byId('cmd-relay'))!;
      expect(e.status, OutboxStatus.expired);
      expect(e.statusText, isNot(contains('Выполнено')));
      expect(e.statusText, contains('просрочена'));
      expect(r.expired, 1);
    });

    test('2. в пределах TTL уходит с client_ts = момент отправки и отдельными created_at/expires_at',
        () async {
      await at(t0, () => h.engine.enqueueCommand(relayOn(t0)));
      final sendAt = t0.add(const Duration(seconds: 90)); // сеть вернулась через 1.5 мин
      await at(sendAt, () => h.engine.sync());

      final body = h.remote.commandBodies.single;
      expect(body['type'], 'relay');
      expect(body['params'], {'on': true});
      expect(DateTime.parse('${body['client_ts']}'), sendAt, reason: 'иначе 422 stale_command (Lab 11)');
      expect(DateTime.parse('${body['created_at']}'), t0);
      expect(DateTime.parse('${body['expires_at']}'), t0.add(const Duration(seconds: 120)));
      expect((await h.outbox.byId('cmd-relay'))!.status, OutboxStatus.sent);
    });
  });

  group('Порог 25 → 27 (desired): version-based', () {
    Future<void> seedServerConfig() async {
      // до офлайна пользователь видел v3 с порогом 25
      h.remote.pages.add(page(devices: [
        serverDevice('dev-001', desired: {'threshold_high': 25.0, 'version': 3}),
      ]));
      await at(t0, () => h.engine.sync());
    }

    test('3. owner поставил 30 → конфликт с обоими значениями, тихо не затирается', () async {
      await seedServerConfig();
      await at(t0, () => h.engine.queueConfigChange('dev-001', changes: {'threshold_high': 27.0}));
      h.remote.onConfig = (_, _) => throw const ValidationFailure(
            statusCode: 409,
            code: 'version_conflict',
            detail: {
              'code': 'version_conflict',
              'fields': ['threshold_high'],
              'server': {'threshold_high': 30.0},
              'version': 4,
            },
          );
      final r = await at(back, () => h.engine.sync());

      final body = h.remote.configBodies.single;
      expect(body['base_version'], 3);
      expect(body['base'], {'threshold_high': 25.0});
      expect(r.conflicts, 1);
      final c = (await h.local.conflictOf('dev-001'))!;
      expect(c.mine, {'threshold_high': 27.0});
      expect(c.server, {'threshold_high': 30.0});
      expect(c.describe(), 'Верхний порог: ваше 27.0 / на сервере 30.0');
    });

    test('4. «Оставить моё» → повтор от версии сервера (base = 30) и успешная отправка', () async {
      await seedServerConfig();
      await at(t0, () => h.engine.queueConfigChange('dev-001', changes: {'threshold_high': 27.0}));
      var calls = 0;
      h.remote.onConfig = (_, b) {
        if (calls++ == 0) {
          throw const ValidationFailure(statusCode: 409, code: 'version_conflict', detail: {
            'fields': ['threshold_high'],
            'server': {'threshold_high': 30.0},
            'version': 4,
          });
        }
        return {'name': 'dev-001', 'desired': {'threshold_high': b['threshold_high'], 'version': 5}};
      };
      await at(back, () => h.engine.sync());
      await at(back, () => h.engine.resolveConflict('dev-001', keepMine: true));
      await at(back, () => h.engine.sync());

      final retry = h.remote.configBodies.last;
      expect(retry['base_version'], 4);
      expect(retry['base'], {'threshold_high': 30.0});
      expect(retry['threshold_high'], 27.0);
      expect(await h.local.conflictOf('dev-001'), isNull);
      expect((await h.local.desiredOf('dev-001'))['threshold_high'], 27.0);
    });
  });

  group('Переименование: last-write-wins по времени изменения', () {
    test('5. уходит время ПРАВКИ (не отправки); пока правка в очереди, pull не откатывает имя', () async {
      h.remote.pages.add(page(devices: [serverDevice('dev-002', name: 'Кухня')]));
      await at(t0, () => h.engine.sync());
      final editAt = t0.add(const Duration(minutes: 5));
      await at(editAt, () async {
        await h.engine.queueConfigChange('dev-002', name: 'Кухня (новая)');
        h.devices.upsert(h.devices.current('dev-002')!.copyWith(name: 'Кухня (новая)'));
      });

      // 1) PATCH получил 429 (правка осталась в очереди), а pull прошёл и принёс
      //    старое имя сервера — имя пользователя не «откатывается»
      h.remote.onConfig = (_, _) =>
          throw const ServerFailure(statusCode: 429, retryAfter: Duration(seconds: 30));
      h.remote.pages.add(page(devices: [serverDevice('dev-002', name: 'Кухня')], cursor: 'c1b'));
      final r = await at(editAt.add(const Duration(minutes: 1)), () => h.engine.sync());
      expect(r.pages, 1, reason: '429 по одному устройству не останавливает pull');
      expect(h.devices.current('dev-002')!.name, 'Кухня (новая)');

      // 2) сеть вернулась через 6 ч: в теле — время правки
      h.remote.onConfig = (_, b) => {'name': b['name'], 'desired': {'version': 1}};
      h.remote.pages.add(page(devices: [serverDevice('dev-002', name: 'Кухня (новая)')], cursor: 'c2'));
      await at(back, () => h.engine.sync());
      expect(DateTime.parse('${h.remote.configBodies.last['name_changed_at']}'), editAt);
      expect(h.devices.current('dev-002')!.name, 'Кухня (новая)');
    });
  });

  group('Порядок синхронизации', () {
    test('6. push → pull; после pull состояние реле — серверное (расписание выключило)', () async {
      h.remote.pages.add(page(devices: [serverDevice('dev-000', relay: false)]));
      await at(t0, () => h.engine.sync());
      await at(t0, () => h.engine.enqueueCommand(relayOn(t0)));
      h.devices.setActuator('dev-000', true); // оптимистично показали «вкл»
      h.remote.calls.clear();
      h.remote.pages.add(page(devices: [serverDevice('dev-000', relay: false)], cursor: 'c2'));

      await at(t0.add(const Duration(seconds: 30)), () => h.engine.sync());

      expect(h.remote.calls, ['push:cmd-relay', 'pull'], reason: 'сначала отдать свои изменения');
      expect(h.devices.current('dev-000')!.actuatorOn, isFalse, reason: 'источник истины — сервер');
    });
  });
}
