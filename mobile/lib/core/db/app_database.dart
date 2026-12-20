import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart' show Database;

part 'app_database.g.dart';

/// Полученные алерты (Lab 11, п. 4) — таблица схемы v1. Пишет и
/// background-изолят FCM (своё подключение), и UI, и pull синхронизации.
@DataClassName('StoredAlert')
class ReceivedAlerts extends Table {
  /// dedup_key — повтор события обновляет строку, а не добавляет новую
  TextColumn get dedupKey => text()();
  IntColumn get alertId => integer()();
  TextColumn get type => text()();
  TextColumn get level => text()();
  TextColumn get channel => text()();
  TextColumn get title => text()();
  TextColumn get body => text()();
  TextColumn get deviceId => text()();
  IntColumn get notificationId => integer()();
  IntColumn get count => integer().withDefault(const Constant(1))();
  TextColumn get state => text().withDefault(const Constant('active'))();
  IntColumn get tsMs => integer()();

  /// Откуда пришло: fcm-fg | fcm-bg | ws | sync.
  TextColumn get source => text()();
  IntColumn get receivedAtMs => integer()();

  @override
  Set<Column<Object>> get primaryKey => {dedupKey};
}

// ============================================================ Lab 12 (v2)

/// Снимок устройств — то, что UI показывает онлайн, офлайн и при холодном старте.
/// [scope]: `cloud` (backend) или `ble` (режим «Локально», Lab 8) — разные
/// наборы устройств не смешиваются.
@DataClassName('CachedDeviceRow')
class CachedDevices extends Table {
  TextColumn get scope => text()();

  /// id в приложении = device_key (dev-000, p-xxxx).
  TextColumn get id => text()();
  TextColumn get serverId => text().nullable()();
  TextColumn get name => text()();
  TextColumn get type => text()();
  TextColumn get status => text()();
  IntColumn get lastSeenMs => integer().nullable()();
  BoolColumn get actuatorOn => boolean().nullable()();

  /// Последние показания: {"temperature": {"v": 21.5, "u": "°C", "t": ms}}.
  TextColumn get readingsJson => text().withDefault(const Constant('{}'))();

  /// Порядок прихода с сервера (диагностика); UI сортирует по id = device_key, как список Lab 4.
  IntColumn get position => integer().withDefault(const Constant(0))();
  IntColumn get serverUpdatedAtMs => integer().nullable()();
  IntColumn get nameUpdatedAtMs => integer().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {scope, id};
}

/// Кеш точек телеметрии. PK = дедупликация: точка из буфера устройства,
/// пришедшая повторно или не по порядку, не создаёт дубль.
@DataClassName('CachedPoint')
class TelemetryCache extends Table {
  TextColumn get deviceId => text()();
  TextColumn get metric => text()();
  IntColumn get tsMs => integer()();
  RealColumn get value => real()();
  TextColumn get unit => text().withDefault(const Constant(''))();

  @override
  Set<Column<Object>> get primaryKey => {deviceId, metric, tsMs};
}

/// Очередь намерений пользователя: команды, конфигурация, имя.
/// Индекс (status, seq) — выборка «незавершённые по порядку» при каждом sync.
@DataClassName('OutboxRow')
@TableIndex(name: 'ix_outbox_status_seq', columns: {#status, #seq})
class CommandOutbox extends Table {
  /// Для команды = command_id (ключ идемпотентности на backend).
  TextColumn get entryId => text()();

  /// Монотонный порядок создания (время может совпасть до мс).
  IntColumn get seq => integer()();
  TextColumn get kind => text()(); // command | config
  TextColumn get deviceId => text()();

  /// relay | identify | reboot | config
  TextColumn get type => text()();
  TextColumn get payloadJson => text()();
  IntColumn get createdAtMs => integer()();
  IntColumn get expiresAtMs => integer().nullable()();
  TextColumn get status => text()();
  IntColumn get attempts => integer().withDefault(const Constant(0))();
  IntColumn get nextAttemptAtMs => integer().withDefault(const Constant(0))();
  TextColumn get lastError => text().nullable()();
  IntColumn get updatedAtMs => integer()();

  @override
  Set<Column<Object>> get primaryKey => {entryId};
}

/// Курсор pull и диагностика последней синхронизации.
@DataClassName('SyncStateRow')
class SyncState extends Table {
  TextColumn get key => text()();
  TextColumn get cursor => text().nullable()();
  IntColumn get lastSyncAtMs => integer().nullable()();
  IntColumn get lastAttemptAtMs => integer().nullable()();
  TextColumn get lastError => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {key};
}

/// Digital twin устройства в кеше: desired/reported с версией и конфликтом.
@DataClassName('DeviceConfigRow')
class DeviceConfig extends Table {
  TextColumn get deviceId => text()();
  TextColumn get desiredJson => text().withDefault(const Constant('{}'))();
  TextColumn get reportedJson => text().withDefault(const Constant('{}'))();
  IntColumn get version => integer().withDefault(const Constant(0))();

  /// {"entry_id","fields":[...],"server":{...},"mine":{...},"version":N}
  TextColumn get conflictJson => text().nullable()();
  IntColumn get updatedAtMs => integer()();

  @override
  Set<Column<Object>> get primaryKey => {deviceId};
}

/// Единая локальная БД приложения.
///
/// Файл исторический — `alerts.sqlite` (Lab 11): в него уже пишет
/// background-изолят FCM, поэтому таблицы Lab 12 добавлены в ТОТ ЖЕ файл
/// миграцией v1 → v2, а не второй БД. Режим WAL + busy_timeout: UI и
/// фоновый изолят пишут одновременно.
@DriftDatabase(tables: [
  ReceivedAlerts,
  CachedDevices,
  TelemetryCache,
  CommandOutbox,
  SyncState,
  DeviceConfig,
])
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  static const fileName = 'alerts.sqlite';

  /// SQLite в фоновом изоляте drift: запросы (полный pull — сотни строк,
  /// ожидание WAL-блокировки у FCM/WorkManager-изолята до busy_timeout)
  /// не блокируют UI-поток. В Lab 11 БД открывалась на главном изоляте —
  /// на эмуляторе это дало ANR при первом входе (Lab 12, этап 2).
  factory AppDatabase.open() => AppDatabase(LazyDatabase(() async {
        final dir = await getApplicationSupportDirectory();
        return NativeDatabase.createInBackground(File(p.join(dir.path, fileName)), setup: _pragmas);
      }));

  factory AppDatabase.file(File file) => AppDatabase(_native(file));

  factory AppDatabase.memory() => AppDatabase(NativeDatabase.memory());

  static NativeDatabase _native(File file) => NativeDatabase(file, setup: _pragmas);

  static void _pragmas(Database db) {
    db.execute('PRAGMA journal_mode=WAL');
    db.execute('PRAGMA busy_timeout=3000');
    // Lab 12, 13a: без лимита WAL после checkpoint не усекается и держит
    // пиковый размер (замер: 6.7 МБ файл+WAL при 2.5 МБ данных) — режем до 1 МБ
    db.execute('PRAGMA journal_size_limit=1048576');
  }

  /// v1 — Lab 11 (только received_alerts), v2 — Lab 12 (offline + sync).
  @override
  int get schemaVersion => 2;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) => m.createAll(),
        onUpgrade: (m, from, to) async {
          // шаги по версиям: установленное приложение могло пропустить несколько
          if (from < 2) {
            await m.createTable(cachedDevices);
            await m.createTable(telemetryCache);
            await m.createTable(commandOutbox);
            await m.createIndex(ixOutboxStatusSeq);
            await m.createTable(syncState);
            await m.createTable(deviceConfig);
          }
        },
        beforeOpen: (details) async {
          await customStatement('PRAGMA foreign_keys = ON');
        },
      );

  /// Logout: данные прежнего пользователя на устройстве не остаются.
  Future<void> clearUserData() => transaction(() async {
        for (final t in allTables) {
          await delete(t).go();
        }
      });

  /// Размер файла БД (+ WAL) в байтах — для экрана диагностики и замеров.
  Future<int> fileSizeBytes() async {
    final rows = await customSelect('SELECT page_count * page_size AS s '
            'FROM pragma_page_count(), pragma_page_size()')
        .get();
    return rows.isEmpty ? 0 : rows.first.read<int>('s');
  }
}
