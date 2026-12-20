import 'auth_entities.dart';

abstract interface class AuthRepository {
  /// Восстановить сессию по refresh-токену из secure storage.
  /// null — сессии нет или она отозвана.
  Future<User?> restoreSession();

  Future<User> signIn({required String email, required String password});

  Future<User> register({required String email, required String password});

  /// Logout: инвалидация на сервере + очистка secure storage.
  Future<void> signOut({bool allDevices = false});

  /// Актуальный пользователь и роль (роль НЕ кешируется навсегда).
  Future<User> me();

  Future<List<SessionInfo>> sessions();

  /// Событие «сессия истекла/отозвана» (refresh не удался).
  Stream<void> get sessionExpired;
}

/// Use cases — тонкие обёртки, чтобы UI зависел от действий, а не от деталей.
class SignIn {
  const SignIn(this._repo);
  final AuthRepository _repo;
  Future<User> call(String email, String password) =>
      _repo.signIn(email: email.trim(), password: password);
}

class SignOut {
  const SignOut(this._repo);
  final AuthRepository _repo;
  Future<void> call({bool allDevices = false}) => _repo.signOut(allDevices: allDevices);
}

class RefreshSession {
  const RefreshSession(this._repo);
  final AuthRepository _repo;
  Future<User?> call() => _repo.restoreSession();
}
