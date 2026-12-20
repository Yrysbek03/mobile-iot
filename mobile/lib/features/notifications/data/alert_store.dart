import 'package:drift/drift.dart';

import '../../../core/db/app_database.dart';
import '../domain/app_alert.dart';

export '../../../core/db/app_database.dart' show AppDatabase, StoredAlert;

/// Lab 11 → Lab 12: алерты живут в общей [AppDatabase] (тот же файл
/// `alerts.sqlite`, схема v2). Имя сохранено, чтобы код Lab 11 не менялся.
typedef AlertsDatabase = AppDatabase;

/// Операции с полученными алертами (Lab 11, п. 4).
extension AlertStore on AppDatabase {
  Future<void> upsert(AppAlert a, String source) => into(receivedAlerts).insertOnConflictUpdate(
        ReceivedAlertsCompanion.insert(
          dedupKey: a.dedupKey,
          alertId: a.id,
          type: a.type,
          level: a.level.name,
          channel: a.channel.id,
          title: a.title,
          body: a.body,
          deviceId: a.deviceId,
          notificationId: a.notificationId,
          count: Value(a.count),
          state: Value(a.state),
          tsMs: a.ts.millisecondsSinceEpoch,
          source: source,
          receivedAtMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );

  Future<List<AppAlert>> recent({int limit = 100}) async {
    final rows = await (select(receivedAlerts)
          ..orderBy([(t) => OrderingTerm.desc(t.tsMs)])
          ..limit(limit))
        .get();
    return [
      for (final r in rows)
        AppAlert(
          id: r.alertId,
          type: r.type,
          level: AlertLevel.parse(r.level),
          channel: AlertChannel.parse(r.channel),
          title: r.title,
          body: r.body,
          deviceId: r.deviceId,
          dedupKey: r.dedupKey,
          notificationId: r.notificationId,
          ts: DateTime.fromMillisecondsSinceEpoch(r.tsMs),
          count: r.count,
          state: r.state,
        ),
    ];
  }

  Future<Map<String, String>> sources() async =>
      {for (final r in await select(receivedAlerts).get()) r.dedupKey: r.source};

  /// Logout: удалить алерты прежнего пользователя.
  Future<void> clear() => delete(receivedAlerts).go();
}
