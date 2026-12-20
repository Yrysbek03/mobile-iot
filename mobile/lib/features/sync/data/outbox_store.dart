import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:drift/drift.dart';

import '../../../core/db/app_database.dart';
import '../domain/outbox.dart';

/// Lab 12: хранилище offline-очереди в drift (`command_outbox`).
/// Переживает перезапуск приложения: команда, нажатая офлайн, уйдёт и после
/// того, как систему убила процесс.
class OutboxStore {
  OutboxStore(this._db);

  final AppDatabase _db;

  $CommandOutboxTable get _t => _db.commandOutbox;

  static final _pending = [
    OutboxStatus.queued.name,
    OutboxStatus.sending.name,
    OutboxStatus.sent.name,
  ];

  Future<OutboxEntry> enqueueCommand({
    required String commandId,
    required String deviceId,
    required String type,
    required Map<String, Object?> params,
    DateTime? createdAt,
    Duration? ttl,
  }) {
    final at = (createdAt ?? clock.now()).toUtc();
    final life = ttl ?? commandTtl(type);
    return _insert(
      id: commandId,
      kind: OutboxKind.command,
      deviceId: deviceId,
      type: type,
      payload: {'params': params},
      createdAt: at,
      expiresAt: life == null ? null : at.add(life),
    );
  }

  /// Изменение конфигурации/имени. TTL нет — это состояние, а не действие.
  Future<OutboxEntry> enqueueConfig({
    required String entryId,
    required String deviceId,
    required Map<String, Object?> payload,
    DateTime? createdAt,
  }) =>
      _insert(
        id: entryId,
        kind: OutboxKind.config,
        deviceId: deviceId,
        type: 'config',
        payload: payload,
        createdAt: (createdAt ?? clock.now()).toUtc(),
      );

  Future<OutboxEntry> _insert({
    required String id,
    required OutboxKind kind,
    required String deviceId,
    required String type,
    required Map<String, Object?> payload,
    required DateTime createdAt,
    DateTime? expiresAt,
  }) =>
      _db.transaction(() async {
        final maxSeq = _t.seq.max();
        final row = await (_db.selectOnly(_t)..addColumns([maxSeq])).getSingle();
        final entry = OutboxEntry(
          id: id,
          seq: (row.read(maxSeq) ?? 0) + 1,
          kind: kind,
          deviceId: deviceId,
          type: type,
          payload: payload,
          createdAt: createdAt,
          expiresAt: expiresAt,
        );
        await _db.into(_t).insert(_toRow(entry));
        return entry;
      });

  /// Незавершённые записи по порядку создания (порядок отправки).
  Future<List<OutboxEntry>> pending() async {
    final rows = await (_db.select(_t)
          ..where((r) => r.status.isIn(_pending))
          ..orderBy([(r) => OrderingTerm.asc(r.seq)]))
        .get();
    return rows.map(_fromRow).toList();
  }

  Future<OutboxEntry?> byId(String id) async {
    final row = await (_db.select(_t)..where((r) => r.entryId.equals(id))).getSingleOrNull();
    return row == null ? null : _fromRow(row);
  }

  Future<void> save(OutboxEntry e) => _db.into(_t).insertOnConflictUpdate(_toRow(e));

  /// Отмена пользователем: только пока запись не ушла (queued) или ждёт
  /// решения конфликта. Возвращает false, если отменять уже поздно.
  Future<bool> cancel(String id) => _db.transaction(() async {
        final e = await byId(id);
        if (e == null || !canTransition(e.status, OutboxStatus.cancelled)) return false;
        await save(e.moveTo(OutboxStatus.cancelled, at: clock.now().toUtc()));
        return true;
      });

  /// После аварийного завершения запись могла остаться в sending: ответ
  /// неизвестен, но повтор безопасен (command_id — ключ идемпотентности).
  Future<int> recoverInterrupted() => _db.transaction(() async {
        final rows = await (_db.select(_t)
              ..where((r) => r.status.equals(OutboxStatus.sending.name)))
            .get();
        final now = clock.now().toUtc();
        for (final r in rows) {
          await save(_fromRow(r).moveTo(OutboxStatus.queued, at: now, nextAttemptAt: now));
        }
        return rows.length;
      });

  /// Все записи (новые сверху) — экран «Очередь».
  Stream<List<OutboxEntry>> watchAll({bool includeTerminal = true, int limit = 200}) {
    final q = _db.select(_t)
      ..orderBy([(r) => OrderingTerm.desc(r.seq)])
      ..limit(limit);
    if (!includeTerminal) q.where((r) => r.status.isIn([..._pending, OutboxStatus.conflict.name]));
    return q.watch().map((rows) => rows.map(_fromRow).toList());
  }

  /// Последняя запись по устройству — статус на карточке.
  Stream<OutboxEntry?> watchLatestForDevice(String deviceId) => (_db.select(_t)
        ..where((r) => r.deviceId.equals(deviceId))
        ..orderBy([(r) => OrderingTerm.desc(r.seq)])
        ..limit(1))
      .watchSingleOrNull()
      .map((r) => r == null ? null : _fromRow(r));

  Stream<OutboxEntry?> watchEntry(String id) => (_db.select(_t)
        ..where((r) => r.entryId.equals(id)))
      .watchSingleOrNull()
      .map((r) => r == null ? null : _fromRow(r));

  /// Число записей, ещё не дошедших до сервера (бейдж «Очередь»).
  Stream<int> watchPendingCount() {
    final c = _t.entryId.count();
    return (_db.selectOnly(_t)
          ..addColumns([c])
          ..where(_t.status.isIn([OutboxStatus.queued.name, OutboxStatus.sending.name])))
        .watchSingle()
        .map((r) => r.read(c) ?? 0);
  }

  /// Завершённые записи старше [olderThan] — история очереди не растёт бесконечно.
  Future<int> purgeTerminal(DateTime olderThan) => (_db.delete(_t)
        ..where((r) =>
            r.status.isIn([
              OutboxStatus.confirmed.name,
              OutboxStatus.failed.name,
              OutboxStatus.expired.name,
              OutboxStatus.cancelled.name,
            ]) &
            r.updatedAtMs.isSmallerThanValue(olderThan.millisecondsSinceEpoch)))
      .go();

  // ------------------------------------------------------------ mapping

  static OutboxRow _toRow(OutboxEntry e) => OutboxRow(
        entryId: e.id,
        seq: e.seq,
        kind: e.kind.name,
        deviceId: e.deviceId,
        type: e.type,
        payloadJson: jsonEncode(e.payload),
        createdAtMs: e.createdAt.millisecondsSinceEpoch,
        expiresAtMs: e.expiresAt?.millisecondsSinceEpoch,
        status: e.status.name,
        attempts: e.attempts,
        nextAttemptAtMs: e.nextAttemptAt.millisecondsSinceEpoch,
        lastError: e.lastError,
        updatedAtMs: e.updatedAt.millisecondsSinceEpoch,
      );

  static DateTime _ts(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);

  static OutboxEntry _fromRow(OutboxRow r) => OutboxEntry(
        id: r.entryId,
        seq: r.seq,
        kind: OutboxKind.parse(r.kind),
        deviceId: r.deviceId,
        type: r.type,
        payload: Map<String, Object?>.from(jsonDecode(r.payloadJson) as Map),
        createdAt: _ts(r.createdAtMs),
        expiresAt: r.expiresAtMs == null ? null : _ts(r.expiresAtMs!),
        status: OutboxStatus.parse(r.status),
        attempts: r.attempts,
        nextAttemptAt: _ts(r.nextAttemptAtMs),
        lastError: r.lastError,
        updatedAt: _ts(r.updatedAtMs),
      );
}
