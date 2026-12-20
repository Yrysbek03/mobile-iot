// Lab 12: SyncEngine на in-memory drift — порядок, мьютекс, backoff (fake_async),
// pull по курсору, подтверждение через pull, отмена, восстановление после сбоя.
import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/errors/app_failure.dart';
import 'package:mobile/domain/entities/device_command.dart';
import 'package:mobile/features/sync/data/drift_device_store.dart';
import 'package:mobile/features/sync/data/drift_sync_local.dart';
import 'package:mobile/features/sync/data/outbox_store.dart';
import 'package:mobile/features/sync/data/sync_engine.dart';
import 'package:mobile/features/sync/domain/outbox.dart';
import 'package:mobile/features/sync/domain/sync_errors.dart';

import 'fakes.dart';
import 'outbox_domain_test.dart' show MaxRandom;

DeviceCommand cmd(String id, String device, {bool on = true, DateTime? at, String name = 'set_power'}) =>
    DeviceCommand(commandId: id, deviceId: device, name: name, params: {'on': on}, createdAt: at ?? clock.now().toUtc());

void main() {
  late SyncHarness h;
  setUp(() => h = SyncHarness(retry: RetryPolicy(random: MaxRandom())));
  tearDown(() => h.dispose());

  group('push', () {
    test('по порядку создания; команды одного устройства не обгоняют друг друга', () async {
      await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      await h.engine.enqueueCommand(cmd('b1', 'dev-B'));
      await h.engine.enqueueCommand(cmd('a2', 'dev-A', on: false));
      await h.engine.sync();
      expect(h.remote.calls.where((c) => c.startsWith('push')), ['push:a1', 'push:b1', 'push:a2']);
    });

    test('сетевая ошибка: запись → queued c attempts/next_attempt_at, push и pull прекращаются', () async {
      await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      await h.engine.enqueueCommand(cmd('b1', 'dev-B'));
      h.remote.onCommand = (_, _) => throw network;
      final r = await h.engine.sync();
      expect(h.remote.calls, ['push:a1'], reason: 'сеть одна — дальше идти бессмысленно');
      expect(r.pushStopped, isTrue);
      final a1 = (await h.outbox.byId('a1'))!;
      expect((a1.status, a1.attempts), (OutboxStatus.queued, 1));
      expect(a1.nextAttemptAt.difference(a1.updatedAt), const Duration(seconds: 2));
      expect(a1.lastError, network.userMessage);
    });

    test('429 по одному устройству: оно ждёт Retry-After, остальные уходят, pull идёт', () async {
      await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      await h.engine.enqueueCommand(cmd('a2', 'dev-A'));
      await h.engine.enqueueCommand(cmd('b1', 'dev-B'));
      h.remote.onCommand = (d, b) => d == 'dev-A'
          ? throw const ServerFailure(statusCode: 429, retryAfter: Duration(seconds: 40))
          : {'status': 'pending'};
      final r = await h.engine.sync();
      expect(h.remote.calls, ['push:a1', 'push:b1', 'pull']);
      final a1 = (await h.outbox.byId('a1'))!;
      expect(a1.nextAttemptAt.difference(a1.updatedAt), const Duration(seconds: 40));
      expect((await h.outbox.byId('a2'))!.attempts, 0, reason: 'a2 не обгоняет a1');
      expect(r.ok, isTrue);
    });

    test('403 — failed с причиной, следующая запись всё равно уходит', () async {
      await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      await h.engine.enqueueCommand(cmd('a2', 'dev-A'));
      h.remote.onCommand = (_, b) => b['command_id'] == 'a1' ? throw const ForbiddenFailure() : {'status': 'pending'};
      await h.engine.sync();
      expect((await h.outbox.byId('a1'))!.status, OutboxStatus.failed);
      expect((await h.outbox.byId('a1'))!.lastError, contains('прав'));
      expect((await h.outbox.byId('a2'))!.status, OutboxStatus.sent);
    });

    test('410 от сервера (часы телефона отстают) → expired', () async {
      await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      h.remote.onCommand = (_, _) => throw const ValidationFailure(statusCode: 410, code: 'expired');
      await h.engine.sync();
      expect((await h.outbox.byId('a1'))!.status, OutboxStatus.expired);
    });

    test('сервер сразу вернул acked → confirmed без ожидания pull', () async {
      await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      h.remote.onCommand = (_, b) => {'command_id': b['command_id'], 'status': 'acked'};
      final r = await h.engine.sync();
      expect((await h.outbox.byId('a1'))!.status, OutboxStatus.confirmed);
      expect(r.confirmed, 1);
    });
  });

  group('мьютекс', () {
    test('параллельные sync() не отправляют запись дважды, но дают ещё один проход', () async {
      await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      final f1 = h.engine.sync(reason: 'resumed');
      final f2 = h.engine.sync(reason: 'connectivity');
      final f3 = h.engine.sync(reason: 'pull-to-refresh');
      expect(identical(f2, f3), isTrue, reason: 'второй и третий ждут текущий проход');
      await Future.wait([f1, f2, f3]);
      expect(h.remote.calls.where((c) => c == 'push:a1').length, 1);
      expect(h.remote.calls.where((c) => c == 'pull').length, 2, reason: 'один повторный проход вместо двух');
    });
  });

  group('backoff через fake_async (без реального ожидания)', () {
    test('повторы через 2, 4, 8 с, затем успех; таймер ставит сам движок', () {
      fakeAsync((fa) {
        final hh = SyncHarness(retry: RetryPolicy(random: MaxRandom()), autoSchedule: true);
        final start = clock.now();
        final attempts = <Duration>[];
        var fails = 3;
        hh.remote.onCommand = (_, _) {
          attempts.add(clock.now().difference(start));
          if (fails-- > 0) throw network;
          return {'status': 'acked'};
        };
        hh.engine.enqueueCommand(cmd('a1', 'dev-A', name: 'reboot')); // TTL 10 мин
        fa.flushMicrotasks();
        hh.engine.sync();
        fa.flushMicrotasks();
        for (var i = 0; i < 20; i++) {
          fa.elapse(const Duration(seconds: 1));
        }
        OutboxEntry? e;
        hh.outbox.byId('a1').then((v) => e = v);
        fa.flushMicrotasks();
        // время в БД хранится в мс — округляем до секунд
        expect(attempts.map((d) => (d.inMilliseconds / 1000).round()), [0, 2, 6, 14], reason: '+2, +4, +8 с');
        expect(e!.status, OutboxStatus.confirmed);
        expect(e!.attempts, 3);
        hh.dispose();
        fa.flushMicrotasks();
      });
    });

    test('команда, у которой срок вышел во время backoff, больше не отправляется', () {
      fakeAsync((fa) {
        final hh = SyncHarness(retry: RetryPolicy(random: MaxRandom()), autoSchedule: true);
        var sent = 0;
        hh.remote.onCommand = (_, _) {
          sent++;
          throw network;
        };
        hh.engine.enqueueCommand(cmd('i1', 'dev-A', name: 'identify')); // TTL 30 с
        fa.flushMicrotasks();
        hh.engine.sync();
        fa.flushMicrotasks();
        for (var i = 0; i < 120; i++) {
          fa.elapse(const Duration(seconds: 1));
        }
        OutboxEntry? e;
        hh.outbox.byId('i1').then((v) => e = v);
        fa.flushMicrotasks();
        expect(e!.status, OutboxStatus.expired);
        expect(sent, 4, reason: '0, 2, 6, 14 с; следующая попытка (30 с) уже после срока');
        hh.dispose();
        fa.flushMicrotasks();
      });
    });
  });

  group('pull', () {
    test('полная синхронизация заменяет список (удалённое устройство исчезает), курсор сохраняется', () async {
      h.remote.pages.add(page(devices: [serverDevice('dev-000'), serverDevice('dev-001')], cursor: 'c1'));
      await h.engine.sync();
      expect(h.devices.devices.map((d) => d.id), ['dev-000', 'dev-001']);
      expect(await h.local.cursor(), 'c1');

      h.remote.pages.add(page(devices: [serverDevice('dev-001', name: 'Новое')], cursor: 'c2'));
      await h.engine.sync();
      expect(h.remote.pullCursors.last, 'c1');
      expect(h.devices.devices.map((d) => d.name), ['dev-000', 'Новое'], reason: 'инкрементально — только изменения');

      await h.local.resetCursor();
      h.remote.pages.add(page(devices: [serverDevice('dev-001')], cursor: 'c3'));
      await h.engine.sync();
      expect(h.devices.devices.map((d) => d.id), ['dev-001']);
    });

    test('полная синхронизация в несколько страниц: курсор пишется только в конце', () async {
      h.remote.pages
        ..add(page(devices: [serverDevice('dev-000')], cursor: 'p1', hasMore: true))
        ..add(page(devices: [serverDevice('dev-001')], cursor: 'p2'));
      final r = await h.engine.sync();
      expect(r.pages, 2);
      expect(h.remote.pullCursors, [null, 'p1']);
      expect(h.devices.devices.map((d) => d.id), ['dev-000', 'dev-001']);
      expect(await h.local.cursor(), 'p2');
    });

    test('ack в pull подтверждает отправленную команду; потерянный ответ POST — тоже', () async {
      await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      await h.engine.enqueueCommand(cmd('b1', 'dev-B'));
      h.remote.onCommand = (_, b) => b['command_id'] == 'b1' ? throw network : {'status': 'pending'};
      await h.engine.sync(); // a1 → sent, b1 → queued (ответ «потерялся»)
      expect((await h.outbox.byId('a1'))!.status, OutboxStatus.sent);
      expect((await h.outbox.byId('b1'))!.status, OutboxStatus.queued);

      h.remote.onCommand = (_, b) => throw network; // сеть снова пропала для POST
      h.remote.pages.add(page(commands: [
        {'command_id': 'a1', 'status': 'acked'},
        {'command_id': 'b1', 'status': 'failed', 'result': {'message': 'перегрев'}},
      ]));
      // пусть POST пройдёт «мимо»: b1 ещё не due — push её пропустит, pull применит
      final r = await h.engine.sync();
      expect(r.pushStopped, isFalse);
      expect((await h.outbox.byId('a1'))!.status, OutboxStatus.confirmed);
      final b1 = (await h.outbox.byId('b1'))!;
      expect((b1.status, b1.lastError), (OutboxStatus.failed, 'перегрев'));
    });

    test('ошибка pull сохраняется в sync_state, кеш не трогается', () async {
      h.remote.pages.add(page(devices: [serverDevice('dev-000')]));
      await h.engine.sync();
      h.remote.pullError = network;
      final r = await h.engine.sync();
      expect(r.ok, isFalse);
      expect(h.devices.devices.single.id, 'dev-000');
      final st = await h.db.select(h.db.syncState).get();
      expect(st.firstWhere((s) => s.key == 'pull').lastError, network.userMessage);
    });
  });

  group('подтверждение и отмена', () {
    test('sent без ack после expires_at + 30 с → expired (не «выполнено»)', () async {
      var now = DateTime.utc(2026, 12, 8, 12);
      await withClock(Clock(() => now), () async {
        await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
        await h.engine.sync();
        now = now.add(const Duration(seconds: 120 + 29));
        await h.engine.sync();
        expect((await h.outbox.byId('a1'))!.status, OutboxStatus.sent);
        now = now.add(const Duration(seconds: 2));
        await h.engine.sync();
        expect((await h.outbox.byId('a1'))!.status, OutboxStatus.expired);
      });
    });

    test('отменить можно только неотправленную запись', () async {
      await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      await h.engine.enqueueCommand(cmd('a2', 'dev-B'));
      expect(await h.engine.cancel('a2'), isTrue);
      await h.engine.sync();
      expect(h.remote.calls.where((c) => c.startsWith('push')), ['push:a1']);
      expect(await h.engine.cancel('a1'), isFalse, reason: 'уже ушла на сервер');
      expect((await h.outbox.byId('a2'))!.status, OutboxStatus.cancelled);
    });

    test('после аварийного завершения sending → queued и повторная отправка с тем же command_id', () async {
      final e = await h.engine.enqueueCommand(cmd('a1', 'dev-A'));
      await h.outbox.save(e.moveTo(OutboxStatus.sending, at: DateTime.now().toUtc()));
      await h.engine.sync();
      expect(h.remote.commandBodies.single['command_id'], 'a1');
    });

    test('«перезапуск» офлайн: новые store/engine на той же БД видят кеш и очередь', () async {
      h.remote.pages.add(page(devices: [serverDevice('dev-000', name: 'Гостиная')]));
      await h.engine.sync();
      await h.engine.enqueueCommand(cmd('a1', 'dev-000'));

      // «новый процесс»: всё пересоздаётся поверх того же файла БД, сети нет
      final store2 = DriftDeviceStore(h.db, throttleEnabled: false);
      final outbox2 = OutboxStore(h.db);
      final engine2 = SyncEngine(remote: h.remote, outbox: outbox2, local: DriftSyncLocal(h.db, store2), autoSchedule: false);
      final snap = await store2.watch().first;
      expect(snap.devices.single.name, 'Гостиная');
      expect(snap.fromCache, isTrue, reason: 'баннер «показаны сохранённые данные»');
      expect(snap.syncedAt, isNotNull, reason: 'для «обновлено X назад»');
      expect((await outbox2.pending()).single.id, 'a1');
      expect(await outbox2.watchPendingCount().first, 1);

      h.remote.calls.clear();
      await engine2.sync();
      expect(h.remote.calls.first, 'push:a1');
      await engine2.dispose();
      await store2.dispose();
    });
  });
}
