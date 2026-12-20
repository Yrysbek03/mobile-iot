import 'dart:async';

import 'package:mobile/core/db/app_database.dart';
import 'package:mobile/core/errors/app_failure.dart';
import 'package:mobile/features/sync/data/drift_device_store.dart';
import 'package:mobile/features/sync/data/drift_sync_local.dart';
import 'package:mobile/features/sync/data/outbox_store.dart';
import 'package:mobile/features/sync/data/sync_api.dart';
import 'package:mobile/features/sync/data/sync_engine.dart';
import 'package:mobile/features/sync/domain/sync_errors.dart';

/// Фейковый backend синхронизации: журнал вызовов + программируемые ответы.
class FakeSyncRemote implements SyncRemote {
  final List<String> calls = [];
  final List<Map<String, Object?>> commandBodies = [];
  final List<Map<String, Object?>> configBodies = [];

  /// Ответ на POST команды; бросить AppFailure — ошибка.
  Map<String, dynamic> Function(String deviceId, Map<String, Object?> body) onCommand =
      (d, b) => {'command_id': b['command_id'], 'status': 'pending'};
  Map<String, dynamic> Function(String deviceId, Map<String, Object?> body) onConfig =
      (d, b) => {'name': d, 'desired': {'version': 1}, 'reported': {}};

  /// Страницы pull по очереди; когда кончились — пустая страница.
  final List<SyncPage> pages = [];
  Object? pullError;
  final List<String?> pullCursors = [];

  /// Задержать ответ на команду (запрос «висит» на мёртвом соединении).
  Completer<void>? holdCommand;

  @override
  Future<Map<String, dynamic>> postCommand(String deviceId, Map<String, Object?> body) async {
    calls.add('push:${body['command_id']}');
    final hold = holdCommand;
    if (hold != null) {
      holdCommand = null;
      await hold.future;
    }
    commandBodies.add(body);
    return onCommand(deviceId, body);
  }

  @override
  Future<Map<String, dynamic>> patchConfig(String deviceId, Map<String, Object?> body) async {
    calls.add('config:$deviceId');
    configBodies.add(body);
    return onConfig(deviceId, body);
  }

  @override
  Future<SyncPage> pull({String? cursor, int limit = 200}) async {
    calls.add('pull');
    pullCursors.add(cursor);
    if (pullError != null) throw pullError!;
    if (pages.isNotEmpty) return pages.removeAt(0);
    return SyncPage(devices: const [], commands: const [], alerts: const [],
        cursor: cursor ?? 'c0', hasMore: false, full: cursor == null);
  }
}

SyncPage page({
  List<Map<String, dynamic>> devices = const [],
  List<Map<String, dynamic>> commands = const [],
  List<Map<String, dynamic>> alerts = const [],
  String cursor = 'c1',
  bool hasMore = false,
}) =>
    SyncPage(devices: devices, commands: commands, alerts: alerts, cursor: cursor, hasMore: hasMore, full: false);

Map<String, dynamic> serverDevice(String key,
        {String? name, bool relay = false, bool online = true, Map<String, dynamic>? desired}) =>
    {
      'id': '00000000-0000-0000-0000-${key.hashCode.abs().toString().padLeft(12, '0').substring(0, 12)}',
      'device_key': key,
      'name': name ?? key,
      'profile': 'env',
      'online': online,
      'relay': relay,
      'last_seen': '2026-12-08T10:00:00Z',
      'config_desired': desired ?? {'version': 1},
      'config_reported': {},
    };

const network = NetworkFailure(debugMessage: 'offline');

/// Собранный стек синхронизации на in-memory drift.
class SyncHarness {
  SyncHarness({RetryPolicy? retry, bool autoSchedule = false}) {
    db = AppDatabase.memory();
    outbox = OutboxStore(db);
    devices = DriftDeviceStore(db, throttleEnabled: false, flushDelay: Duration.zero);
    local = DriftSyncLocal(db, devices);
    engine = SyncEngine(remote: remote, outbox: outbox, local: local, retry: retry, autoSchedule: autoSchedule);
  }

  final remote = FakeSyncRemote();
  late final AppDatabase db;
  late final OutboxStore outbox;
  late final DriftDeviceStore devices;
  late final DriftSyncLocal local;
  late final SyncEngine engine;

  Future<void> dispose() async {
    await engine.dispose();
    await devices.dispose();
    await db.close();
  }
}
