import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// Несекретные настройки. Токены здесь НЕ хранятся (только secure storage).
class AppPrefs {
  AppPrefs(this._p);
  final SharedPreferences _p;

  static const _theme = 'ui.theme_mode';
  static const _bio = 'security.biometric_enabled';
  static const _install = 'app.install_id';

  ThemeMode get themeMode => ThemeMode.values.firstWhere(
        (m) => m.name == _p.getString(_theme),
        orElse: () => ThemeMode.system,
      );
  Future<void> setThemeMode(ThemeMode m) => _p.setString(_theme, m.name);

  bool get biometricEnabled => _p.getBool(_bio) ?? false;
  Future<void> setBiometricEnabled(bool v) => _p.setBool(_bio, v);

  // Lab 8: режим «Локально» и дескриптор последнего BLE-устройства
  // (не идентичность устройства — только подсказка для быстрого reconnect).
  static const _transportLocal = 'ble.transport_local';
  static const _bleRemote = 'ble.remote_id';

  bool get transportLocal => _p.getBool(_transportLocal) ?? false;
  Future<void> setTransportLocal(bool v) => _p.setBool(_transportLocal, v);

  String? get bleRemoteId => _p.getString(_bleRemote);
  void setBleRemoteId(String? id) {
    if (id == null) {
      _p.remove(_bleRemote);
    } else {
      _p.setString(_bleRemote, id);
    }
  }

  /// Final: чей локальный кеш (drift) лежит на телефоне. При входе ДРУГОГО пользователя кеш,
  /// очередь и курсор sync стираются — даже если прежний не нажимал «Выйти» (сессия истекла).
  static const _cacheOwner = 'cache.owner_user_id';
  String? get cacheOwner => _p.getString(_cacheOwner);
  Future<void> setCacheOwner(String? id) =>
      id == null ? _p.remove(_cacheOwner) : _p.setString(_cacheOwner, id);

  /// Уникальный id установки -> уникальный MQTT clientId.
  String get installId {
    final existing = _p.getString(_install);
    if (existing != null) return existing;
    final id = const Uuid().v4().substring(0, 8);
    _p.setString(_install, id);
    return id;
  }
}
