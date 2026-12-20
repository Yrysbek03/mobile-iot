import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/ble/data/secure_envelope.dart';
import 'package:mobile/features/provisioning/domain/device_qr.dart';
import 'package:mobile/features/provisioning/domain/provisioning_models.dart';

const id = '3f2b8c1e-7a4d-4e9b-9c0a-1b2c3d4e5f60';

/// Строка, которую выдал backend/app/provisioning.py (qr_payload) — тот же
/// CRC обязан получиться и в приложении.
const fromBackend = 'MIOT:1|$id|s3cr3t-Value_x12345|ENV-1|aa';

void main() {
  group('DeviceQrPayload.parse', () {
    test('валидный код с backend разбирается', () {
      final r = DeviceQrPayload.parse(fromBackend);
      expect(r.isOk, isTrue);
      expect(r.payload!.deviceId, id);
      expect(r.payload!.claimSecret, 's3cr3t-Value_x12345');
      expect(r.payload!.model, 'ENV-1');
      expect(r.payload!.bleName, 'MIoT-Setup-4E5F60');
    });

    test('encode -> parse даёт исходные поля', () {
      final raw = DeviceQrPayload.encode(id, 'abcdefghijklmnop_-12', 'RELAY-1');
      expect(DeviceQrPayload.parse(raw).payload!.model, 'RELAY-1');
    });

    test('битый CRC', () {
      expect(DeviceQrPayload.parse(fromBackend.replaceFirst('|aa', '|ab')).error, QrError.badChecksum);
      // один изменённый символ секрета тоже ловится CRC
      expect(DeviceQrPayload.parse(fromBackend.replaceFirst('Value', 'Valve')).error, QrError.badChecksum);
    });

    test('чужой формат', () {
      for (final raw in ['https://example.com', 'WIFI:T:WPA;S:home;P:pass;;', '4607001234567', '', null]) {
        expect(DeviceQrPayload.parse(raw).error, QrError.foreign, reason: '$raw');
      }
    });

    test('неизвестная версия — отдельное сообщение «обновите приложение»', () {
      expect(DeviceQrPayload.parse('MIOT:2|$id|secret-secret-secret|ENV-1|00').error,
          QrError.unsupportedVersion);
      // v2 может иметь другое число полей — версия проверяется раньше структуры
      expect(DeviceQrPayload.parse('MIOT:2|$id|x').error, QrError.unsupportedVersion);
    });

    test('обрезанный код и неверный device_id', () {
      expect(DeviceQrPayload.parse('MIOT:1|$id|secret').error, QrError.malformed);
      expect(DeviceQrPayload.parse('MIOT:x|a|b|c|d').error, QrError.malformed);
      expect(DeviceQrPayload.parse(DeviceQrPayload.encode('dev-000', 'secret-secret-secret', 'ENV-1')).error,
          QrError.badDeviceId);
    });

    test('у каждой ошибки — понятный текст, не «Error»', () {
      for (final e in QrError.values) {
        expect(e.userMessage, isNot(contains('Error')));
        expect(e.userMessage.length, greaterThan(20));
      }
    });
  });

  test('CRC-8/SMBUS: контрольное значение "123456789" = 0xF4', () {
    expect(DeviceQrPayload.crc8(utf8.encode('123456789')), 0xF4);
  });

  test('ключ provisioning совпадает с ключом устройства (HKDF Dart == Python)', () async {
    // .venv/bin/python -c "from provisionable_device import derive_key; ..."
    final key = await DeviceKeys.derive(
      secret: 'mock-claim-secret-0001',
      deviceId: '5e1f0c2a-9b7d-4c3e-8a61-0d2e4f6a8b9c',
      info: DeviceKeys.provisioningInfo,
    );
    expect(DeviceKeys.toHex(key), 'f81518ec2e02d741d661afde8c27b92663f7cf10f3bf2323f077466f4784cfd5');
  });

  test('после claim переходим по device_key — по нему список хранит устройства', () {
    final d = ClaimedDevice.fromJson({'id': id, 'device_key': 'p-3f2b8c1e7a', 'name': 'X'});
    expect(d.id, 'p-3f2b8c1e7a');
  });
}
