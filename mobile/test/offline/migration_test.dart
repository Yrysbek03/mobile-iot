// Lab 12, п. 12 (вопрос защиты 10): обновление приложения со сменой схемы.
// v1 — Lab 11 (alerts.sqlite: только received_alerts), v2 — Lab 12.
// Схемы сохранены в drift_schemas/app/ (drift_dev schema dump), хелперы —
// test/generated_migrations/ (drift_dev schema generate).
import 'package:drift/drift.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/db/app_database.dart';
import 'package:mobile/features/notifications/data/alert_store.dart';

import '../generated_migrations/schema.dart';
import '../generated_migrations/schema_v1.dart' as v1;
import '../generated_migrations/schema_v2.dart' as v2;

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late SchemaVerifier verifier;
  setUpAll(() => verifier = SchemaVerifier(GeneratedHelper()));

  test('v1 → v2: схема после миграции совпадает со свежей v2', () async {
    final connection = await verifier.startAt(1);
    final db = AppDatabase(connection);
    await verifier.migrateAndValidate(db, 2);
    await db.close();
  });

  test('v1 → v2: алерты, полученные в Lab 11, не теряются; новые таблицы работают', () async {
    await verifier.testWithDataIntegrity(
      oldVersion: 1,
      newVersion: 2,
      createOld: v1.DatabaseAtV1.new,
      createNew: v2.DatabaseAtV2.new,
      openTestedDatabase: AppDatabase.new,
      createItems: (b, old) => b.insert(
        old.receivedAlerts,
        v1.ReceivedAlertsCompanion.insert(
          dedupKey: 'threshold:dev-001:temperature',
          alertId: 7,
          type: 'threshold',
          level: 'warning',
          channel: 'alerts_warning',
          title: 'Жарко',
          body: '31 °C',
          deviceId: 'dev-001',
          notificationId: 42,
          tsMs: 1765000000000,
          source: 'fcm-bg',
          receivedAtMs: 1765000000500,
        ),
      ),
      validateItems: (newDb) async {
        final rows = await newDb.select(newDb.receivedAlerts).get();
        expect(rows.single.dedupKey, 'threshold:dev-001:temperature');
        expect(rows.single.source, 'fcm-bg');
        expect(await newDb.select(newDb.commandOutbox).get(), isEmpty);
      },
    );
  });

  test('после миграции код Lab 11 (AlertStore) читает старые алерты', () async {
    final schema = await verifier.schemaAt(1);
    schema.rawDatabase.execute(
        "INSERT INTO received_alerts (dedup_key, alert_id, type, level, channel, title, body, device_id, "
        "notification_id, count, state, ts_ms, source, received_at_ms) VALUES "
        "('k1', 1, 'offline', 'warning', 'alerts_warning', 'Нет связи', 'dev-003', 'dev-003', 5, 1, 'active', "
        "1765000000000, 'ws', 1765000000000)");
    final db = AppDatabase(schema.newConnection());
    final alerts = await db.recent();
    expect(alerts.single.title, 'Нет связи');
    expect(await db.into(db.syncState).insert(SyncStateCompanion.insert(key: 'pull')), greaterThan(0));
    await db.close();
  });
}
