import 'dart:io';
import 'dart:ui';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../../../core/config/env.dart';
import '../../../core/db/app_database.dart';
import '../../../core/network/interceptors.dart';
import '../../../core/security/pins.dart';
import '../../../core/security/tls_pinning.dart';
import '../../auth/data/auth_remote_datasource.dart';
import '../../auth/data/token_store.dart';
import 'drift_device_store.dart';
import 'drift_sync_local.dart';
import 'outbox_store.dart';
import 'sync_api.dart';
import 'sync_engine.dart';

/// Lab 12, п. 6: фоновая синхронизация раз в 15 минут.
///
/// 15 мин — минимальный период PeriodicWorkRequest в Android: чаще система
/// не запустит, а JobScheduler всё равно объединяет задачи в окна Doze.
/// Чаще и не нужно: команды живут 30 с…10 мин — фон их уже не спасёт, он нужен,
/// чтобы конфигурация и переименования ушли, а кеш был свежим к открытию.
/// Ограничение: только при подключённой сети (NetworkType.connected).
const backgroundSyncTask = 'miot.sync';
const backgroundSyncUniqueName = 'miot-periodic-sync';
const backgroundSyncPeriod = Duration(minutes: 15);

/// Ключ «приложение на экране недавно»: фон не синхронизирует, пока
/// работает передний план (два refresh одновременно = reuse detection на
/// сервере отзовёт всю сессию, Lab 5).
const fgHeartbeatKey = 'sync.fg_heartbeat_ms';
const fgQuietPeriod = Duration(minutes: 5);

Future<void> registerBackgroundSync() async {
  if (kIsWeb || !Platform.isAndroid || Env.useMock) return;
  await Workmanager().initialize(backgroundSyncDispatcher);
  await Workmanager().registerPeriodicTask(
    backgroundSyncUniqueName,
    backgroundSyncTask,
    frequency: backgroundSyncPeriod,
    constraints: Constraints(networkType: NetworkType.connected),
    existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
  );
}

/// Передний план отмечается при resumed и каждой синхронизации.
Future<void> markForeground(SharedPreferences prefs) =>
    prefs.setInt(fgHeartbeatKey, clock.now().millisecondsSinceEpoch);

@pragma('vm:entry-point')
void backgroundSyncDispatcher() {
  Workmanager().executeTask((task, _) async {
    DartPluginRegistrant.ensureInitialized();
    try {
      final r = await runBackgroundSync();
      debugPrint('BG-SYNC $r');
    } catch (e) {
      debugPrint('BG-SYNC error $e');
    }
    return true; // периодическая задача продолжится в любом случае
  });
}

/// Один проход в фоновом изоляте: своё подключение к БД, свой Dio.
Future<String> runBackgroundSync() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final hb = prefs.getInt(fgHeartbeatKey);
  if (hb != null && clock.now().millisecondsSinceEpoch - hb < fgQuietPeriod.inMilliseconds) {
    return 'skip: приложение активно';
  }
  final tokens = TokenStore(FlutterSecureKeyValue());
  final rt = await tokens.readRefresh();
  if (rt == null) return 'skip: нет сессии';

  final pinning = Env.tlsApi
      ? PinningPolicy(pins: apiPins, hosts: {Uri.parse(Env.apiBaseUrl).host})
      : null;
  final base = Env.apiBaseUrl + Env.apiPrefix;
  final pair = await AuthRemoteDataSource(createDio(baseUrl: base, adapter: pinning?.adapter())).refresh(rt);
  await tokens.saveTokens(access: pair.access, refresh: pair.refresh);

  final dio = createDio(baseUrl: base, adapter: pinning?.adapter());
  dio.options.headers['Authorization'] = 'Bearer ${pair.access}';

  final db = AppDatabase.open();
  final store = DriftDeviceStore(db, throttleEnabled: false, flushDelay: Duration.zero);
  final engine = SyncEngine(
    remote: SyncApi(dio),
    outbox: OutboxStore(db),
    local: DriftSyncLocal(db, store),
    autoSchedule: false,
  );
  try {
    final report = await engine.sync(reason: 'workmanager');
    final pruned = await store.telemetry.prune(); // п. 2: лимит кеша и в фоне
    return '$report pruned=$pruned';
  } finally {
    await engine.dispose();
    await store.dispose();
    await db.close();
  }
}
