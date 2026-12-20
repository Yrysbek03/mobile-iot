// Lab 12, п. 12 (widget ≥ 6): баннер сети, возраст данных, статус в очереди,
// пустая очередь, просрочка с «Повторить», конфликт конфигурации, «Было: …».
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/presentation/widgets/device_card.dart';
import 'package:mobile/features/sync/data/network_monitor.dart';
import 'package:mobile/features/sync/data/sync_engine.dart';
import 'package:mobile/features/sync/domain/conflicts.dart';
import 'package:mobile/features/sync/domain/outbox.dart';
import 'package:mobile/features/sync/presentation/queue_screen.dart';
import 'package:mobile/features/sync/presentation/sync_providers.dart';
import 'package:mobile/features/sync/presentation/sync_widgets.dart';

import '../helpers.dart';

/// Записывает, что нажал пользователь; остальное SyncEngine не нужно.
class _SpyEngine implements SyncEngine {
  final calls = <String>[];
  @override
  Future<bool> cancel(String entryId) async {
    calls.add('cancel:$entryId');
    return true;
  }

  @override
  Future<OutboxEntry?> retry(String entryId) async {
    calls.add('retry:$entryId');
    return null;
  }

  @override
  Future<SyncReport> sync({String reason = 'manual', bool now = false}) async {
    calls.add('sync:$reason');
    return SyncReport(reason: reason, startedAt: DateTime.now());
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

OutboxEntry entry(
  String id,
  OutboxStatus status, {
  String type = 'relay',
  bool on = false,
  DateTime? at,
  String? error,
}) {
  final t = at ?? DateTime.now().toUtc();
  return OutboxEntry(
    id: id,
    seq: 1,
    kind: OutboxKind.command,
    deviceId: 'dev-000',
    type: type,
    payload: {
      'params': {'on': on},
    },
    createdAt: t,
    expiresAt: t.add(const Duration(seconds: 120)),
    status: status,
    lastError: error,
    updatedAt: t,
  );
}

Widget host(Widget child, List<Override> overrides) => ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(owner),
        ...overrides,
      ],
      child: MaterialApp(home: Scaffold(body: child)),
    );

void main() {
  testWidgets('баннер: нет сети → «Нет соединения — показаны сохранённые данные (обновлено 5 мин назад)»',
      (t) async {
    await t.pumpWidget(host(const NetworkBanner(), syncUiOverrides(
      net: NetworkState.offline,
      lastSync: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
      pending: 2,
    )));
    await t.pump();
    await t.pump();
    expect(find.text('Нет соединения — показаны сохранённые данные (обновлено 5 мин назад)'), findsOneWidget);
    expect(find.text('Очередь: 2'), findsOneWidget);
  });

  testWidgets('баннер: Wi-Fi без интернета отличается от «нет сети»; online — баннера нет', (t) async {
    await t.pumpWidget(host(const NetworkBanner(), syncUiOverrides(net: NetworkState.captivePortal)));
    await t.pump();
    expect(find.byKey(const ValueKey('net-banner-captivePortal')), findsOneWidget);
    expect(find.textContaining('Wi-Fi без интернета (требуется вход в сеть?)'), findsOneWidget);
    expect(find.textContaining('ещё не синхронизировано'), findsOneWidget);

    await t.pumpWidget(ProviderScope(
      key: const ValueKey('online'),
      overrides: syncUiOverrides(),
      child: const MaterialApp(home: Scaffold(body: NetworkBanner())),
    ));
    await t.pump();
    expect(find.byKey(const ValueKey('net-banner-text')), findsNothing);
  });

  testWidgets('статус в очереди: «Будет отправлено при появлении сети» + «Отменить»', (t) async {
    final spy = _SpyEngine();
    await t.pumpWidget(host(const OutboxStatusLine(deviceId: 'dev-000'), [
      ...syncUiOverrides(latest: entry('c1', OutboxStatus.queued)),
      syncEngineProvider.overrideWithValue(spy),
    ]));
    await t.pump();
    expect(find.text('Выключить: Будет отправлено при появлении сети'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('outbox-cancel-c1')));
    expect(spy.calls, ['cancel:c1']);
  });

  testWidgets('просрочка: «не ответило / просрочена», НЕ «выполнено»; «Повторить»', (t) async {
    final spy = _SpyEngine();
    await t.pumpWidget(host(const OutboxStatusLine(deviceId: 'dev-000'), [
      ...syncUiOverrides(latest: entry('c2', OutboxStatus.expired, on: true, error: 'Срок команды истёк до отправки')),
      syncEngineProvider.overrideWithValue(spy),
    ]));
    await t.pump();
    expect(find.text('Включить: Устройство не ответило / команда просрочена'), findsOneWidget);
    expect(find.textContaining('Выполнено'), findsNothing);
    expect(find.byKey(const ValueKey('outbox-cancel-c2')), findsNothing, reason: 'отменять нечего');
    await t.tap(find.byKey(const ValueKey('outbox-retry-c2')));
    expect(spy.calls, ['retry:c2']);
  });

  testWidgets('подтверждённая давно — на карточке не висит; конфликт — висит всегда', (t) async {
    final now = DateTime.now().toUtc();
    expect(outboxVisible(entry('a', OutboxStatus.confirmed, at: now), now), isTrue);
    expect(outboxVisible(entry('a', OutboxStatus.confirmed, at: now.subtract(const Duration(minutes: 1))), now),
        isFalse);
    expect(outboxVisible(entry('a', OutboxStatus.cancelled, at: now), now), isFalse);
    expect(outboxVisible(entry('a', OutboxStatus.conflict, at: now.subtract(const Duration(days: 1))), now), isTrue);
  });

  testWidgets('экран «Очередь»: пустая → «Очередь пуста»', (t) async {
    await t.pumpWidget(host(const QueueScreen(), [
      outboxQueueProvider.overrideWith((ref) => Stream.value(const [])),
      clockTickProvider.overrideWith((ref) => const Stream.empty()),
    ]));
    await t.pump();
    expect(find.byKey(const ValueKey('queue-empty')), findsOneWidget);
    expect(find.text('Очередь пуста'), findsOneWidget);
  });

  testWidgets('экран «Очередь»: записи со статусами, попытки и ошибка; синхронизация вручную', (t) async {
    final spy = _SpyEngine();
    final q = OutboxEntry(
      id: 'q1',
      seq: 2,
      kind: OutboxKind.command,
      deviceId: 'dev-000',
      type: 'relay',
      payload: const {
        'params': {'on': true},
      },
      createdAt: DateTime.now().toUtc(),
      expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 100)),
      attempts: 3,
      lastError: 'Нет связи с сервером',
    );
    await t.pumpWidget(host(const QueueScreen(), [
      outboxQueueProvider.overrideWith((ref) => Stream.value([q, entry('e1', OutboxStatus.expired)])),
      clockTickProvider.overrideWith((ref) => const Stream.empty()),
      syncEngineProvider.overrideWithValue(spy),
    ]));
    await t.pump();
    expect(find.text('dev-000 · Включить'), findsOneWidget);
    expect(find.textContaining('попыток: 3'), findsOneWidget);
    expect(find.textContaining('истекает через'), findsOneWidget);
    expect(find.byKey(const ValueKey('outbox-retry-e1')), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('queue-sync')));
    expect(spy.calls, ['sync:queue']);
  });

  testWidgets('конфликт порога: «ваше 27 / на сервере 30», два решения', (t) async {
    var picked = '';
    await t.pumpWidget(host(
      ConfigConflictCard(
        conflict: const ConfigConflict(
          entryId: 'x',
          deviceId: 'dev-001',
          fields: ['threshold_high'],
          mine: {'threshold_high': 27},
          server: {'threshold_high': 30},
          serverVersion: 5,
        ),
        onKeepMine: () => picked = 'mine',
        onAcceptServer: () => picked = 'server',
      ),
      const [],
    ));
    expect(find.text('верхний порог: ваше 27 / на сервере 30'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('conflict-accept-server')));
    expect(picked, 'server');
    await t.tap(find.byKey(const ValueKey('conflict-keep-mine')));
    expect(picked, 'mine');
  });

  testWidgets('без связи статус из кеша не выдаётся за текущий: «Было: в сети», возраст данных виден', (t) async {
    final now = DateTime.now().toUtc();
    final d = sampleDevice('dev-000', DeviceStatus.online, lastSeen: now.subtract(const Duration(minutes: 7)));
    await t.pumpWidget(host(SizedBox(width: 220, height: 260, child: DeviceCard(device: d, now: now, stale: true)), const []));
    expect(find.text('Было: в сети'), findsOneWidget);
    expect(find.text('В сети'), findsNothing);
    expect(find.text('7 мин назад'), findsOneWidget);
  });
}
