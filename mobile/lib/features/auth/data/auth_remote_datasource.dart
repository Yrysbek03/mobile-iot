import 'package:dio/dio.dart';

import '../../../core/errors/app_failure.dart';
import '../../../core/network/api_error_mapper.dart';
import '../../../core/network/api_paths.dart';

class TokenPair {
  const TokenPair({required this.access, this.refresh, this.expiresIn});
  final String access;
  final String? refresh;
  final Duration? expiresIn;

  static TokenPair fromJson(Map<String, dynamic> j) {
    final access = j['access_token'] ?? j['access'];
    if (access is! String || access.isEmpty) {
      throw const UnknownFailure(debugMessage: 'no access_token in response');
    }
    final exp = j['expires_in'];
    return TokenPair(
      access: access,
      refresh: (j['refresh_token'] ?? j['refresh']) as String?,
      expiresIn: exp is num ? Duration(seconds: exp.toInt()) : null,
    );
  }
}

/// Работает через ОТДЕЛЬНЫЙ Dio без AuthInterceptor (нет рекурсии при refresh).
class AuthRemoteDataSource {
  AuthRemoteDataSource(this._dio, {ApiErrorMapper mapper = const ApiErrorMapper()})
      : _mapper = mapper;

  final Dio _dio;
  final ApiErrorMapper _mapper;

  Future<T> _guard<T>(Future<T> Function() f) async {
    try {
      return await f();
    } catch (e) {
      throw _mapper.map(e);
    }
  }

  Options _bearer(String access) => Options(headers: {'Authorization': 'Bearer $access'});

  Future<void> register(String email, String password) => _guard(() async {
        await _dio.post<dynamic>(ApiPaths.authRegister,
            data: {'email': email, 'password': password});
      });

  /// JSON {email,password}; если backend — OAuth2PasswordRequestForm (422),
  /// повторяем как form-urlencoded {username,password}.
  Future<TokenPair> login(String email, String password) => _guard(() async {
        try {
          final r = await _dio.post<Map<String, dynamic>>(ApiPaths.authLogin,
              data: {'email': email, 'password': password});
          return TokenPair.fromJson(r.data ?? const {});
        } on DioException catch (e) {
          if (e.response?.statusCode != 422) rethrow;
          final r = await _dio.post<Map<String, dynamic>>(
            ApiPaths.authLogin,
            data: {'username': email, 'password': password},
            options: Options(contentType: Headers.formUrlEncodedContentType),
          );
          return TokenPair.fromJson(r.data ?? const {});
        }
      });

  Future<TokenPair> refresh(String refreshToken) => _guard(() async {
        final r = await _dio.post<Map<String, dynamic>>(ApiPaths.authRefresh,
            data: {'refresh_token': refreshToken});
        return TokenPair.fromJson(r.data ?? const {});
      });

  Future<void> logout({required String? access, String? refreshToken, bool all = false}) =>
      _guard(() async {
        await _dio.post<dynamic>(
          all ? ApiPaths.authLogoutAll : ApiPaths.authLogout,
          data: {if (refreshToken != null) 'refresh_token': refreshToken},
          options: access == null ? null : _bearer(access),
        );
      });

  Future<Map<String, dynamic>> me(String access) => _guard(() async {
        final r = await _dio.get<Map<String, dynamic>>(ApiPaths.authMe, options: _bearer(access));
        return r.data ?? const {};
      });

  Future<List<Map<String, dynamic>>> sessions(String access) => _guard(() async {
        final r = await _dio.get<dynamic>(ApiPaths.authSessions, options: _bearer(access));
        final d = r.data;
        final list = d is List ? d : (d is Map && d['items'] is List ? d['items'] as List : const []);
        return list.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      });
}
