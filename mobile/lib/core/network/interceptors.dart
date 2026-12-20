import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';

import '../errors/app_failure.dart';
import 'api_error_mapper.dart';
import 'backoff.dart';

// ---------------------------------------------------------------- logging

/// Логирование без утечек: Authorization/Cookie/токены/пароли — [REDACTED].
class RedactingLogInterceptor extends Interceptor {
  RedactingLogInterceptor({void Function(String)? logger})
      : _log = logger ?? ((s) => print(s)); // ignore: avoid_print

  final void Function(String) _log;

  static const sensitiveHeaders = {'authorization', 'cookie', 'set-cookie', 'x-api-key'};
  static const sensitiveKeys = {
    'password', 'password_confirm', 'access_token', 'refresh_token', 'token', 'secret',
  };

  static Map<String, Object?> redactHeaders(Map<String, dynamic> h) => {
        for (final e in h.entries)
          e.key: sensitiveHeaders.contains(e.key.toLowerCase()) ? '[REDACTED]' : e.value,
      };

  static Object? redactBody(Object? body) {
    if (body is Map) {
      return {
        for (final e in body.entries)
          '${e.key}': sensitiveKeys.contains('${e.key}'.toLowerCase())
              ? '[REDACTED]'
              : redactBody(e.value),
      };
    }
    if (body is List) return body.map(redactBody).toList();
    return body;
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final o = options;
    o.extra['t0'] = DateTime.now().millisecondsSinceEpoch;
    _log('→ ${o.method} ${o.uri} headers=${redactHeaders(o.headers)}'
        '${o.data == null ? '' : ' body=${redactBody(o.data)}'}');
    handler.next(o);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    final r = response;
    _log('← ${r.statusCode} ${r.requestOptions.method} ${r.requestOptions.uri} '
        '${_ms(r.requestOptions)}ms rid=${r.headers.value('x-request-id')}');
    handler.next(r);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final e = err;
    _log('✗ ${e.response?.statusCode ?? e.type.name} ${e.requestOptions.method} '
        '${e.requestOptions.uri} ${_ms(e.requestOptions)}ms '
        'rid=${e.response?.headers.value('x-request-id')}');
    handler.next(e);
  }

  static int _ms(RequestOptions o) {
    final t0 = o.extra['t0'];
    return t0 is int ? DateTime.now().millisecondsSinceEpoch - t0 : -1;
  }
}

// ---------------------------------------------------------------- retry

/// Ретрай ТОЛЬКО идемпотентных запросов (GET/HEAD/OPTIONS/PUT/DELETE или
/// с заголовком Idempotency-Key) и только на сетевые ошибки, 429 и 5xx.
/// Задержка — экспоненциальный backoff с full jitter; уважает Retry-After.
class RetryInterceptor extends Interceptor {
  RetryInterceptor({
    required this.dio,
    this.maxRetries = 3,
    this.base = const Duration(milliseconds: 400),
    this.maxDelay = const Duration(seconds: 8),
    Random? random,
    Future<void> Function(Duration)? sleep,
  })  : _random = random ?? Random(),
        _sleep = sleep ?? ((d) => Future<void>.delayed(d));

  final Dio dio;
  final int maxRetries;
  final Duration base;
  final Duration maxDelay;
  final Random _random;
  final Future<void> Function(Duration) _sleep;

  static const _idempotent = {'GET', 'HEAD', 'OPTIONS', 'PUT', 'DELETE'};

  static bool isIdempotent(RequestOptions o) =>
      _idempotent.contains(o.method.toUpperCase()) ||
      o.headers.keys.any((k) => k.toLowerCase() == 'idempotency-key');

  static bool isRetryable(DioException e) {
    if (e.error is AppFailure) return false; // например, circuit open
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.connectionError:
        return true;
      case DioExceptionType.badResponse:
        final s = e.response?.statusCode ?? 0;
        return s == 429 || s >= 500;
      case DioExceptionType.unknown:
        return e.error != null && '${e.error}'.contains('SocketException');
      case DioExceptionType.cancel:
      case DioExceptionType.badCertificate:
        return false;
      default: // transformTimeout и новые значения dio
        return e.type.name.toLowerCase().contains('timeout');
    }
  }

  Duration delayFor(int attempt, DioException e) {
    final ra = ApiErrorMapper.parseRetryAfter(e.response?.headers.value('retry-after'));
    if (ra != null) return ra > maxDelay ? maxDelay : ra;
    final ceil = Backoff(base: base, max: maxDelay).ceilingFor(attempt);
    return Duration(milliseconds: _random.nextInt(ceil.inMilliseconds + 1));
  }

  @override
  Future<void> onError(DioException err, ErrorInterceptorHandler handler) async {
    final o = err.requestOptions;
    final attempt = (o.extra['retry_attempt'] as int?) ?? 0;
    if (attempt >= maxRetries || !isIdempotent(o) || !isRetryable(err)) {
      return handler.next(err);
    }
    await _sleep(delayFor(attempt, err));
    o.extra['retry_attempt'] = attempt + 1;
    try {
      final res = await dio.fetch<dynamic>(o);
      handler.resolve(res);
    } on DioException catch (e) {
      handler.next(e);
    }
  }
}

// ---------------------------------------------------------------- circuit breaker

enum BreakerState { closed, open, halfOpen }

/// После [threshold] ошибок подряд — пауза [openFor] без запросов,
/// затем одна пробная попытка (half-open).
class CircuitBreaker {
  CircuitBreaker({
    this.threshold = 5,
    this.openFor = const Duration(seconds: 30),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final int threshold;
  final Duration openFor;
  final DateTime Function() _clock;

  BreakerState _state = BreakerState.closed;
  int _failures = 0;
  DateTime? _openedAt;

  BreakerState get state => _state;
  int get consecutiveFailures => _failures;

  bool allowRequest() {
    if (_state == BreakerState.open) {
      if (_clock().difference(_openedAt!) >= openFor) {
        _state = BreakerState.halfOpen;
        return true;
      }
      return false;
    }
    return true;
  }

  void recordSuccess() {
    _failures = 0;
    _state = BreakerState.closed;
  }

  void recordFailure() {
    _failures++;
    if (_state == BreakerState.halfOpen || _failures >= threshold) {
      _state = BreakerState.open;
      _openedAt = _clock();
    }
  }
}

class CircuitBreakerInterceptor extends Interceptor {
  CircuitBreakerInterceptor(this.breaker);
  final CircuitBreaker breaker;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final o = options;
    if (!breaker.allowRequest()) {
      return handler.reject(DioException(
        requestOptions: o,
        type: DioExceptionType.unknown,
        error: const ServerFailure(
          statusCode: 503,
          debugMessage: 'circuit open: пауза запросов 30 с',
        ),
      ));
    }
    handler.next(o);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    breaker.recordSuccess();
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final e = err;
    if (e.error is! AppFailure) {
      final s = e.response?.statusCode;
      // 4xx — ответ сервера, сервер жив; считаем только сеть и 5xx
      if (s == null || s >= 500) {
        breaker.recordFailure();
      } else {
        breaker.recordSuccess();
      }
    }
    handler.next(e);
  }
}

// ---------------------------------------------------------------- factory

Dio createDio({
  required String baseUrl,
  List<Interceptor> interceptors = const [],
  HttpClientAdapter? adapter,
}) {
  final dio = Dio(BaseOptions(
    baseUrl: baseUrl,
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 20),
    sendTimeout: const Duration(seconds: 10),
    headers: {'Accept': 'application/json'},
    responseType: ResponseType.json,
  ));
  if (adapter != null) dio.httpClientAdapter = adapter;
  dio.interceptors.addAll(interceptors);
  return dio;
}
