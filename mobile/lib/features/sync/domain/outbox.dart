/// Lab 12: запись offline-очереди и её автомат состояний.
///
/// queued → sending → sent → confirmed | failed | expired;
/// sending → queued (устранимая ошибка, backoff); sending → failed | conflict |
/// expired; queued → expired (срок вышел до отправки); queued → cancelled.
/// Схема и обоснования — docs/architecture/offline-sync.md, раздел 3.
library;

enum OutboxStatus {
  queued,
  sending,
  sent,
  confirmed,
  failed,
  expired,
  conflict,
  cancelled;

  static OutboxStatus parse(String s) =>
      OutboxStatus.values.firstWhere((v) => v.name == s, orElse: () => OutboxStatus.failed);

  bool get isTerminal => switch (this) {
        confirmed || failed || expired || cancelled => true,
        // conflict ждёт решения пользователя, но сам по себе не отправляется
        conflict => true,
        queued || sending || sent => false,
      };

  /// Ещё может уйти на сервер / ждёт ответа.
  bool get isPending => this == queued || this == sending || this == sent;

  /// Тексты статусов (лекция 11). expired — НЕ «выполнено».
  String get text => switch (this) {
        queued => 'Будет отправлено при появлении сети',
        sending => 'Отправка…',
        sent => 'Отправлено, ожидаем подтверждения',
        confirmed => 'Выполнено ✓',
        failed => 'Устройство сообщило об ошибке',
        expired => 'Устройство не ответило / команда просрочена',
        conflict => 'Конфликт: значение изменено на сервере',
        cancelled => 'Отменено',
      };
}

enum OutboxKind {
  command,
  config;

  static OutboxKind parse(String s) => s == 'config' ? config : command;
}

/// Разрешённые переходы. Всё остальное — ошибка программы, а не сети.
const Map<OutboxStatus, Set<OutboxStatus>> outboxTransitions = {
  OutboxStatus.queued: {
    OutboxStatus.sending,
    OutboxStatus.expired,
    OutboxStatus.cancelled,
  },
  OutboxStatus.sending: {
    OutboxStatus.sent,
    OutboxStatus.queued,
    OutboxStatus.failed,
    OutboxStatus.expired,
    OutboxStatus.conflict,
  },
  OutboxStatus.sent: {
    OutboxStatus.confirmed,
    OutboxStatus.failed,
    OutboxStatus.expired,
  },
  OutboxStatus.conflict: {OutboxStatus.cancelled},
  OutboxStatus.confirmed: {},
  OutboxStatus.failed: {},
  OutboxStatus.expired: {},
  OutboxStatus.cancelled: {},
};

bool canTransition(OutboxStatus from, OutboxStatus to) =>
    outboxTransitions[from]!.contains(to);

class IllegalOutboxTransition implements Exception {
  IllegalOutboxTransition(this.from, this.to);
  final OutboxStatus from;
  final OutboxStatus to;
  @override
  String toString() => 'IllegalOutboxTransition(${from.name} → ${to.name})';
}

/// TTL команды по типу (практика 14): «помигать» через минуту уже бессмысленно,
/// перезагрузка через 10 минут ещё уместна.
Duration? commandTtl(String type) => switch (type) {
      'relay' => const Duration(seconds: 120),
      'identify' => const Duration(seconds: 30),
      'reboot' => const Duration(minutes: 10),
      _ => const Duration(seconds: 60),
    };

/// Сколько после истечения срока ждать ack, прежде чем считать «sent» просроченной:
/// устройство могло выполнить команду в последнюю секунду.
const sentGrace = Duration(seconds: 30);

class OutboxEntry {
  const OutboxEntry({
    required this.id,
    required this.seq,
    required this.kind,
    required this.deviceId,
    required this.type,
    required this.payload,
    required this.createdAt,
    this.expiresAt,
    this.status = OutboxStatus.queued,
    this.attempts = 0,
    DateTime? nextAttemptAt,
    this.lastError,
    DateTime? updatedAt,
  })  : nextAttemptAt = nextAttemptAt ?? createdAt,
        updatedAt = updatedAt ?? createdAt;

  final String id;
  final int seq;
  final OutboxKind kind;
  final String deviceId;
  final String type;

  /// command: {"params": {...}}; config: {"changes", "clear", "base_version", "base",
  /// "name", "name_changed_at"}.
  final Map<String, Object?> payload;
  final DateTime createdAt;
  final DateTime? expiresAt;
  final OutboxStatus status;
  final int attempts;
  final DateTime nextAttemptAt;
  final String? lastError;
  final DateTime updatedAt;

  bool isExpiredAt(DateTime now) => expiresAt != null && !now.isBefore(expiresAt!);

  bool isDueAt(DateTime now) => status == OutboxStatus.queued && !now.isBefore(nextAttemptAt);

  /// Переход по автомату; недопустимый — исключение.
  OutboxEntry moveTo(
    OutboxStatus to, {
    required DateTime at,
    int? attempts,
    DateTime? nextAttemptAt,
    String? lastError,
    bool clearError = false,
  }) {
    if (!canTransition(status, to)) throw IllegalOutboxTransition(status, to);
    return OutboxEntry(
      id: id,
      seq: seq,
      kind: kind,
      deviceId: deviceId,
      type: type,
      payload: payload,
      createdAt: createdAt,
      expiresAt: expiresAt,
      status: to,
      attempts: attempts ?? this.attempts,
      nextAttemptAt: nextAttemptAt ?? this.nextAttemptAt,
      lastError: clearError ? null : (lastError ?? this.lastError),
      updatedAt: at,
    );
  }

  /// Текст для пользователя с учётом причины.
  String get statusText => switch (status) {
        OutboxStatus.failed when lastError != null => 'Устройство сообщило об ошибке: $lastError',
        _ => status.text,
      };

  @override
  String toString() => 'OutboxEntry($id ${kind.name}/$type ${status.name} a=$attempts)';
}
