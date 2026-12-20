import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Направление сообщения — входит в nonce и AAD, поэтому ответ устройства
/// нельзя «отразить» обратно как команду.
enum EnvelopeDirection {
  appToDevice(0x01),
  deviceToApp(0x02);

  const EnvelopeDirection(this.byte);
  final int byte;
}

class EnvelopeException implements Exception {
  const EnvelopeException(this.message);
  final String message;
  @override
  String toString() => 'EnvelopeException: $message';
}

class OpenedEnvelope {
  const OpenedEnvelope(this.payload, {this.counter, required this.encrypted});
  final Uint8List payload;
  final int? counter;
  final bool encrypted;
}

/// Шифрование на уровне приложения поверх BLE (Lab 8 advanced, Lab 10 п. 5).
///
/// Зачем, если у BLE есть pairing: «Just Works» не защищает от MITM, а
/// bonding у дешёвых устройств часто выключен. Поэтому команда и Wi-Fi-пароль
/// шифруются AES-256-GCM ключом, полученным при provisioning.
///
/// Формат конверта:
///   [0x00][открытые данные]                      — без шифрования (только dev)
///   [0x01][counter u32 LE][ciphertext][tag 16]   — AES-GCM
///   nonce = [direction][0×7][counter u32 LE], AAD = [0x01][direction][counter]
///
/// Защита от replay: счётчик монотонно растёт; получатель отбрасывает
/// сообщение с counter <= последнего принятого (см. [ReplayGuard]).
class SecureEnvelope {
  SecureEnvelope(List<int>? key)
      : _key = key == null ? null : SecretKey(List<int>.unmodifiable(key)) {
    if (key != null && key.length != 32) {
      throw ArgumentError.value(key.length, 'key', 'нужен ключ 32 байта (AES-256)');
    }
  }

  static const plainVersion = 0x00;
  static const gcmVersion = 0x01;
  static const tagLength = 16;

  final SecretKey? _key;
  final AesGcm _aes = AesGcm.with256bits();

  bool get hasKey => _key != null;

  static Uint8List _counterBytes(int counter) =>
      (ByteData(4)..setUint32(0, counter, Endian.little)).buffer.asUint8List();

  static List<int> _nonce(EnvelopeDirection d, int counter) =>
      [d.byte, 0, 0, 0, 0, 0, 0, 0, ..._counterBytes(counter)];

  static List<int> _aad(EnvelopeDirection d, int counter) =>
      [gcmVersion, d.byte, ..._counterBytes(counter)];

  Future<Uint8List> seal(
    List<int> payload, {
    required EnvelopeDirection direction,
    required int counter,
  }) async {
    final key = _key;
    if (key == null) return Uint8List.fromList([plainVersion, ...payload]);
    if (counter < 0 || counter > 0xFFFFFFFF) {
      throw ArgumentError.value(counter, 'counter', 'вне диапазона uint32');
    }
    final box = await _aes.encrypt(
      payload,
      secretKey: key,
      nonce: _nonce(direction, counter),
      aad: _aad(direction, counter),
    );
    return Uint8List.fromList(
        [gcmVersion, ..._counterBytes(counter), ...box.cipherText, ...box.mac.bytes]);
  }

  /// [requireEncrypted] — отклонять открытый конверт (устройство с ключом
  /// не должно принимать незашифрованные команды: иначе downgrade-атака).
  Future<OpenedEnvelope> open(
    List<int> bytes, {
    required EnvelopeDirection direction,
    bool requireEncrypted = false,
  }) async {
    if (bytes.isEmpty) throw const EnvelopeException('пустой конверт');
    switch (bytes[0]) {
      case plainVersion:
        if (requireEncrypted) throw const EnvelopeException('требуется шифрование');
        return OpenedEnvelope(Uint8List.fromList(bytes.sublist(1)), encrypted: false);
      case gcmVersion:
        final key = _key;
        if (key == null) throw const EnvelopeException('нет ключа для расшифровки');
        if (bytes.length < 1 + 4 + tagLength) throw const EnvelopeException('конверт обрезан');
        final counter =
            ByteData.sublistView(Uint8List.fromList(bytes.sublist(1, 5))).getUint32(0, Endian.little);
        final body = bytes.sublist(5, bytes.length - tagLength);
        final tag = bytes.sublist(bytes.length - tagLength);
        try {
          final clear = await _aes.decrypt(
            SecretBox(body, nonce: _nonce(direction, counter), mac: Mac(tag)),
            secretKey: key,
            aad: _aad(direction, counter),
          );
          return OpenedEnvelope(Uint8List.fromList(clear), counter: counter, encrypted: true);
        } on SecretBoxAuthenticationError {
          throw const EnvelopeException('подпись не сошлась (неверный ключ или данные изменены)');
        }
      default:
        throw EnvelopeException('неизвестная версия конверта: ${bytes[0]}');
    }
  }
}

/// Отбрасывает повторно присланные сообщения: принимается только счётчик
/// строго больше последнего принятого.
class ReplayGuard {
  ReplayGuard([this._last = 0]);
  int _last;

  int get last => _last;

  bool accept(int counter) {
    if (counter <= _last) return false;
    _last = counter;
    return true;
  }
}

/// Вывод ключей из секрета устройства (HKDF-SHA256). Один секрет — разные
/// ключи под разные задачи ([info]), чтобы компрометация одного не открывала
/// другой.
class DeviceKeys {
  const DeviceKeys._();

  static const provisioningInfo = 'miot-prov-v1';
  static const commandInfo = 'miot-ble-cmd-v1';

  static Future<Uint8List> derive({
    required String secret,
    required String deviceId,
    required String info,
  }) async {
    final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
    final key = await hkdf.deriveKey(
      secretKey: SecretKey(utf8.encode(secret)),
      nonce: utf8.encode(deviceId),
      info: utf8.encode(info),
    );
    return Uint8List.fromList(await key.extractBytes());
  }

  static Uint8List fromHex(String hex) {
    final clean = hex.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    if (clean.length.isOdd) throw const FormatException('нечётная длина hex-строки');
    return Uint8List.fromList([
      for (var i = 0; i < clean.length; i += 2) int.parse(clean.substring(i, i + 2), radix: 16),
    ]);
  }

  static String toHex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}
