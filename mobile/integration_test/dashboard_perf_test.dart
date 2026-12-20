// Lab 12, шаг 13b: frame timings дашборда «до/после watch()».
//
// «До» — Lab 3–11: список живёт в памяти (LiveDeviceStore), UI получает
// снимки из BehaviorSubject. «После» — Lab 12: те же события пишутся в drift
// (DriftDeviceStore, файл SQLite), UI читает `watch()` запроса.
// Нагрузка одинаковая и детерминированная: 20 устройств × 3 метрики, каждое
// устройство раз в 500 мс (120 событий/с — в 12 раз плотнее стенда), плюс
// прокрутка списка вниз-вверх. Остальной UI тот же (DeviceListScreen).
//
// Запуск (только profile, не debug — типичная ошибка №9):
//   ./run.sh frame-bench
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mobile/core/db/app_database.dart';
import 'package:mobile/core/di/providers.dart';
import 'package:mobile/core/theme/app_theme.dart';
import 'package:mobile/features/auth/domain/auth_entities.dart';
import 'package:mobile/features/devices/data/device_store.dart';
import 'package:mobile/features/devices/data/live_device_store.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/domain/repositories/device_repository.dart';
import 'package:mobile/features/devices/domain/repositories/realtime_source.dart';
import 'package:mobile/features/devices/presentation/screens/device_list_screen.dart';
import 'package:mobile/features/provisioning/presentation/provisioning_controller.dart';
import 'package:mobile/features/sync/data/drift_device_store.dart';
import 'package:mobile/features/sync/data/network_monitor.dart';
import 'package:mobile/features/sync/presentation/sync_providers.dart';
import 'package:path_provider/path_provider.dart';

const devices = 20;
const metrics = ['temperature', 'humidity', 'illuminance'];
const units = ['°C', '%', 'лк'];
const period = Duration(milliseconds: 500);
const runFor = Duration(seconds: 20);

/// Репозиторий-обёртка: экран видит только store.watch().
class _BenchRepo implements DeviceRepository {
  _BenchRepo(this.store);
  final DeviceStore store;
  @override
  Stream<DevicesSnapshot> watchDevices() => store.watch();
  @override
  Future<void> refresh() async {}
  @override
  Stream<Device> watchDevice(String id) => store.watchOne(id);
  @override
  Stream<TelemetryPoint> watchTelemetry(String deviceId) => store.points(deviceId);
  @override
  Stream<CommandUpdate> sendCommand(DeviceCommand command) => const Stream.empty();
  @override
  Future<void> dispose() async {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

List<Device> seed() => [
      for (var i = 0; i < devices; i++)
        Device(
          id: 'dev-${i.toString().padLeft(3, '0')}',
          name: 'dev-${i.toString().padLeft(3, '0')}',
          type: DeviceType.climate,
          status: DeviceStatus.online,
          lastSeen: DateTime.now().toUtc(),
          readings: {
            for (var m = 0; m < metrics.length; m++)
              metrics[m]: MetricReading(metric: metrics[m], value: 20.0 + m, unit: units[m]),
          },
          actuatorOn: false,
        ),
    ];

Future<void> runScenario(WidgetTester t, IntegrationTestWidgetsFlutterBinding b, String key, DeviceStore store) async {
  store.replaceAll(seed(), syncedAt: DateTime.now().toUtc());
  await t.pumpWidget(ProviderScope(
    key: UniqueKey(),
    overrides: [
      currentUserProvider.overrideWithValue(const User(id: 'u1', email: 'bench@test', role: UserRole.owner)),
      deviceRepositoryProvider.overrideWithValue(_BenchRepo(store)),
      realtimeSourceProvider.overrideWithValue(null),
      pendingProvisioningProvider.overrideWith((ref) async => null),
      networkStateProvider.overrideWith((ref) => Stream.value(NetworkState.online)),
      latestOutboxProvider.overrideWith((ref, id) => Stream.value(null)),
      outboxPendingCountProvider.overrideWith((ref) => Stream.value(0)),
      lastSyncProvider.overrideWith((ref) => Stream.value(DateTime.now())),
      clockTickProvider.overrideWith((ref) => const Stream.empty()),
    ],
    child: MaterialApp(theme: AppTheme.light(), home: const DeviceListScreen()),
  ));
  await t.pumpAndSettle(const Duration(milliseconds: 100), EnginePhase.sendSemanticsUpdate, const Duration(seconds: 10))
      .catchError((_) => 0);

  final rnd = Random(42);
  var events = 0;
  final timers = <Timer>[
    for (var d = 0; d < devices; d++)
      Timer.periodic(period, (_) {
        final id = 'dev-${d.toString().padLeft(3, '0')}';
        for (var m = 0; m < metrics.length; m++) {
          store.apply(TelemetryEvent(TelemetryPoint(
            deviceId: id,
            metric: metrics[m],
            value: 20 + m + rnd.nextDouble() * 5,
            unit: units[m],
            ts: DateTime.now().toUtc(),
          )));
          events++;
        }
      }),
  ];
  final list = find.byType(Scrollable).last;
  await b.watchPerformance(() async {
    final end = DateTime.now().add(runFor);
    var down = true;
    while (DateTime.now().isBefore(end)) {
      await t.fling(list, Offset(0, down ? -600 : 600), 1500);
      for (var i = 0; i < 40; i++) {
        await t.pump(const Duration(milliseconds: 16));
      }
      down = !down;
    }
  }, reportKey: key);
  for (final x in timers) {
    x.cancel();
  }
  b.reportData![key] = {...(b.reportData![key] as Map), 'events': events};
  // ignore: avoid_print
  print('$key: событий $events за ${runFor.inSeconds} с');
  await t.pumpWidget(const SizedBox());
}

void main() {
  final b = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  b.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('до: LiveDeviceStore (память)', (t) async {
    final store = LiveDeviceStore();
    await runScenario(t, b, 'before_memory', store);
    await store.dispose();
  });

  testWidgets('после: DriftDeviceStore (drift watch, файл SQLite)', (t) async {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/bench_${DateTime.now().millisecondsSinceEpoch}.sqlite');
    final db = AppDatabase.file(file);
    final store = DriftDeviceStore(db);
    await store.ready;
    await runScenario(t, b, 'after_drift_watch', store);
    await store.dispose();
    await db.close();
    // ignore: avoid_print
    print('размер файла БД после прогона: ${file.existsSync() ? file.lengthSync() : 0} байт');
  });
}
