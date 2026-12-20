// Lab 12, п. 12: integration-тесты offline-синхронизации на эмуляторе против
// стенда (backend + симулятор dev-000…004). Запуск: `./run.sh offline-it`.
//
// «Нет сети» имитируется на уровне HTTP-адаптера (CableAdapter бросает
// connectionError, как Dio при выключенной сети) — так тест детерминирован и
// не рвёт adb. Всё остальное настоящее: TLS с пиннингом, /sync, backend,
// PostgreSQL, MQTT → симулятор, который подтверждает команду (ack).
// Реальное Airplane Mode проверено отдельно — docs/lab12/emulator-check.txt.
import 'package:clock/clock.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mobile/domain/entities/device_command.dart';
import 'package:mobile/features/sync/domain/outbox.dart';
import 'package:uuid/uuid.dart';

import 'support/rig.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late String token;
  late Rig rig;

  setUpAll(() async {
    token = await login();
    rest = pinnedDio()..options.headers['Authorization'] = 'Bearer $token';
  });
  setUp(() async {
    rig = await Rig.create(token);
    await rig.engine.sync(reason: 'initial'); // полный pull: кеш, как у приложения
  });
  tearDown(() => rig.dispose());

  testWidgets('1. команда без сети → queued → сеть → sent → confirmed (ack симулятора)', (t) async {
    rig.cable.connected = false;
    final id = const Uuid().v4();
    await rig.engine.enqueueCommand(DeviceCommand(
        commandId: id, deviceId: 'dev-000', name: 'set_power', params: {'on': true}, createdAt: DateTime.now().toUtc()));
    final r = await rig.engine.sync(reason: 'offline');
    expect(r.pushStopped, isTrue);
    final q = (await rig.outbox.byId(id))!;
    expect(q.status, OutboxStatus.queued);
    expect(q.attempts, 1);
    expect(q.lastError, isNotNull);
    // на сервере такой команды ещё нет
    final before = await rest.get<dynamic>('/devices/dev-000/commands/$id', options: Options(validateStatus: (_) => true));
    expect(before.statusCode, 404);

    rig.cable.connected = true;
    final sw = Stopwatch()..start();
    final done = await rig.syncUntil(id, {OutboxStatus.confirmed, OutboxStatus.failed, OutboxStatus.expired});
    // ignore: avoid_print
    print('IT1 сеть → confirmed: ${sw.elapsedMilliseconds} мс');
    expect(done.status, OutboxStatus.confirmed, reason: done.lastError);
    final srv = (await rest.get<Map<String, dynamic>>('/devices/dev-000/commands/$id')).data!;
    expect(srv['status'], 'acked');
    expect(srv['type'], 'relay');
  });

  testWidgets('2. долгий офлайн: срок вышел до появления сети → expired, на сервер не уходит', (t) async {
    rig.cable.connected = false;
    final id = const Uuid().v4();
    // нажали 3 минуты назад (TTL relay 120 с), всё это время сети не было
    final pressed = DateTime.now().toUtc().subtract(const Duration(minutes: 3));
    await withClock(Clock.fixed(pressed), () => rig.engine.enqueueCommand(DeviceCommand(
        commandId: id, deviceId: 'dev-000', name: 'set_power', params: {'on': false}, createdAt: pressed)));
    final still = (await rig.outbox.byId(id))!;
    expect(still.status, OutboxStatus.queued);

    rig.cable.connected = true;
    final r = await rig.engine.sync(reason: 'network', now: true);
    final e = (await rig.outbox.byId(id))!;
    expect(e.status, OutboxStatus.expired);
    expect(e.statusText, 'Устройство не ответило / команда просрочена');
    expect(r.expired, greaterThanOrEqualTo(1));
    final srv = await rest.get<dynamic>('/devices/dev-000/commands/$id', options: Options(validateStatus: (_) => true));
    expect(srv.statusCode, 404, reason: 'просроченная команда не должна выполниться');

    // «Повторить» — новая команда, она доходит
    final next = (await rig.engine.retry(id))!;
    final done = await rig.syncUntil(next.id, {OutboxStatus.confirmed, OutboxStatus.failed, OutboxStatus.expired});
    expect(done.status, OutboxStatus.confirmed, reason: done.lastError);
  });

  testWidgets('3. конфликт порога: офлайн 27, owner на сервере поставил 30 → выбор пользователя', (t) async {
    const dev = 'dev-001';
    final cfg0 = (await rest.get<Map<String, dynamic>>('/devices/$dev/config')).data!;
    final desired0 = Map<String, dynamic>.from(cfg0['desired'] as Map? ?? const {});
    final orig = desired0['threshold_high'];
    try {
      // база: то, что видит пользователь до ухода в офлайн
      await rest.patch<dynamic>('/devices/$dev/config', data: {'threshold_high': 25});
      // /sync отдаёт изменения старше 1 с (окно устаканивания), а строку
      // устройства всё время трогает симулятор (reported, last_seen) — опрос
      var base = <String, Object?>{};
      for (var i = 0; i < 20 && base['threshold_high'] != 25; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        await rig.engine.sync(reason: 'base');
        base = await rig.local.desiredOf(dev);
      }
      expect(base['threshold_high'], 25);

      rig.cable.connected = false;
      final entry = await rig.engine.queueConfigChange(dev, changes: {'threshold_high': 27});
      await rig.engine.sync(reason: 'offline');
      expect((await rig.outbox.byId(entry.id))!.status, OutboxStatus.queued);

      // тем временем owner с другого устройства
      await rest.patch<dynamic>('/devices/$dev/config', data: {'threshold_high': 30});

      rig.cable.connected = true;
      await rig.engine.sync(reason: 'network', now: true);
      final e = (await rig.outbox.byId(entry.id))!;
      expect(e.status, OutboxStatus.conflict);
      final c = (await rig.local.conflictOf(dev))!;
      expect(c.fields, ['threshold_high']);
      expect(c.mine['threshold_high'], 27);
      expect(c.server['threshold_high'], 30);
      var srv = (await rest.get<Map<String, dynamic>>('/devices/$dev/config')).data!;
      expect((srv['desired'] as Map)['threshold_high'], 30, reason: 'при конфликте сервер не перезаписан');

      // пользователь выбрал «Оставить моё»
      final again = (await rig.engine.resolveConflict(dev, keepMine: true))!;
      final done = await rig.syncUntil(again.id, {OutboxStatus.confirmed, OutboxStatus.conflict, OutboxStatus.failed});
      expect(done.status, OutboxStatus.confirmed, reason: done.lastError);
      expect(await rig.local.conflictOf(dev), isNull);
      srv = (await rest.get<Map<String, dynamic>>('/devices/$dev/config')).data!;
      expect((srv['desired'] as Map)['threshold_high'], 27);
    } finally {
      await rest.patch<dynamic>('/devices/$dev/config',
          data: orig == null ? {'clear': ['threshold_high']} : {'threshold_high': orig});
    }
  });
}
