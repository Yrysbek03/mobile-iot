import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/ble/domain/fragmenter.dart';
import 'package:mobile/features/ble/domain/gatt_codec.dart';
import 'package:mobile/features/ble/domain/gatt_profile.dart';

/// Эталонные байты — в том виде, как их показывает nRF Connect
/// (поле Value характеристики, hex, порядок «как в эфире»).
void main() {
  group('Temperature 0x2A6E: sint16 LE, 0.01 °C', () {
    test('22.50 °C = 0x08CA -> байты CA 08', () {
      expect(GattCodec.decodeTemperature([0xCA, 0x08]), 22.50);
    });

    test('отрицательная: -5.00 °C = 0xFE0C -> байты 0C FE', () {
      expect(GattCodec.decodeTemperature([0x0C, 0xFE]), -5.00);
    });

    test('граница: -40.00 °C и +85.00 °C', () {
      expect(GattCodec.decodeTemperature([0x60, 0xF0]), -40.00);
      expect(GattCodec.decodeTemperature([0x34, 0x21]), 85.00);
    });

    test('0x8000 — «значение неизвестно» -> null, а не -327.68', () {
      expect(GattCodec.decodeTemperature([0x00, 0x80]), isNull);
    });

    test('неверный endianness даёт абсурд: CA 08 как big-endian = -138.16', () {
      const bytes = [0xCA, 0x08];
      final wrong = ((bytes[0] << 8) | bytes[1]).toSigned(16) / 100;
      expect(wrong, -138.16);
      expect(GattCodec.decodeTemperature(bytes), isNot(wrong));
    });

    test('«5888 °C»: устройство прислало 23 в big-endian (00 17)', () {
      // при корректном LE-чтении это 0x1700 = 5888 сотых -> 58.88;
      // без масштаба 0.01 получились бы те самые 5888.
      expect(GattCodec.decodeTemperature([0x00, 0x17]), 58.88);
    });

    test('1 байт -> GattDecodeException, а не RangeError', () {
      expect(() => GattCodec.decodeTemperature([0x01]), throwsA(isA<GattDecodeException>()));
    });
  });

  group('Humidity 0x2A6F: uint16 LE, 0.01 %', () {
    test('41.12 % = 0x1010 -> байты 10 10', () {
      expect(GattCodec.decodeHumidity([0x10, 0x10]), 41.12);
    });

    test('100.00 % = 0x2710 -> 10 27; старший бит не знак', () {
      expect(GattCodec.decodeHumidity([0x10, 0x27]), 100.00);
      // 0x9C40 = 40000 -> 400.00: uint16, не отрицательное число
      expect(GattCodec.decodeHumidity([0x40, 0x9C]), 400.00);
    });

    test('0xFFFF — неизвестно', () {
      expect(GattCodec.decodeHumidity([0xFF, 0xFF]), isNull);
    });
  });

  group('Battery 0x2A19 и строки Device Information', () {
    test('uint8: 0x57 = 87 %', () {
      expect(GattCodec.decodeBatteryLevel([0x57]), 87);
    });

    test('значение > 100 и пустое — ошибка', () {
      expect(() => GattCodec.decodeBatteryLevel([0xFF]), throwsA(isA<GattDecodeException>()));
      expect(() => GattCodec.decodeBatteryLevel([]), throwsA(isA<GattDecodeException>()));
    });

    test('UTF-8 строка с завершающим NUL', () {
      expect(GattCodec.decodeString([...utf8.encode('MIoT Lab'), 0, 0]), 'MIoT Lab');
      expect(GattCodec.decodeString(utf8.encode('1.4.2')), '1.4.2');
    });
  });

  test('encode/decode — взаимно обратны', () {
    for (final t in [-40.0, -0.01, 0.0, 22.5, 84.99]) {
      expect(GattCodec.decodeTemperature(GattCodec.encodeTemperature(t)), t);
    }
    expect(GattCodec.decodeTemperature(GattCodec.encodeTemperature(null)), isNull);
    expect(GattCodec.decodeHumidity(GattCodec.encodeHumidity(55.55)), 55.55);
  });

  test('UUID: 16-битные приводятся к полным, регистр не важен', () {
    expect(GattUuids.normalize('181A'), '0000181a-0000-1000-8000-00805f9b34fb');
    expect(GattUuids.normalize('0x2a6e'), GattUuids.temperature);
    expect(GattUuids.normalize('6E400001-B5A3-F393-E0A9-E50E24DCCA9E'), GattUuids.commandService);
  });

  test('оценка расстояния по RSSI: 1 м при -59 дБм, дальше — больше', () {
    expect(estimateDistanceMeters(-59), 1.0);
    expect(estimateDistanceMeters(-80), greaterThan(estimateDistanceMeters(-65)));
    expect(estimateDistanceMeters(-40), lessThan(1.0));
  });

  group('фрагментация под MTU', () {
    final message = List<int>.generate(62, (i) => i);

    test('MTU 23: кадры не длиннее 20 байт, сборка возвращает исходное', () {
      final frames = Fragmenter.split(message, mtu: 23);
      expect(frames.length, 4); // 17 + 19 + 19 + 7
      expect(frames.every((f) => f.length <= 20), isTrue);
      final r = Reassembler();
      List<int>? out;
      for (final f in frames) {
        out = r.add(f);
      }
      expect(out, message);
    });

    test('MTU 185: то же сообщение — один кадр', () {
      final frames = Fragmenter.split(message, mtu: 185);
      expect(frames.length, 1);
      expect(Reassembler().add(frames.single), message);
    });

    test('потерянный кадр обнаруживается', () {
      final frames = Fragmenter.split(message, mtu: 23);
      final r = Reassembler()..add(frames[0]);
      expect(() => r.add(frames[2]), throwsA(isA<ReassemblyException>()));
      expect(r.inProgress, isFalse);
    });

    test('продолжение без начала и обрезанное сообщение — ошибка', () {
      final frames = Fragmenter.split(message, mtu: 23);
      expect(() => Reassembler().add(frames[1]), throwsA(isA<ReassemblyException>()));
      final cut = [...frames[0]]..[0] |= Fragmenter.lastFlag; // LAST раньше времени
      expect(() => Reassembler().add(cut), throwsA(isA<ReassemblyException>()));
    });

    test('пустое сообщение — один кадр', () {
      final frames = Fragmenter.split(const [], mtu: 23);
      expect(frames.length, 1);
      expect(Reassembler().add(frames.single), isEmpty);
    });
  });
}
