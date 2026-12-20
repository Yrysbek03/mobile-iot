import 'dart:async';

import 'package:dio/dio.dart';

/// Bearer + прозрачный refresh с «мьютексом».
///
/// При 401 выполняется РОВНО ОДИН refresh: первый запрос запускает его,
/// остальные ждут тот же Future и повторяются с новым токеном.
/// Refresh делается ОТДЕЛЬНЫМ Dio без этого интерсептора (иначе рекурсия).
class AuthInterceptor extends Interceptor {
  AuthInterceptor({
    required this.dio,
    required this.readAccess,
    required this.refreshTokens,
    required this.onSessionExpired,
  });

  /// Dio, через который повторяется исходный запрос.
  final Dio dio;
  final String? Function() readAccess;

  /// Возвращает новый access-токен или null, если сессия отозвана.
  final Future<String?> Function() refreshTokens;
  final void Function() onSessionExpired;

  Completer<String?>? _refreshing;
  int refreshCalls = 0;

  static const skipAuthKey = 'skip_auth';
  static const _retriedKey = 'auth_retried';

  Future<String?> refreshOnce() {
    final inflight = _refreshing;
    if (inflight != null) return inflight.future;
    final c = Completer<String?>();
    _refreshing = c;
    refreshCalls++;
    () async {
      try {
        c.complete(await refreshTokens());
      } catch (_) {
        c.complete(null);
      } finally {
        _refreshing = null;
      }
    }();
    return c.future;
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final o = options;
    if (o.extra[skipAuthKey] != true) {
      final token = readAccess();
      if (token != null) o.headers['Authorization'] = 'Bearer $token';
    }
    handler.next(o);
  }

  @override
  Future<void> onError(DioException err, ErrorInterceptorHandler handler) async {
    final o = err.requestOptions;
    if (err.response?.statusCode != 401 ||
        o.extra[_retriedKey] == true ||
        o.extra[skipAuthKey] == true) {
      return handler.next(err);
    }

    final used = '${o.headers['Authorization'] ?? ''}'.replaceFirst('Bearer ', '');
    final current = readAccess();
    final String? fresh;
    if (current != null && current.isNotEmpty && current != used) {
      fresh = current; // другой запрос уже обновил токен
    } else {
      fresh = await refreshOnce();
    }

    if (fresh == null) {
      onSessionExpired();
      return handler.next(err);
    }

    o.headers['Authorization'] = 'Bearer $fresh';
    o.extra[_retriedKey] = true;
    try {
      handler.resolve(await dio.fetch<dynamic>(o));
    } on DioException catch (e) {
      handler.next(e);
    }
  }
}
