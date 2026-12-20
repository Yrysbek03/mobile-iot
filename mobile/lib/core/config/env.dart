import 'package:flutter/foundation.dart' show kDebugMode;

/// Конфигурация через --dart-define (base URL не захардкожен, Lab 4).
///
///   flutter run --dart-define=API_BASE_URL=http://10.0.2.2:8000
///   flutter run --dart-define=USE_MOCK=true          # режим Lab 3
///   flutter run --dart-define=REALTIME=mqtt          # Lab 6 (по умолчанию ws)
///
/// Android-эмулятор: 10.0.2.2; физический телефон: LAN-IP компьютера.
class Env {
  const Env._();

  static const apiBaseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'http://10.0.2.2:8000',
  );
  static const apiPrefix =
      String.fromEnvironment('API_PREFIX', defaultValue: '/api/v1');

  static const useMock = bool.fromEnvironment('USE_MOCK');

  /// ws | mqtt | none
  static const realtime =
      String.fromEnvironment('REALTIME', defaultValue: 'ws');

  static const wsPath =
      String.fromEnvironment('WS_PATH', defaultValue: '/ws/telemetry');

  static const mqttHost =
      String.fromEnvironment('MQTT_HOST', defaultValue: '10.0.2.2');
  static const mqttPort = int.fromEnvironment('MQTT_PORT', defaultValue: 1883);
  static const mqttTls = bool.fromEnvironment('MQTT_TLS');
  static const mqttUser =
      String.fromEnvironment('MQTT_USER', defaultValue: 'mobile');
  static const mqttPassword =
      String.fromEnvironment('MQTT_PASSWORD', defaultValue: 'mobile-pass');
  static const tenant = String.fromEnvironment('TENANT', defaultValue: 't1');

  /// Эксперимент Lab 7a: --dart-define=THROTTLE=false
  static const throttleUi = bool.fromEnvironment('THROTTLE', defaultValue: true);

  /// Только для замера батареи Lab 12 (13c, «до»): не закрывать WS/MQTT в
  /// фоне. По умолчанию false — в фоне соединение закрывается.
  static const keepRealtimeInBackground = bool.fromEnvironment('KEEP_REALTIME_IN_BG');

  // ---------------------------------------------------------------- Lab 8: BLE
  static const _ble = String.fromEnvironment('BLE');

  /// real — flutter_blue_plus (телефон); sim — GATT-мост к Python-симулятору
  /// (эмулятор); fake — периферия в памяти. По умолчанию: fake в USE_MOCK,
  /// иначе real.
  static String get bleMode => _ble.isNotEmpty ? _ble : (useMock ? 'fake' : 'real');

  static const bleSimHost =
      String.fromEnvironment('BLE_SIM_HOST', defaultValue: '10.0.2.2');
  static const bleSimPort = int.fromEnvironment('BLE_SIM_PORT', defaultValue: 8766);

  /// Lab 10: устройство в режиме настройки (simulator/provisionable_device.py).
  static const bleProvSimPort = int.fromEnvironment('BLE_PROV_SIM_PORT', defaultValue: 8767);

  /// Учебный ключ AES-256 для команд по BLE, пока устройство не добавлено
  /// через provisioning (Lab 10) — тогда ключ выводится из claim_secret.
  ///
  /// Lab 11 (анализ APK): общий ключ стенда попадал в release-сборку строкой.
  /// Теперь он есть только в debug (kDebugMode — константа, в release ветка
  /// и строка вырезаются компилятором); в release — только из --dart-define.
  static const _bleKeyDefine = String.fromEnvironment('BLE_KEY_HEX');
  static String get bleDemoKeyHex => _bleKeyDefine.isNotEmpty
      ? _bleKeyDefine
      : (kDebugMode ? '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f' : '');

  // ---------------------------------------------------------------- Lab 9
  /// Замер рендеринга графика: сколько точек отдать БЕЗ downsampling
  /// (--dart-define=CHART_BENCH_POINTS=5000, только в режиме mock).
  static const chartBenchPoints = int.fromEnvironment('CHART_BENCH_POINTS');

  // ---------------------------------------------------------------- Lab 11
  /// HTTPS включает SPKI pinning (lib/core/security/pins.dart).
  static bool get tlsApi => apiBaseUrl.startsWith('https://');

  /// Эксперимент с mitmproxy: host:port (Dart не использует системный прокси).
  static const httpProxy = String.fromEnvironment('HTTP_PROXY');

  static String get wsUrl {
    final u = Uri.parse(apiBaseUrl);
    return u
        .replace(scheme: u.scheme == 'https' ? 'wss' : 'ws', path: wsPath)
        .toString();
  }
}
