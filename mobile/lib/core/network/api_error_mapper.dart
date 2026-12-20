import 'dart:io';

import 'package:dio/dio.dart';

import '../errors/app_failure.dart';

/// HTTP/транспортные ошибки -> AppFailure (6 классов) с request_id.
class ApiErrorMapper {
  const ApiErrorMapper();

  AppFailure map(Object error) {
    if (error is AppFailure) return error;
    if (error is DioException) {
      final inner = error.error;
      if (inner is AppFailure) return inner;
      switch (error.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
          return NetworkFailure(isTimeout: true, debugMessage: error.message);
        case DioExceptionType.connectionError:
          return NetworkFailure(debugMessage: error.message);
        case DioExceptionType.badCertificate:
          return const NetworkFailure(debugMessage: 'bad certificate');
        case DioExceptionType.cancel:
          return const UnknownFailure(debugMessage: 'cancelled');
        case DioExceptionType.badResponse:
          final r = error.response;
          if (r == null) return UnknownFailure(debugMessage: error.message);
          return fromResponse(r.statusCode ?? 0, r.data, r.headers);
        case DioExceptionType.unknown:
          if (inner is SocketException || inner is HttpException) {
            return NetworkFailure(debugMessage: '$inner');
          }
          return UnknownFailure(debugMessage: '${inner ?? error.message}');
        // transformTimeout и будущие значения dio
        // ignore: no_default_cases
        default:
          return NetworkFailure(isTimeout: true, debugMessage: error.message);
      }
    }
    if (error is SocketException) return NetworkFailure(debugMessage: '$error');
    return UnknownFailure(debugMessage: '$error');
  }

  AppFailure fromResponse(int status, Object? body, Headers? headers) {
    final map = body is Map ? body : const {};
    final requestId = headers?.value('x-request-id') ??
        (map['request_id'] is String ? map['request_id'] as String : null);
    final detail = map['detail'] ?? map['message'];
    final debug = detail is String ? detail : (detail == null ? null : '$detail');

    switch (status) {
      case 401:
        return UnauthorizedFailure(requestId: requestId, debugMessage: debug);
      case 403:
        return ForbiddenFailure(requestId: requestId, debugMessage: debug);
      case 404:
        return NotFoundFailure(requestId: requestId, debugMessage: debug);
      case 400:
      case 409:
      case 410:
      case 422:
        final d = detail is Map ? Map<String, Object?>.from(detail) : null;
        return ValidationFailure(
          requestId: requestId,
          debugMessage: debug,
          statusCode: status,
          fieldErrors: _fieldErrors(detail),
          code: d?['code'] is String ? d!['code'] as String : null,
          message: d?['message'] is String ? d!['message'] as String : null,
          detail: d,
        );
      case 429:
        return ServerFailure(
          statusCode: 429,
          requestId: requestId,
          debugMessage: debug,
          retryAfter: parseRetryAfter(headers?.value('retry-after')),
        );
    }
    if (status >= 500) {
      return ServerFailure(statusCode: status, requestId: requestId, debugMessage: debug);
    }
    return ValidationFailure(requestId: requestId, debugMessage: debug, statusCode: status);
  }

  /// FastAPI 422: {"detail":[{"loc":["body","name"],"msg":"field required"}]}
  static Map<String, String> _fieldErrors(Object? detail) {
    if (detail is! List) return const {};
    final out = <String, String>{};
    for (final e in detail) {
      if (e is Map) {
        final loc = e['loc'];
        final field = loc is List && loc.isNotEmpty ? '${loc.last}' : 'request';
        out[field] = '${e['msg'] ?? 'invalid'}';
      }
    }
    return out;
  }

  static Duration? parseRetryAfter(String? v) {
    if (v == null) return null;
    final s = int.tryParse(v.trim());
    return s == null ? null : Duration(seconds: s);
  }
}
