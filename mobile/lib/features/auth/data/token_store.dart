import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Абстракция защищённого хранилища (для подмены в тестах).
abstract interface class SecureKeyValue {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class FlutterSecureKeyValue implements SecureKeyValue {
  FlutterSecureKeyValue()
      : _s = const FlutterSecureStorage(
          // Android: Keystore + EncryptedSharedPreferences
          aOptions: AndroidOptions(encryptedSharedPreferences: true),
          // iOS: Keychain, доступно после первой разблокировки, без бэкапа
          iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
        );

  final FlutterSecureStorage _s;

  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _s.delete(key: key);
}

/// access-токен — ТОЛЬКО в памяти (живёт 15 мин, на диск не попадает);
/// refresh-токен — в Keystore/Keychain через secure storage.
class TokenStore {
  TokenStore(this._storage);

  static const refreshKey = 'auth.refresh_token';

  final SecureKeyValue _storage;
  String? _access;

  String? get accessToken => _access;

  /// Всегда из хранилища (Lab 12): фоновая синхронизация (workmanager, свой
  /// изолят) могла ротировать refresh — устаревшая копия в памяти при
  /// следующем refresh сработала бы как reuse и отозвала бы сессию.
  Future<String?> readRefresh() => _storage.read(refreshKey);

  Future<void> saveTokens({required String access, String? refresh}) async {
    _access = access;
    if (refresh != null && refresh.isNotEmpty) {
      await _storage.write(refreshKey, refresh); // ротация: новый refresh заменяет старый
    }
  }

  /// Lab 12: последний подтверждённый сервером профиль — чтобы холодный
  /// старт без сети открыл приложение с кешем, а не экран входа.
  static const userKey = 'auth.user';

  Future<void> saveUser(Map<String, String> user) => _storage.write(userKey, jsonEncode(user));

  Future<Map<String, String>?> readUser() async {
    final raw = await _storage.read(userKey);
    if (raw == null) return null;
    try {
      return Map<String, String>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
  }

  Future<void> clear() async {
    _access = null;
    await _storage.delete(refreshKey);
    await _storage.delete(userKey);
  }
}
