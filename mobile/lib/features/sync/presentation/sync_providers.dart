import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/env.dart';
import '../../../core/di/providers.dart';
import '../data/background_sync.dart';
import '../data/network_monitor.dart';
import '../domain/conflicts.dart';
import '../domain/outbox.dart';

/// Lab 12, п. 6–7: состояние сети (connectivity + `/healthz` 3 с).
final Provider<NetworkMonitor> networkMonitorProvider = Provider<NetworkMonitor>((ref) {
  final m = NetworkMonitor(
    connectivity: PluginConnectivity(),
    probe: healthProbe(Env.apiBaseUrl, adapter: ref.watch(pinningProvider)?.adapter()),
    log: debugPrint,
  );
  ref.onDispose(m.dispose);
  return m;
});

final StreamProvider<NetworkState> networkStateProvider = StreamProvider<NetworkState>((ref) {
  final m = ref.watch(networkMonitorProvider);
  return m.states;
});

/// Связи с сервером нет (известно точно): статусы устройств из кеша устарели.
final Provider<bool> serverUnreachableProvider = Provider<bool>((ref) => switch (
        ref.watch(networkStateProvider).valueOrNull) {
      NetworkState.offline || NetworkState.captivePortal || NetworkState.serverUnreachable => true,
      _ => false,
    });

/// Время последней успешной синхронизации.
final StreamProvider<DateTime?> lastSyncProvider =
    StreamProvider<DateTime?>((ref) => ref.watch(syncLocalProvider).watchLastSync());

/// Тикер для «обновлено X назад» (раз в 15 с достаточно).
final StreamProvider<DateTime> clockTickProvider = StreamProvider<DateTime>(
    (ref) => Stream<DateTime>.periodic(const Duration(seconds: 15), (_) => DateTime.now()));

final StreamProvider<List<OutboxEntry>> outboxQueueProvider =
    StreamProvider<List<OutboxEntry>>((ref) => ref.watch(syncEngineProvider).watchQueue());

final StreamProvider<int> outboxPendingCountProvider =
    StreamProvider<int>((ref) => ref.watch(syncEngineProvider).watchPendingCount());

final latestOutboxProvider = StreamProvider.family<OutboxEntry?, String>(
    (ref, deviceId) => ref.watch(syncEngineProvider).watchLatestForDevice(deviceId));

final configConflictProvider = StreamProvider.autoDispose.family<ConfigConflict?, String>(
    (ref, deviceId) => ref.watch(syncLocalProvider).watchConflict(deviceId));

/// Триггеры синхронизации (п. 6), кроме pull-to-refresh и workmanager:
///  * сеть появилась (connectivity_plus → `/healthz` ok) → sync;
///  * приложение вернулось на экран → перепроверить сеть (+ refresh уже
///    делает RealtimeLifecycleBinder) и отметить «передний план» для фона.
class SyncTriggers extends ConsumerStatefulWidget {
  const SyncTriggers({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<SyncTriggers> createState() => _SyncTriggersState();
}

class _SyncTriggersState extends ConsumerState<SyncTriggers> {
  late final AppLifecycleListener _life;
  StreamSubscription<void>? _online;
  StreamSubscription<Object?>? _reports;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _onResume);
    if (Env.useMock) return;
    ref.listenManual<NetworkMonitor>(networkMonitorProvider, (_, m) {
      unawaited(_online?.cancel());
      _online = m.becameOnline.listen((_) {
        if (ref.read(currentUserProvider) == null) return;
        // `/healthz` ответил нашим ответом — это и есть пробный запрос
        // half-open: breaker, открытый ошибками офлайна, закрываем, иначе
        // он ещё до 30 с отвечал бы «Сервис временно недоступен» (найдено на эмуляторе)
        ref.read(circuitBreakerProvider).recordSuccess();
        unawaited(ref.read(syncEngineProvider).sync(reason: 'network', now: true));
      });
      m.start();
    }, fireImmediately: true);
    // пока передний план синхронизирует, фоновая задача молчит (общий refresh)
    ref.listenManual(syncEngineProvider, (_, e) {
      unawaited(_reports?.cancel());
      _reports = e.reports.listen((_) => unawaited(markForeground(ref.read(sharedPrefsProvider))));
    }, fireImmediately: true);
    unawaited(markForeground(ref.read(sharedPrefsProvider)));
    // п. 2: полная очистка кеша телеметрии при запуске (после вставки чистятся
    // только затронутые ряды; ряды удалённых/забытых устройств — здесь и в фоне)
    unawaited(ref.read(cloudDeviceStoreProvider).telemetry.prune().catchError((Object _) => 0));
  }

  void _onResume() {
    if (Env.useMock) return;
    unawaited(markForeground(ref.read(sharedPrefsProvider)));
    unawaited(ref.read(networkMonitorProvider).check());
  }

  @override
  void dispose() {
    _life.dispose();
    unawaited(_online?.cancel());
    unawaited(_reports?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
