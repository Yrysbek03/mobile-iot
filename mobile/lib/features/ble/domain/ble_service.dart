import 'gatt_codec.dart';

enum BleAdapterState { unknown, unsupported, off, on }

/// Состояние разрешений Bluetooth.
///  * [denied] — можно спросить ещё раз;
///  * [permanentlyDenied] — системный диалог больше не покажется, только
///    «Открыть настройки» (иначе приложение «мёртвое», типичная ошибка №7);
///  * [restricted] — запрещено политикой устройства (iOS/MDM).
enum BlePermissionStatus { granted, denied, permanentlyDenied, restricted }

enum BleErrorCode {
  unsupported,
  adapterOff,
  permissionDenied,
  permissionPermanentlyDenied,
  deviceNotFound,
  connectFailed,
  timeout,
  disconnected,
  profileMismatch,
  writeFailed,
  protocol,
}

class BleException implements Exception {
  const BleException(this.code, this.message, {this.platformCode});
  final BleErrorCode code;
  final String message;

  /// Код стека, если он есть (например, Android GATT 133).
  final int? platformCode;

  /// Android GATT_ERROR 133 — «общая» ошибка стека, обычно лечится повтором
  /// после паузы и закрытия предыдущего GATT-клиента.
  bool get isGatt133 => platformCode == 133;

  /// Имеет ли смысл повторить попытку автоматически.
  bool get isTransient =>
      code == BleErrorCode.connectFailed ||
      code == BleErrorCode.timeout ||
      code == BleErrorCode.disconnected;

  String get userMessage => switch (code) {
        BleErrorCode.unsupported => 'На этом устройстве нет Bluetooth LE.',
        BleErrorCode.adapterOff => 'Bluetooth выключен. Включите его, чтобы найти устройство.',
        BleErrorCode.permissionDenied =>
          'Нужно разрешение на поиск устройств поблизости.',
        BleErrorCode.permissionPermanentlyDenied =>
          'Доступ к Bluetooth запрещён. Разрешите его в настройках приложения.',
        BleErrorCode.deviceNotFound =>
          'Устройство не найдено. Поднесите телефон ближе и проверьте питание устройства.',
        BleErrorCode.connectFailed => 'Не удалось подключиться к устройству. Повторите попытку.',
        BleErrorCode.timeout => 'Устройство не ответило вовремя.',
        BleErrorCode.disconnected => 'Связь с устройством потеряна.',
        BleErrorCode.profileMismatch => 'Это устройство не поддерживается приложением.',
        BleErrorCode.writeFailed => 'Не удалось отправить данные устройству.',
        BleErrorCode.protocol => 'Устройство прислало некорректный ответ.',
      };

  @override
  String toString() =>
      'BleException(${code.name}${platformCode == null ? '' : ', status=$platformCode'}): $message';
}

/// Результат сканирования. [remoteId] — дескриптор для connect() в рамках
/// текущей сессии (MAC на Android / UUID на iOS), идентичностью устройства
/// он НЕ является.
class BleScanResult {
  const BleScanResult({
    required this.remoteId,
    required this.name,
    required this.rssi,
    this.serviceUuids = const [],
    this.connectable = true,
  });

  final String remoteId;
  final String name;
  final int rssi;
  final List<String> serviceUuids;
  final bool connectable;

  double get distanceMeters => estimateDistanceMeters(rssi);

  /// 0..4 «палочки» уровня сигнала.
  int get signalBars {
    if (rssi >= -55) return 4;
    if (rssi >= -67) return 3;
    if (rssi >= -78) return 2;
    if (rssi >= -90) return 1;
    return 0;
  }
}

abstract interface class BlePermissions {
  Future<BlePermissionStatus> status();
  Future<BlePermissionStatus> request();

  /// Открыть системные настройки приложения (для permanentlyDenied).
  Future<bool> openSettings();
}

/// Транспорт BLE. Реализации: flutter_blue_plus (телефон), GATT-мост к
/// Python-симулятору (эмулятор) и in-process fake (тесты, путь D силлабуса).
abstract interface class BleService {
  Stream<BleAdapterState> get adapterState;
  Future<BleAdapterState> currentAdapterState();

  /// Попросить включить адаптер (Android). false — пользователь отказался
  /// или платформа не умеет (iOS: только вручную).
  Future<bool> requestEnable();

  /// Скан ТОЛЬКО с фильтром по service UUID. Поток завершается по [timeout]
  /// или после [stopScan]; каждый элемент — актуальный список найденных.
  Stream<List<BleScanResult>> scan({
    required List<String> withServices,
    Duration timeout = const Duration(seconds: 10),
  });

  Future<void> stopScan();
  bool get isScanning;

  /// Одна попытка подключения (ретраи — уровнем выше, в сессии).
  Future<BleConnection> connect(String remoteId, {Duration timeout = const Duration(seconds: 10)});
}

abstract interface class BleConnection {
  String get remoteId;

  /// Текущий ATT MTU (23 до согласования). Полезная нагрузка = mtu - 3.
  int get mtu;

  bool get isConnected;

  /// Срабатывает один раз при потере связи (не при нашем disconnect()).
  Future<void> get onLost;

  Future<int> requestMtu(int desired);

  /// UUID сервисов -> UUID их характеристик.
  Future<Map<String, List<String>>> discover();

  Future<List<int>> read(String service, String characteristic);

  Future<void> write(
    String service,
    String characteristic,
    List<int> value, {
    bool withoutResponse = false,
  });

  /// Включает notify (запись 0x0001 в CCCD) и возвращает поток значений.
  /// Future завершается, когда подписка подтверждена устройством.
  Future<Stream<List<int>>> subscribe(String service, String characteristic);

  Future<int?> readRssi();

  Future<void> disconnect();
}
