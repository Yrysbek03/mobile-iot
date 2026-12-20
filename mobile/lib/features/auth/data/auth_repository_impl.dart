import 'dart:async';

import '../../../core/errors/app_failure.dart';
import '../domain/auth_entities.dart';
import '../domain/auth_repository.dart';
import 'auth_remote_datasource.dart';
import 'token_store.dart';

class AuthRepositoryImpl implements AuthRepository {
  AuthRepositoryImpl({required AuthRemoteDataSource remote, required TokenStore tokens})
      : _remote = remote,
        _tokens = tokens;

  final AuthRemoteDataSource _remote;
  final TokenStore _tokens;
  final _expired = StreamController<void>.broadcast();

  @override
  Stream<void> get sessionExpired => _expired.stream;

  String? get accessToken => _tokens.accessToken;

  /// Используется AuthInterceptor. Ротация: сервер выдаёт НОВЫЙ refresh,
  /// старый становится недействительным; повторное использование старого
  /// сервер распознаёт (reuse detection) и отзывает всю сессию.
  Future<String?> refreshTokens() async {
    final rt = await _tokens.readRefresh();
    if (rt == null) return null;
    try {
      final pair = await _remote.refresh(rt);
      await _tokens.saveTokens(access: pair.access, refresh: pair.refresh);
      return pair.access;
    } on UnauthorizedFailure {
      await _tokens.clear(); // refresh отозван (reuse detection / logout-all)
      return null;
    } on ForbiddenFailure {
      await _tokens.clear();
      return null;
    }
  }

  void notifySessionExpired() {
    if (!_expired.isClosed) _expired.add(null);
  }

  User _userFrom(Map<String, dynamic> j) {
    final u = User(
      id: '${j['id'] ?? j['user_id'] ?? ''}',
      email: '${j['email'] ?? ''}',
      role: UserRole.fromWire(j['role']),
    );
    unawaited(_tokens.saveUser({'id': u.id, 'email': u.email, 'role': '${j['role'] ?? ''}'}).catchError((Object _) {}));
    return u;
  }

  @override
  Future<User?> restoreSession() async {
    try {
      final access = _tokens.accessToken ?? await refreshTokens();
      if (access == null) return null;
      return await me();
    } on NetworkFailure {
      // Lab 12: сеть — не повод разлогинивать. Есть refresh-токен и профиль,
      // подтверждённый сервером раньше, — входим офлайн (кеш, очередь команд);
      // сессию проверит первый же запрос, когда сеть вернётся (401 → вход).
      final cached = await _tokens.readUser();
      if (cached != null && await _tokens.readRefresh() != null) {
        return User(
          id: cached['id'] ?? '',
          email: cached['email'] ?? '',
          role: UserRole.fromWire(cached['role']),
        );
      }
      rethrow;
    } on AppFailure {
      await _tokens.clear();
      return null;
    }
  }

  @override
  Future<User> signIn({required String email, required String password}) async {
    final pair = await _remote.login(email, password);
    await _tokens.saveTokens(access: pair.access, refresh: pair.refresh);
    return me();
  }

  @override
  Future<User> register({required String email, required String password}) async {
    await _remote.register(email, password);
    return signIn(email: email, password: password);
  }

  @override
  Future<User> me() async {
    var access = _tokens.accessToken;
    access ??= await refreshTokens();
    if (access == null) throw const UnauthorizedFailure();
    try {
      return _userFrom(await _remote.me(access));
    } on UnauthorizedFailure {
      final fresh = await refreshTokens();
      if (fresh == null) rethrow;
      return _userFrom(await _remote.me(fresh));
    }
  }

  @override
  Future<void> signOut({bool allDevices = false}) async {
    final access = _tokens.accessToken;
    final rt = await _tokens.readRefresh();
    try {
      // инвалидация на сервере; ошибка сети не мешает локальной очистке
      await _remote.logout(access: access, refreshToken: rt, all: allDevices);
    } catch (_) {
      // сервер недоступен — всё равно чистим локально
    } finally {
      await _tokens.clear();
    }
  }

  @override
  Future<List<SessionInfo>> sessions() async {
    final access = _tokens.accessToken ?? await refreshTokens();
    if (access == null) throw const UnauthorizedFailure();
    final raw = await _remote.sessions(access);
    return raw
        .map((j) => SessionInfo(
              id: '${j['id'] ?? ''}',
              device: j['device'] as String? ?? j['user_agent'] as String?,
              ip: j['ip'] as String?,
              createdAt: DateTime.tryParse('${j['created_at']}'),
              lastUsedAt: DateTime.tryParse('${j['last_used_at']}'),
              current: j['current'] == true,
            ))
        .toList();
  }

  Future<void> dispose() => _expired.close();
}
