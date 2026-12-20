import 'dart:async';

import 'package:clock/clock.dart';
import 'package:uuid/uuid.dart';

import '../../../core/errors/app_failure.dart';
import '../../../domain/entities/device_command.dart';
import '../domain/conflicts.dart';
import '../domain/outbox.dart';
import '../domain/sync_errors.dart';
import 'outbox_store.dart';
import 'sync_api.dart';

/// Локальная сторона синхронизации (drift-реализация — `DriftSyncLocal`).
abstract interface class SyncLocal {
  Future<String?> cursor();
  Future<void> saveCursor(String cursor);

  /// [full] — полный список тенанта (кого нет — удалён).
  Future<void> applyDevices(List<Map<String, dynamic>> devices,
      {required bool full, required Set<String> keepNameFor});
  Future<void> applyAlerts(List<Map<String, dynamic>> alerts);

  /// Ответ PATCH /config — новая desired-версия.
  Future<void> applyConfigState(String deviceId, Map<String, dynamic> state);

  /// desired из кеша (с `version`) — база для правки офлайн.
  Future<Map<String, Object?>> desiredOf(String deviceId);
  Future<void> saveConflict(ConfigConflict? conflict, {required String deviceId});
  Future<ConfigConflict?> conflictOf(String deviceId);
  Future<void> recordResult({required DateTime at, String? error});
}

/// Итог одного прохода синхронизации.
class SyncReport {
  SyncReport({required this.reason, required this.startedAt});

  final String reason;
  final DateTime startedAt;
  Duration duration = Duration.zero;
  int pushed = 0;
  int confirmed = 0;
  int failed = 0;
  int expired = 0;
  int conflicts = 0;
  int retried = 0;
  int pulledDevices = 0;
  int pulledCommands = 0;
  int pulledAlerts = 0;
  int pages = 0;

  /// Push остановлен (нет сети/401) — pull не выполнялся.
  bool pushStopped = false;

  /// Ошибка pull или причина остановки push.
  Object? error;

  bool get ok => error == null;

  @override
  String toString() => 'SyncReport($reason: push=$pushed confirmed=$confirmed failed=$failed '
      'expired=$expired conflicts=$conflicts retried=$retried pulled=$pulledDevices/'
      '$pulledCommands/$pulledAlerts pages=$pages ${ok ? 'ok' : 'error=$error'} '
      '${duration.inMilliseconds}ms)';
}

/// Lab 12, п. 4–5, 11: offline-очередь и синхронизация.
///
/// Один проход: **push** (outbox по порядку создания, классификация ошибок,
/// backoff) → **pull** (`/sync` по курсору) → просрочка неподтверждённых.
/// Почему именно в таком порядке — docs/architecture/offline-sync.md, п. 1.4.
///
/// Мьютекс: параллельный вызов не запускает второй проход (типичная ошибка №5 —
/// два push отправили бы одну запись дважды), а гарантирует ещё один проход
/// после текущего — изменение, сделанное во время sync, не теряется.
class SyncEngine {
  SyncEngine({
    required SyncRemote remote,
    required OutboxStore outbox,
    required SyncLocal local,
    RetryPolicy? retry,
    this.confirmPoll = const Duration(seconds: 1),
    this.pageLimit = 200,
    this.autoSchedule = true,
  })  : _remote = remote,
        _outbox = outbox,
        _local = local,
        _retry = retry ?? RetryPolicy();

  final SyncRemote _remote;
  final OutboxStore _outbox;
  final SyncLocal _local;
  final RetryPolicy _retry;

  /// Как часто опрашивать pull, пока есть команды в «sent» (ждём ack).
  final Duration confirmPoll;
  final int pageLimit;

  /// Таймер на ближайший next_attempt_at / опрос подтверждений.
  final bool autoSchedule;

  Future<SyncReport>? _running;
  bool _again = false;
  /// Счётчики сигналов «сеть есть»: пришедший ПОСЛЕ начала push (старый
  /// проход ещё висит на мёртвом соединении) заставляет пройти ещё раз.
  int _nowSignals = 0;
  int _nowConsumed = 0;
  bool _disposed = false;
  bool _recovered = false;
  Timer? _timer;
  int _pollFailures = 0;
  SyncReport? lastReport;
  final _reports = StreamController<SyncReport>.broadcast();

  /// Итоги проходов (баннер «обновлено X назад», диагностика).
  Stream<SyncReport> get reports => _reports.stream;
  bool get isRunning => _running != null;

  // ================================================================ очередь

  /// Команда пользователя → outbox. `set_power` приложения = `relay` backend.
  Future<OutboxEntry> enqueueCommand(DeviceCommand c) {
    final (type, params) = wireCommand(c);
    return _outbox.enqueueCommand(
      commandId: c.commandId,
      deviceId: c.deviceId,
      type: type,
      params: params,
      createdAt: c.createdAt,
    );
  }

  static (String, Map<String, Object?>) wireCommand(DeviceCommand c) => switch (c.name) {
        'set_power' || 'relay' => ('relay', {'on': c.params['on'] == true}),
        _ => (c.name, Map<String, Object?>.from(c.params)),
      };

  /// Правка конфигурации/имени офлайн. База (версия и значения, которые видит
  /// пользователь) берётся из кеша — по ней сервер найдёт конфликт.
  Future<OutboxEntry> queueConfigChange(
    String deviceId, {
    Map<String, Object?> changes = const {},
    List<String> clear = const [],
    String? name,
    int? baseVersion,
    Map<String, Object?>? base,
  }) async {
    final desired = await _local.desiredOf(deviceId);
    final keys = {...changes.keys, ...clear};
    final now = clock.now().toUtc();
    return _outbox.enqueueConfig(
      entryId: const Uuid().v4(),
      deviceId: deviceId,
      createdAt: now,
      payload: {
        'changes': changes,
        if (clear.isNotEmpty) 'clear': clear,
        if (keys.isNotEmpty) 'base_version': baseVersion ?? (desired['version'] as num?)?.toInt() ?? 0,
        if (keys.isNotEmpty) 'base': base ?? {for (final k in keys) k: desired[k]},
        'name': ?name,
        if (name != null) 'name_changed_at': now.toIso8601String(),
      },
    );
  }

  /// Решение пользователя по конфликту конфигурации.
  /// [keepMine]: отправить своё ещё раз от версии сервера (пройдёт);
  /// иначе — принять значение сервера (запись отменяется).
  Future<OutboxEntry?> resolveConflict(String deviceId, {required bool keepMine}) async {
    final c = await _local.conflictOf(deviceId);
    if (c == null) return null;
    final entry = await _outbox.byId(c.entryId);
    if (entry != null && entry.status == OutboxStatus.conflict) {
      await _outbox.save(entry.moveTo(OutboxStatus.cancelled, at: clock.now().toUtc()));
    }
    await _local.saveConflict(null, deviceId: deviceId);
    if (!keepMine) return null;
    final next = await queueConfigChange(
      deviceId,
      changes: {for (final f in c.fields) f: c.mine[f]},
      baseVersion: c.serverVersion,
      base: {for (final f in c.fields) f: c.server[f]},
    );
    unawaited(sync(reason: 'conflict'));
    return next;
  }

  Future<bool> cancel(String entryId) => _outbox.cancel(entryId);

  /// «Повторить» для просроченной/неудачной команды (п. 11): НОВАЯ запись с
  /// новым command_id и новым сроком — старая остаётся в истории как была.
  /// Повтор с тем же id сервер принял бы за дубль (идемпотентность).
  Future<OutboxEntry?> retry(String entryId) async {
    final e = await _outbox.byId(entryId);
    if (e == null || e.kind != OutboxKind.command) return null;
    if (e.status != OutboxStatus.expired && e.status != OutboxStatus.failed) return null;
    final next = await _outbox.enqueueCommand(
      commandId: const Uuid().v4(),
      deviceId: e.deviceId,
      type: e.type,
      params: Map<String, Object?>.from(e.payload['params'] as Map? ?? const {}),
      createdAt: clock.now().toUtc(),
    );
    unawaited(sync(reason: 'retry'));
    return next;
  }

  /// Запись очереди (для кнопки команды и статуса на карточке).
  Stream<OutboxEntry?> watchEntry(String id) => _outbox.watchEntry(id);
  Stream<OutboxEntry?> watchLatestForDevice(String deviceId) => _outbox.watchLatestForDevice(deviceId);
  Stream<List<OutboxEntry>> watchQueue({bool includeTerminal = true}) =>
      _outbox.watchAll(includeTerminal: includeTerminal);
  Stream<int> watchPendingCount() => _outbox.watchPendingCount();

  // ================================================================ sync

  /// [now]: не ждать backoff — сеть только что появилась (connectivity +
  /// `/healthz`) или пользователь сам потянул «обновить». Backoff нужен, пока
  /// мы не знаем, что сеть есть; когда знаем — ожидание только задерживает.
  Future<SyncReport> sync({String reason = 'manual', bool now = false}) {
    if (now) _nowSignals++;
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    final f = _loop(reason);
    _running = f;
    return f.whenComplete(() => _running = null);
  }

  Future<SyncReport> _loop(String reason) async {
    SyncReport report;
    do {
      _again = false;
      report = await _runOnce(reason);
      reason = 'again';
      // сеть упала посреди прохода — повтор только если пришёл свежий сигнал
      // «сеть есть» (now: true), иначе ждём backoff
    } while (_again && !_disposed && (!report.pushStopped || _nowSignals > _nowConsumed));
    return report;
  }

  Future<SyncReport> _runOnce(String reason) async {
    final report = SyncReport(reason: reason, startedAt: clock.now().toUtc());
    final sw = Stopwatch()..start();
    _timer?.cancel();
    if (!_recovered) {
      _recovered = true;
      await _outbox.recoverInterrupted();
    }
    try {
      await _push(report);
      if (!report.pushStopped) await _pull(report);
      await _expireUnconfirmed(report);
    } catch (e) {
      report.error = e;
    }
    report.duration = sw.elapsed;
    await _local.recordResult(
        at: clock.now().toUtc(), error: report.error == null ? null : asFailure(report.error!).userMessage);
    lastReport = report;
    if (!_reports.isClosed) _reports.add(report);
    await _schedule();
    return report;
  }

  // ---------------------------------------------------------------- push

  Future<void> _push(SyncReport report) async {
    final force = _nowSignals > _nowConsumed;
    _nowConsumed = _nowSignals;
    final blocked = <String>{}; // устройства, у которых более ранняя запись ждёт
    for (var e in await _outbox.pending()) {
      if (_disposed) return;
      if (e.status == OutboxStatus.sent) continue; // ждёт подтверждения в pull
      final now = clock.now().toUtc();
      if (e.isExpiredAt(now)) {
        await _outbox.save(e.moveTo(OutboxStatus.expired, at: now, lastError: 'Срок команды истёк до отправки'));
        report.expired++;
        continue;
      }
      if (blocked.contains(e.deviceId)) continue;
      if (!force && !e.isDueAt(now)) {
        blocked.add(e.deviceId); // порядок команд одного устройства сохраняется
        continue;
      }
      e = e.moveTo(OutboxStatus.sending, at: now);
      await _outbox.save(e);
      try {
        if (e.kind == OutboxKind.command) {
          final res = await _remote.postCommand(e.deviceId, _commandBody(e, clock.now().toUtc()));
          e = e.moveTo(OutboxStatus.sent, at: clock.now().toUtc(), clearError: true);
          e = _applyCommandStatus(e, res) ?? e;
        } else {
          final res = await _remote.patchConfig(e.deviceId, _configBody(e));
          await _local.applyConfigState(e.deviceId, res);
          e = e
              .moveTo(OutboxStatus.sent, at: clock.now().toUtc(), clearError: true)
              .moveTo(OutboxStatus.confirmed, at: clock.now().toUtc());
        }
        await _outbox.save(e);
        report.pushed++;
        if (e.status == OutboxStatus.confirmed) report.confirmed++;
      } catch (err) {
        final c = classifyOutboxError(err);
        final at = clock.now().toUtc();
        switch (c.kind) {
          case OutboxErrorClass.retryable:
          case OutboxErrorClass.auth:
            final delay = _retry.delayFor(e.attempts, retryAfter: c.retryAfter);
            await _outbox.save(e.moveTo(OutboxStatus.queued,
                at: at, attempts: e.attempts + 1, nextAttemptAt: at.add(delay), lastError: c.message));
            report.retried++;
            blocked.add(e.deviceId);
            if (c.stopsPush) {
              report.pushStopped = true;
              report.error = err;
              return;
            }
          case OutboxErrorClass.fatal:
            await _outbox.save(e.moveTo(OutboxStatus.failed, at: at, lastError: c.message));
            report.failed++;
          case OutboxErrorClass.expired:
            await _outbox.save(e.moveTo(OutboxStatus.expired, at: at, lastError: c.message));
            report.expired++;
          case OutboxErrorClass.conflict:
            await _outbox.save(e.moveTo(OutboxStatus.conflict, at: at, lastError: c.message));
            await _local.saveConflict(_conflictFrom(e, c.detail), deviceId: e.deviceId);
            report.conflicts++;
        }
      }
    }
  }

  static Map<String, Object?> _commandBody(OutboxEntry e, DateTime now) {
    final ttl = commandTtl(e.type)!;
    return {
      'command_id': e.id,
      'type': e.type,
      'params': e.payload['params'] ?? const {},
      'ttl_sec': ttl.inSeconds.clamp(1, 3600),
      // client_ts — момент ОТПРАВКИ (сервер проверяет ±5 мин, Lab 11);
      // время нажатия и срок — отдельно (риск А1.1)
      'client_ts': now.toIso8601String(),
      'created_at': e.createdAt.toIso8601String(),
      if (e.expiresAt != null) 'expires_at': e.expiresAt!.toIso8601String(),
    };
  }

  static Map<String, Object?> _configBody(OutboxEntry e) {
    final p = e.payload;
    return {
      ...Map<String, Object?>.from(p['changes'] as Map? ?? const {}),
      if (p['clear'] != null) 'clear': p['clear'],
      if (p['base_version'] != null) 'base_version': p['base_version'],
      if (p['base'] != null) 'base': p['base'],
      if (p['name'] != null) 'name': p['name'],
      if (p['name_changed_at'] != null) 'name_changed_at': p['name_changed_at'],
    };
  }

  static ConfigConflict _conflictFrom(OutboxEntry e, Map<String, Object?>? d) {
    final changes = Map<String, Object?>.from(e.payload['changes'] as Map? ?? const {});
    for (final k in (e.payload['clear'] as List? ?? const [])) {
      changes['$k'] = null;
    }
    final fields = [for (final f in (d?['fields'] as List? ?? changes.keys.toList())) '$f'];
    return ConfigConflict(
      entryId: e.id,
      deviceId: e.deviceId,
      fields: fields,
      mine: {for (final f in fields) f: changes[f]},
      server: Map<String, Object?>.from(d?['server'] as Map? ?? const {}),
      serverVersion: (d?['version'] as num?)?.toInt() ?? 0,
    );
  }

  /// Статус команды с сервера → состояние записи. null — ещё ждём.
  static OutboxEntry? _applyCommandStatus(OutboxEntry e, Map<String, dynamic> cmd) {
    final at = clock.now().toUtc();
    final result = cmd['result'];
    final msg = result is Map ? (result['message'] ?? result['error'] ?? result['result']) : null;
    return switch ('${cmd['status']}') {
      'acked' => e.moveTo(OutboxStatus.confirmed, at: at),
      'failed' => e.moveTo(OutboxStatus.failed, at: at, lastError: msg == null ? 'ошибка' : '$msg'),
      'expired' => e.moveTo(OutboxStatus.expired, at: at, lastError: 'Устройство отбросило команду по TTL'),
      _ => null,
    };
  }

  // ---------------------------------------------------------------- pull

  Future<void> _pull(SyncReport report) async {
    final start = await _local.cursor();
    final full = start == null;
    var cursor = start;
    final devices = <Map<String, dynamic>>[];
    final keepName = await _pendingRenames();
    do {
      final page = await _remote.pull(cursor: cursor, limit: pageLimit);
      report.pages++;
      report.pulledDevices += page.devices.length;
      report.pulledCommands += page.commands.length;
      report.pulledAlerts += page.alerts.length;
      if (full) {
        devices.addAll(page.devices); // полный список — заменить один раз в конце
      } else if (page.devices.isNotEmpty) {
        await _local.applyDevices(page.devices, full: false, keepNameFor: keepName);
      }
      await _local.applyAlerts(page.alerts);
      await _applyCommands(page.commands, report);
      cursor = page.cursor;
      // при полной синхронизации курсор — только в конце: прерванная на середине
      // полная синхронизация не должна превратиться в инкрементальную
      if (!full) await _local.saveCursor(cursor);
      if (!page.hasMore) break;
    } while (!_disposed && report.pages < 1000);
    if (full) {
      await _local.applyDevices(devices, full: true, keepNameFor: keepName);
      await _local.saveCursor(cursor);
    }
  }

  Future<Set<String>> _pendingRenames() async => {
        for (final e in await _outbox.pending())
          if (e.kind == OutboxKind.config && e.payload['name'] != null) e.deviceId,
      };

  Future<void> _applyCommands(List<Map<String, dynamic>> commands, SyncReport report) async {
    for (final c in commands) {
      var e = await _outbox.byId('${c['command_id']}');
      if (e == null || e.status.isTerminal) continue;
      final at = clock.now().toUtc();
      // ответ на POST потерялся (запись снова в очереди), а сервер команду принял
      if (e.status == OutboxStatus.queued) {
        e = e.moveTo(OutboxStatus.sending, at: at).moveTo(OutboxStatus.sent, at: at);
      } else if (e.status == OutboxStatus.sending) {
        e = e.moveTo(OutboxStatus.sent, at: at);
      }
      final next = _applyCommandStatus(e, c) ?? e;
      await _outbox.save(next);
      if (next.status == OutboxStatus.confirmed) report.confirmed++;
      if (next.status == OutboxStatus.failed) report.failed++;
      if (next.status == OutboxStatus.expired) report.expired++;
    }
  }

  /// Отправлено, но подтверждения нет и после срока + запас → просрочено.
  /// Текст — «не ответило», НЕ «выполнено».
  Future<void> _expireUnconfirmed(SyncReport report) async {
    final now = clock.now().toUtc();
    for (final e in await _outbox.pending()) {
      if (e.status == OutboxStatus.sent && e.expiresAt != null && now.isAfter(e.expiresAt!.add(sentGrace))) {
        await _outbox.save(e.moveTo(OutboxStatus.expired, at: now, lastError: 'Нет подтверждения от устройства'));
        report.expired++;
      }
    }
  }

  // ---------------------------------------------------------------- таймер

  Future<void> _schedule() async {
    _timer?.cancel();
    if (_disposed || !autoSchedule) return;
    final pending = await _outbox.pending();
    if (pending.isEmpty) return;
    final now = clock.now().toUtc();
    // опрос подтверждений: пока сеть есть — раз в confirmPoll, при ошибках — backoff
    final ok = lastReport?.ok ?? true;
    _pollFailures = ok ? 0 : _pollFailures + 1;
    final poll = ok ? confirmPoll : _retry.delayFor(_pollFailures - 1);
    DateTime? next;
    for (final e in pending) {
      final at = e.status == OutboxStatus.queued ? e.nextAttemptAt : now.add(poll);
      if (next == null || at.isBefore(next)) next = at;
    }
    final delay = next!.difference(now);
    _timer = Timer(delay.isNegative ? Duration.zero : delay, () => unawaited(sync(reason: 'timer')));
  }

  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    await _running?.catchError((Object _) => SyncReport(reason: 'dispose', startedAt: DateTime.now()));
    await _reports.close();
  }
}
