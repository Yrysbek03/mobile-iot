import 'dart:async';

import '../../../core/errors/app_failure.dart';
import '../domain/auth_entities.dart';
import '../domain/auth_repository.dart';

/// Заглушка для режима USE_MOCK (Lab 3: «Войти» просто ставит флаг).
/// email вида viewer@... даёт роль viewer — удобно показать UX ролей.
class MockAuthRepository implements AuthRepository {
  User? _user;
  final _expired = StreamController<void>.broadcast();

  @override
  Stream<void> get sessionExpired => _expired.stream;

  UserRole _roleFor(String email) {
    final e = email.toLowerCase();
    if (e.startsWith('viewer')) return UserRole.viewer;
    if (e.startsWith('operator')) return UserRole.operator;
    return UserRole.owner;
  }

  @override
  Future<User?> restoreSession() async => _user;

  @override
  Future<User> signIn({required String email, required String password}) async {
    await Future<void>.delayed(const Duration(milliseconds: 400));
    if (password == 'wrong-password') {
      throw const UnauthorizedFailure(debugMessage: 'bad credentials');
    }
    return _user = User(id: 'u1', email: email, role: _roleFor(email));
  }

  @override
  Future<User> register({required String email, required String password}) =>
      signIn(email: email, password: password);

  @override
  Future<void> signOut({bool allDevices = false}) async => _user = null;

  @override
  Future<User> me() async => _user ?? (throw const UnauthorizedFailure());

  @override
  Future<List<SessionInfo>> sessions() async => [
        SessionInfo(id: 's1', device: 'Этот телефон', current: true, lastUsedAt: DateTime.now()),
        SessionInfo(id: 's2', device: 'Pixel 7 (эмулятор)', lastUsedAt: DateTime.now().subtract(const Duration(days: 2))),
      ];
}
