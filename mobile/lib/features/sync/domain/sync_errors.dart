import 'dart:math';

import '../../../core/errors/app_failure.dart';

/// Lab 12: что делать с записью outbox после ошибки отправки.
enum OutboxErrorClass {
  /// сеть, таймаут, 5xx, 429, неизвестная — повторить позже (backoff)
  retryable,

  /// 401 — повторить после обновления сессии; push прекращается
  auth,

  /// 400/403/404/409 replay/422 — повтор не поможет
  fatal,

  /// 409 version_conflict — нужен выбор пользователя
  conflict,

  /// 410 expired — сервер отказался выполнять просроченную команду
  expired,
}

class ClassifiedError {
  const ClassifiedError(this.kind, this.message, {this.retryAfter, this.detail, this.rateLimited = false});
  final OutboxErrorClass kind;
  final String message;
  final Duration? retryAfter;

  /// Тело 409 version_conflict ({fields, server, version}).
  final Map<String, Object?>? detail;

  /// 429: лимит команд на ОДНО устройство (Lab 11) — другие устройства можно слать.
  final bool rateLimited;

  /// Сеть/сервер недоступны — дальше по очереди идти бессмысленно.
  bool get stopsPush =>
      kind == OutboxErrorClass.auth || (kind == OutboxErrorClass.retryable && !rateLimited);
}

ClassifiedError classifyOutboxError(Object error) {
  final f = asFailure(error);
  final code = f is ValidationFailure ? f.code : null;
  return switch (f) {
    NetworkFailure() => ClassifiedError(OutboxErrorClass.retryable, f.userMessage),
    ServerFailure(:final retryAfter, :final isRateLimited) => ClassifiedError(
        OutboxErrorClass.retryable, f.userMessage,
        retryAfter: retryAfter, rateLimited: isRateLimited),
    UnauthorizedFailure() => ClassifiedError(OutboxErrorClass.auth, f.userMessage),
    ValidationFailure(statusCode: 410) =>
      const ClassifiedError(OutboxErrorClass.expired, 'Срок команды истёк'),
    ValidationFailure(statusCode: 409, :final detail) when code == 'version_conflict' =>
      ClassifiedError(OutboxErrorClass.conflict, 'Конфигурация изменена на сервере', detail: detail),
    ValidationFailure() || ForbiddenFailure() || NotFoundFailure() =>
      ClassifiedError(OutboxErrorClass.fatal, _fatalText(f)),
    UnknownFailure() => ClassifiedError(OutboxErrorClass.retryable, f.userMessage),
  };
}

String _fatalText(AppFailure f) {
  if (f is ValidationFailure && f.message != null) return f.message!;
  return f.userMessage;
}

/// Backoff «equal jitter»: delay = ceil/2 + random(0, ceil/2),
/// ceil = min(max, base · 2^attempt). Не меньше половины потолка — нет
/// повторов «через 0 мс», и клиенты всё равно разнесены во времени.
/// Retry-After сервера (429) — нижняя граница.
class RetryPolicy {
  RetryPolicy({
    this.base = const Duration(seconds: 2),
    this.max = const Duration(minutes: 5),
    Random? random,
  }) : _random = random ?? Random();

  final Duration base;
  final Duration max;
  final Random _random;

  Duration ceilingFor(int attempt) {
    final ms = base.inMilliseconds * pow(2, attempt.clamp(0, 20));
    return Duration(milliseconds: min(ms.toInt(), max.inMilliseconds));
  }

  /// [attempt] — номер неудачной попытки, начиная с 0.
  Duration delayFor(int attempt, {Duration? retryAfter}) {
    final ceil = ceilingFor(attempt).inMilliseconds;
    final half = ceil ~/ 2;
    final d = Duration(milliseconds: half + _random.nextInt(ceil - half + 1));
    if (retryAfter != null && retryAfter > d) return retryAfter;
    return d;
  }
}
