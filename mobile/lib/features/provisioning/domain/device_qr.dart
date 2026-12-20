import 'dart:convert';

/// Почему строка из камеры не является QR-кодом нашего устройства.
enum QrError {
  /// Чужой QR: ссылка, Wi-Fi-код, товарный штрихкод.
  foreign,

  /// Наш префикс, но поля не разбираются (обрезан, лишние разделители).
  malformed,

  /// Формат новее, чем умеет эта версия приложения.
  unsupportedVersion,

  /// Контрольная сумма не сошлась: код повреждён или распознан с ошибкой.
  badChecksum,

  /// device_id не UUID.
  badDeviceId;

  String get userMessage => switch (this) {
    QrError.foreign => 'Это не QR-код устройства. Найдите наклейку на корпусе или в инструкции.',
    QrError.malformed => 'QR-код устройства прочитан не полностью. Наведите камеру ещё раз.',
    QrError.unsupportedVersion => 'Устройство новее приложения. Обновите приложение и повторите.',
    QrError.badChecksum =>
      'QR-код повреждён или прочитан с ошибкой. Протрите наклейку и наведите камеру ещё раз.',
    QrError.badDeviceId => 'QR-код устройства повреждён (неверный идентификатор).',
  };
}

class QrParseResult {
  const QrParseResult._(this.payload, this.error);
  const QrParseResult.ok(DeviceQrPayload p) : this._(p, null);
  const QrParseResult.fail(QrError e) : this._(null, e);

  final DeviceQrPayload? payload;
  final QrError? error;
  bool get isOk => payload != null;
}

/// QR на корпусе: `MIOT:1|<device_id>|<claim_secret>|<model>|<crc8>`.
///
/// * версия — с первого дня, иначе смена формата сломает выпущенные устройства;
/// * `device_id` не секрет (его видно в эфире), поэтому рядом одноразовый
///   `claim_secret` — без него привязать устройство нельзя;
/// * CRC-8 ловит ошибку распознавания до похода в сеть.
class DeviceQrPayload {
  const DeviceQrPayload({
    required this.version,
    required this.deviceId,
    required this.claimSecret,
    required this.model,
  });

  static const prefix = 'MIOT:';
  static const supportedVersion = 1;
  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
  static final _secret = RegExp(r'^[A-Za-z0-9_-]{16,128}$');
  static final _model = RegExp(r'^[A-Za-z0-9_.-]{1,24}$');

  final int version;
  final String deviceId;
  final String claimSecret;
  final String model;

  /// Имя в BLE-рекламе: MIoT-Setup-<последние 6 hex device_id>. По нему
  /// среди нескольких устройств в режиме настройки выбирается нужное.
  String get bleName => 'MIoT-Setup-${deviceId.replaceAll('-', '').substring(26).toUpperCase()}';

  String get shortId => deviceId.substring(deviceId.length - 4).toUpperCase();

  static QrParseResult parse(String? raw) {
    final s = raw?.trim() ?? '';
    if (!s.startsWith(prefix)) return const QrParseResult.fail(QrError.foreign);
    final parts = s.substring(prefix.length).split('|');
    if (parts.isEmpty) return const QrParseResult.fail(QrError.malformed);
    final version = int.tryParse(parts[0]);
    if (version == null) return const QrParseResult.fail(QrError.malformed);
    // Версию проверяем ДО структуры: у v2 может быть другое число полей
    if (version > supportedVersion) return const QrParseResult.fail(QrError.unsupportedVersion);
    if (version < 1 || parts.length != 5) return const QrParseResult.fail(QrError.malformed);
    final crc = int.tryParse(parts[4], radix: 16);
    if (crc == null || parts[4].length != 2) return const QrParseResult.fail(QrError.malformed);
    if (crc8(utf8.encode(parts.sublist(0, 4).join('|'))) != crc) {
      return const QrParseResult.fail(QrError.badChecksum);
    }
    if (!_uuid.hasMatch(parts[1])) return const QrParseResult.fail(QrError.badDeviceId);
    if (!_secret.hasMatch(parts[2]) || !_model.hasMatch(parts[3])) {
      return const QrParseResult.fail(QrError.malformed);
    }
    return QrParseResult.ok(
      DeviceQrPayload(version: version, deviceId: parts[1], claimSecret: parts[2], model: parts[3]),
    );
  }

  /// Обратная операция (тесты, «завод» в мок-режиме).
  static String encode(String deviceId, String claimSecret, String model) {
    final body = '$supportedVersion|$deviceId|$claimSecret|$model';
    return '$prefix$body|${crc8(utf8.encode(body)).toRadixString(16).padLeft(2, '0')}';
  }

  /// CRC-8/SMBUS: poly 0x07, init 0x00 (тот же, что в backend/app/provisioning.py).
  static int crc8(List<int> data) {
    var crc = 0;
    for (final b in data) {
      crc ^= b;
      for (var i = 0; i < 8; i++) {
        crc = (crc & 0x80) != 0 ? ((crc << 1) ^ 0x07) & 0xFF : (crc << 1) & 0xFF;
      }
    }
    return crc;
  }
}
