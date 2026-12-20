import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/app_failure.dart';
import '../domain/auth_entities.dart';
import '../domain/auth_repository.dart';

class AuthController extends StateNotifier<AuthState> {
  AuthController(this._repo, {this.beforeSignOut, this.beforeSignIn}) : super(const AuthUnknown()) {
    _expiredSub = _repo.sessionExpired.listen((_) {
      if (mounted) state = const Unauthenticated(reason: 'Сессия истекла. Войдите снова.');
    });
    unawaited(bootstrap());
  }

  final AuthRepository _repo;
  StreamSubscription<void>? _expiredSub;

  /// Lab 11: отвязать push-токен, ПОКА access-токен ещё действует.
  final Future<void> Function()? Function()? beforeSignOut;

  /// Final: вызывается ДО перехода в Authenticated (экраны не успеют показать чужой кеш):
  /// здесь стирается локальный кеш, если вошёл другой пользователь.
  /// [restored] — сессия восстановлена при запуске (тот же пользователь, что и раньше).
  final Future<void> Function(User user, {required bool restored})? beforeSignIn;

  Future<void> _enter(User user, {bool restored = false}) async {
    await beforeSignIn?.call(user, restored: restored);
    if (mounted) state = Authenticated(user);
  }

  Future<void> bootstrap() async {
    try {
      final user = await RefreshSession(_repo)();
      if (!mounted) return;
      if (user == null) {
        state = const Unauthenticated();
      } else {
        await _enter(user, restored: true);
      }
    } on NetworkFailure {
      if (mounted) {
        state = const Unauthenticated(reason: 'Нет связи с сервером — не удалось восстановить сессию.');
      }
    } catch (_) {
      if (mounted) state = const Unauthenticated();
    }
  }

  /// Ошибки пробрасываются в UI (экран входа показывает текст).
  Future<void> signIn(String email, String password) async {
    await _enter(await SignIn(_repo)(email, password));
  }

  Future<void> register(String email, String password) async {
    await _enter(await _repo.register(email: email.trim(), password: password));
  }

  Future<void> signOut({bool allDevices = false}) async {
    try {
      await beforeSignOut?.call()?.call().timeout(const Duration(seconds: 5));
    } catch (_) {
      // нет сети — выходим всё равно; токен на сервере удалит FCM (UNREGISTERED)
    }
    await SignOut(_repo)(allDevices: allDevices);
    state = const Unauthenticated();
  }

  /// Перечитать роль с сервера (роль не кешируется навсегда).
  Future<void> refreshUser() async {
    try {
      final u = await _repo.me();
      if (mounted) state = Authenticated(u);
    } on UnauthorizedFailure {
      if (mounted) state = const Unauthenticated(reason: 'Сессия истекла.');
    }
  }

  @override
  void dispose() {
    _expiredSub?.cancel();
    super.dispose();
  }
}
