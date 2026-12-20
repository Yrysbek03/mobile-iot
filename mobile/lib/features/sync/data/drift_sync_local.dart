import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:drift/drift.dart';

import '../../../core/db/app_database.dart';
import '../../devices/data/dto/device_dto.dart';
import '../../devices/data/mappers/device_mapper.dart';
import '../../notifications/data/alert_store.dart';
import '../../notifications/domain/app_alert.dart';
import '../domain/conflicts.dart';
import 'drift_device_store.dart';
import 'sync_engine.dart';

/// Локальная сторона [SyncEngine] на drift: курсор, устройства (через
/// [DriftDeviceStore] — та же БД, которую читает UI), digital twin, алерты.
class DriftSyncLocal implements SyncLocal {
  DriftSyncLocal(this._db, this._devices, {this.mapper = const DeviceMapper()});

  final AppDatabase _db;
  final DriftDeviceStore _devices;
  final DeviceMapper mapper;

  static const _key = 'pull';

  @override
  Future<String?> cursor() async =>
      (await (_db.select(_db.syncState)..where((r) => r.key.equals(_key))).getSingleOrNull())?.cursor;

  @override
  Future<void> saveCursor(String cursor) => _db.into(_db.syncState).insertOnConflictUpdate(
      SyncStateCompanion(key: const Value(_key), cursor: Value(cursor)));

  /// Сбросить курсор: следующая синхронизация — полная (смена пользователя,
  /// 422 bad_cursor).
  Future<void> resetCursor() => (_db.delete(_db.syncState)..where((r) => r.key.equals(_key))).go();

  @override
  Future<void> applyDevices(List<Map<String, dynamic>> devices,
      {required bool full, required Set<String> keepNameFor}) async {
    final now = clock.now();
    final mapped = [
      for (final j in devices)
        mapper.toDomain(DeviceDto.fromJson(normalizeDeviceJson(j)), now: now),
    ];
    _devices.mergeFromServer(mapped, full: full, keepNameFor: keepNameFor);
    await _devices.flush();
    // digital twin: desired/reported с версией — база для офлайн-правок
    await _db.batch((b) {
      for (final j in devices) {
        final key = '${j['device_key'] ?? j['id']}';
        final desired = j['config_desired'] is Map ? j['config_desired'] as Map : const {};
        final reported = j['config_reported'] is Map ? j['config_reported'] as Map : const {};
        b.insert(
          _db.deviceConfig,
          DeviceConfigCompanion(
            deviceId: Value(key),
            desiredJson: Value(jsonEncode(desired)),
            reportedJson: Value(jsonEncode(reported)),
            version: Value((desired['version'] as num?)?.toInt() ?? 0),
            updatedAtMs: Value(now.millisecondsSinceEpoch),
          ),
          onConflict: DoUpdate((_) => DeviceConfigCompanion(
                desiredJson: Value(jsonEncode(desired)),
                reportedJson: Value(jsonEncode(reported)),
                version: Value((desired['version'] as num?)?.toInt() ?? 0),
                updatedAtMs: Value(now.millisecondsSinceEpoch),
              )),
        );
      }
    });
  }

  @override
  Future<void> applyAlerts(List<Map<String, dynamic>> alerts) async {
    for (final j in alerts) {
      try {
        await _db.upsert(AppAlert.fromApi(j), 'sync');
      } catch (_) {/* битый алерт не ломает синхронизацию */}
    }
  }

  @override
  Future<void> applyConfigState(String deviceId, Map<String, dynamic> state) async {
    final desired = state['desired'] is Map ? state['desired'] as Map : const {};
    final reported = state['reported'] is Map ? state['reported'] as Map : const {};
    final now = clock.now().millisecondsSinceEpoch;
    await _db.into(_db.deviceConfig).insertOnConflictUpdate(DeviceConfigCompanion(
          deviceId: Value(deviceId),
          desiredJson: Value(jsonEncode(desired)),
          reportedJson: Value(jsonEncode(reported)),
          version: Value((desired['version'] as num?)?.toInt() ?? 0),
          updatedAtMs: Value(now),
        ));
    final name = state['name'];
    final cur = _devices.current(deviceId);
    if (name is String && cur != null && cur.name != name) _devices.upsert(cur.copyWith(name: name));
  }

  @override
  Future<Map<String, Object?>> desiredOf(String deviceId) async {
    final row = await (_db.select(_db.deviceConfig)..where((r) => r.deviceId.equals(deviceId)))
        .getSingleOrNull();
    if (row == null) return {};
    return Map<String, Object?>.from(jsonDecode(row.desiredJson) as Map);
  }

  @override
  Future<void> saveConflict(ConfigConflict? conflict, {required String deviceId}) async {
    final now = clock.now().millisecondsSinceEpoch;
    await _db.into(_db.deviceConfig).insert(
          DeviceConfigCompanion.insert(
            deviceId: deviceId,
            conflictJson: Value(conflict == null ? null : jsonEncode(conflict.toJson())),
            updatedAtMs: now,
          ),
          onConflict: DoUpdate((_) => DeviceConfigCompanion(
                conflictJson: Value(conflict == null ? null : jsonEncode(conflict.toJson())),
                updatedAtMs: Value(now),
              )),
        );
  }

  @override
  Future<ConfigConflict?> conflictOf(String deviceId) async {
    final row = await (_db.select(_db.deviceConfig)..where((r) => r.deviceId.equals(deviceId)))
        .getSingleOrNull();
    final j = row?.conflictJson;
    return j == null ? null : ConfigConflict.fromJson(Map<String, Object?>.from(jsonDecode(j) as Map));
  }

  /// Конфликт устройства для UI (этап 2: диалог выбора).
  Stream<ConfigConflict?> watchConflict(String deviceId) =>
      (_db.select(_db.deviceConfig)..where((r) => r.deviceId.equals(deviceId)))
          .watchSingleOrNull()
          .map((r) => r?.conflictJson == null
              ? null
              : ConfigConflict.fromJson(Map<String, Object?>.from(jsonDecode(r!.conflictJson!) as Map)));

  /// Время последней успешной синхронизации — «обновлено X назад».
  Stream<DateTime?> watchLastSync() =>
      (_db.select(_db.syncState)..where((r) => r.key.equals(_key))).watchSingleOrNull().map((r) =>
          r?.lastSyncAtMs == null ? null : DateTime.fromMillisecondsSinceEpoch(r!.lastSyncAtMs!, isUtc: true));

  /// Digital twin из кеша — экран настроек без сети.
  Future<({Map<String, dynamic> desired, Map<String, dynamic> reported})?> cachedConfig(String deviceId) async {
    final row = await (_db.select(_db.deviceConfig)..where((r) => r.deviceId.equals(deviceId)))
        .getSingleOrNull();
    if (row == null) return null;
    return (
      desired: Map<String, dynamic>.from(jsonDecode(row.desiredJson) as Map),
      reported: Map<String, dynamic>.from(jsonDecode(row.reportedJson) as Map),
    );
  }

  @override
  Future<void> recordResult({required DateTime at, String? error}) {
    if (error == null) _devices.markFresh(at);
    return _db.into(_db.syncState).insertOnConflictUpdate(SyncStateCompanion(
            key: const Value(_key),
            lastAttemptAtMs: Value(at.millisecondsSinceEpoch),
            lastError: Value(error),
            lastSyncAtMs: error == null ? Value(at.millisecondsSinceEpoch) : const Value.absent(),
          ));
  }
}
