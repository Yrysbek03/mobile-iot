import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// Ошибка разбора значения характеристики (не та длина и т.п.).
class GattDecodeException implements Exception {
  const GattDecodeException(this.message);
  final String message;
  @override
  String toString() => 'GattDecodeException: $message';
}

/// Декодирование характеристик по спецификации Bluetooth SIG (GATT
/// Specification Supplement). Все многобайтовые числа — LITTLE-endian.
///
/// Проверка endianness: 22.50 °C = 2250 = 0x08CA -> в эфире байты [0xCA, 0x08].
/// Если прочитать их как big-endian, получится 0xCA08 = -13816 -> «-138.16 °C».
/// Обратная ошибка (устройство шлёт big-endian [0x00, 0x17] = 23) даёт при
/// LE-чтении 0x1700 = 5888 — те самые «5888 °C» из списка типичных ошибок.
class GattCodec {
  const GattCodec._();

  /// Temperature 0x2A6E: sint16, шаг 0.01 °C. 0x8000 — «значение неизвестно».
  static double? decodeTemperature(List<int> bytes) {
    final raw = _int16(bytes, 'temperature');
    if (raw == -32768) return null;
    return raw / 100.0;
  }

  /// Humidity 0x2A6F: uint16, шаг 0.01 %. 0xFFFF — «значение неизвестно».
  static double? decodeHumidity(List<int> bytes) {
    final raw = _uint16(bytes, 'humidity');
    if (raw == 0xFFFF) return null;
    return raw / 100.0;
  }

  /// Battery Level 0x2A19: uint8, проценты 0..100.
  static int decodeBatteryLevel(List<int> bytes) {
    if (bytes.isEmpty) throw const GattDecodeException('battery: пустое значение');
    final v = bytes[0] & 0xFF;
    if (v > 100) throw GattDecodeException('battery: $v% вне диапазона 0..100');
    return v;
  }

  /// Строки Device Information (UTF-8, возможен завершающий NUL).
  static String decodeString(List<int> bytes) {
    final end = bytes.indexOf(0);
    return utf8.decode(end < 0 ? bytes : bytes.sublist(0, end), allowMalformed: true).trim();
  }

  static Uint8List encodeTemperature(double? celsius) {
    final raw = celsius == null ? -32768 : (celsius * 100).round().clamp(-32767, 32767);
    return (ByteData(2)..setInt16(0, raw, Endian.little)).buffer.asUint8List();
  }

  static Uint8List encodeHumidity(double? percent) {
    final raw = percent == null ? 0xFFFF : (percent * 100).round().clamp(0, 0xFFFE);
    return (ByteData(2)..setUint16(0, raw, Endian.little)).buffer.asUint8List();
  }

  static Uint8List encodeBatteryLevel(int percent) =>
      Uint8List.fromList([percent.clamp(0, 100)]);

  static int _int16(List<int> b, String what) {
    if (b.length < 2) throw GattDecodeException('$what: нужно 2 байта, получено ${b.length}');
    return ByteData.sublistView(Uint8List.fromList(b.sublist(0, 2))).getInt16(0, Endian.little);
  }

  static int _uint16(List<int> b, String what) {
    if (b.length < 2) throw GattDecodeException('$what: нужно 2 байта, получено ${b.length}');
    return ByteData.sublistView(Uint8List.fromList(b.sublist(0, 2))).getUint16(0, Endian.little);
  }
}

/// Оценка расстояния по RSSI (log-distance path loss):
///   d = 10 ^ ((txPower - rssi) / (10 * n))
/// [txPower] — RSSI на 1 м (обычно около -59 дБм), [n] — показатель среды
/// (2 — открытое пространство, 3–4 — помещение со стенами). Это ОЦЕНКА:
/// точность ±50 %, годится для «рядом / в комнате / далеко».
double estimateDistanceMeters(int rssi, {int txPower = -59, double n = 2.2}) {
  if (rssi >= 0) return 0;
  final d = math.pow(10, (txPower - rssi) / (10 * n)).toDouble();
  return double.parse(d.toStringAsFixed(1));
}
