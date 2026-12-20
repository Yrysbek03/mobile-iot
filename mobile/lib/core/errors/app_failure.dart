/// Ошибки приложения, видимые UI. 6 классов (Lab 4) + Unknown.
/// Сообщения — для пользователя, а не stack trace.
sealed class AppFailure implements Exception {
  const AppFailure({this.requestId, this.statusCode, this.debugMessage});

  /// X-Request-ID от backend — показываем на экране ошибки для поддержки.
  final String? requestId;
  final int? statusCode;
  final String? debugMessage;

  String get userMessage;
  /// Имеет ли смысл кнопка «Повторить».
  bool get isRetryable => false;

  @override
  String toString() =>
      '$runtimeType(status=$statusCode, requestId=$requestId, $debugMessage)';
}

final class NetworkFailure extends AppFailure {
  const NetworkFailure({super.debugMessage, this.isTimeout = false});
  final bool isTimeout;

  @override
  String get userMessage => isTimeout
      ? 'Сервер не ответил вовремя. Проверьте соединение и повторите.'
      : 'Нет связи с сервером. Проверьте интернет и повторите.';
  @override
  bool get isRetryable => true;
}

final class UnauthorizedFailure extends AppFailure {
  const UnauthorizedFailure({super.requestId, super.debugMessage})
      : super(statusCode: 401);
  @override
  String get userMessage => 'Сессия истекла. Войдите снова.';
}

final class ForbiddenFailure extends AppFailure {
  const ForbiddenFailure({super.requestId, super.debugMessage})
      : super(statusCode: 403);
  @override
  String get userMessage => 'Недостаточно прав для этого действия.';
}

final class NotFoundFailure extends AppFailure {
  const NotFoundFailure({super.requestId, super.debugMessage})
      : super(statusCode: 404);
  @override
  String get userMessage => 'Устройство не найдено или у вас нет к нему доступа.';
}

final class ValidationFailure extends AppFailure {
  const ValidationFailure({
    super.requestId,
    super.debugMessage,
    this.fieldErrors = const {},
    super.statusCode = 422,
    this.code,
    this.message,
    this.detail,
  });

  /// поле -> сообщение (из FastAPI detail[].loc / msg)
  final Map<String, String> fieldErrors;

  /// Машиночитаемый код backend ({"detail":{"code","message"}}): expired,
  /// version_conflict, command_replay, stale_command… (Lab 10–12).
  final String? code;
  final String? message;

  /// Весь detail-объект (например, 409 version_conflict: fields, server, version).
  final Map<String, Object?>? detail;

  @override
  String get userMessage => fieldErrors.isEmpty
      ? 'Некорректные данные запроса.'
      : 'Проверьте поля: ${fieldErrors.entries.map((e) => '${e.key} — ${e.value}').join('; ')}';
}

final class ServerFailure extends AppFailure {
  const ServerFailure({
    super.requestId,
    super.debugMessage,
    super.statusCode,
    this.retryAfter,
  });

  final Duration? retryAfter;
  bool get isRateLimited => statusCode == 429;

  @override
  String get userMessage {
    if (isRateLimited) {
      final s = retryAfter?.inSeconds;
      return s == null
          ? 'Слишком много запросов. Подождите немного.'
          : 'Слишком много запросов. Повторите через $s с.';
    }
    if (statusCode == 503) return 'Сервис временно недоступен. Повторите позже.';
    return 'Ошибка на сервере. Мы уже знаем — повторите позже.';
  }

  @override
  bool get isRetryable => true;
}

final class UnknownFailure extends AppFailure {
  const UnknownFailure({super.debugMessage});
  @override
  String get userMessage => 'Что-то пошло не так. Повторите попытку.';
  @override
  bool get isRetryable => true;
}

AppFailure asFailure(Object error) =>
    error is AppFailure ? error : UnknownFailure(debugMessage: '$error');
