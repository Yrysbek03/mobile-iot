import 'package:freezed_annotation/freezed_annotation.dart';

part 'auth_entities.freezed.dart';

enum UserRole {
  owner,
  operator,
  viewer,
  unknown;

  static UserRole fromWire(Object? v) => switch ('$v'.toLowerCase()) {
        'owner' || 'admin' => UserRole.owner,
        'operator' => UserRole.operator,
        'viewer' => UserRole.viewer,
        _ => UserRole.unknown,
      };

  /// Только UX-подсказка! Настоящая проверка прав — на сервере (RBAC).
  bool get canControl => this == UserRole.owner || this == UserRole.operator;
  bool get canEditSettings => this == UserRole.owner;
}

@freezed
abstract class User with _$User {
  const factory User({
    required String id,
    required String email,
    @Default(UserRole.unknown) UserRole role,
  }) = _User;
}

@freezed
abstract class SessionInfo with _$SessionInfo {
  const factory SessionInfo({
    required String id,
    String? device,
    String? ip,
    DateTime? createdAt,
    DateTime? lastUsedAt,
    @Default(false) bool current,
  }) = _SessionInfo;
}

sealed class AuthState {
  const AuthState();
}

/// Ещё не знаем (идёт восстановление сессии при старте).
final class AuthUnknown extends AuthState {
  const AuthUnknown();
}

final class Unauthenticated extends AuthState {
  const Unauthenticated({this.reason});
  final String? reason;
}

final class Authenticated extends AuthState {
  const Authenticated(this.user);
  final User user;
}
