// Сквозная проверка против simulator/ble_peripheral.py (GATT поверх TCP):
// тот же код источника, что работает с реальным BLE, говорит с Python-периферией —
// совпадают декодирование, фрагментация, AES-GCM и защита от replay.
//
//   python3 simulator/ble_peripheral.py --port 8766 --max-mtu 23 &
//   flutter test test/ble/sim_bridge_test.dart
//
// Если симулятор не запущен, тесты пропускаются.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/ble/data/ble_telemetry_source.dart';
import 'package:mobile/features/ble/data/fake_ble_service.dart';
import 'package:mobile/features/ble/data/gatt_bridge_ble_service.dart';
import 'package:mobile/features/ble/data/secure_envelope.dart';
import 'package:mobile/features/ble/domain/ble_service.dart';
import 'package:mobile/features/ble/domain/gatt_profile.dart';
import 'package:mobile/features/devices/domain/entities/entities.dart';
import 'package:mobile/features/devices/domain/repositories/realtime_source.dart';

const host = '127.0.0.1';
final port = int.parse(Platform.environment['BLE_SIM_PORT'] ?? '8766');

Future<bool> simulatorUp() async {
  try {
    (await Socket.connect(host, port, timeout: const Duration(milliseconds: 500))).destroy();
    return true;
  } on Object {
    return false;
  }
}

void main() {
  late bool up;
  setUpAll(() async => up = await simulatorUp());

  test('скан -> connect -> notify -> команда реле (Python-периферия)', () async {
    if (!up) {
      markTestSkipped('simulator/ble_peripheral.py не запущен на $host:$port');
      return;
    }
    final ble = GattBridgeBleService(host: host, port: port);
    final found = await ble
        .scan(withServices: [GattUuids.envService], timeout: const Duration(seconds: 3))
        .firstWhere((r) => r.isNotEmpty);
    await ble.stopScan();
    expect(found.single.name, 'MIoT-EnvSensor');

    final src = BleTelemetrySource(
      ble: ble,
      permissions: FakeBlePermissions(),
      commandKey: DeviceKeys.fromHex(
          '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f'),
    );
    final events = <RealtimeEvent>[];
    src.events.listen(events.add);
    await src.connectTo(found.single);

    final info = src.deviceInfo.value!;
    expect(info.manufacturer, 'MIoT Lab');
    expect(info.firmware, '1.4.2-sim');
    expect(info.batteryPercent, 87);

    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final temp = events.whereType<TelemetryEvent>().firstWhere((e) => e.point.metric == 'temperature');
    final hum = events.whereType<TelemetryEvent>().firstWhere((e) => e.point.metric == 'humidity');
    expect(temp.point.value, inInclusiveRange(15.0, 30.0)); // struct.pack('<h') == sint16 LE
    expect(hum.point.value, inInclusiveRange(30.0, 55.0));

    DeviceCommand cmd(bool on, String id) => DeviceCommand(
          commandId: id,
          deviceId: info.serial,
          name: 'set_power',
          params: {'on': on},
          createdAt: DateTime.now().toUtc(),
        );
    final on = await src.send(cmd(true, 'aaaaaaaa-0000-0000-0000-000000000001')).last;
    expect(on.phase, CommandPhase.acked, reason: '${on.message}');
    final off = await src.send(cmd(false, 'bbbbbbbb-0000-0000-0000-000000000002')).last;
    expect(off.phase, CommandPhase.acked, reason: '${off.message}');
    // ignore: avoid_print
    print('MTU=${info.mtu}, команда зашифрована AES-GCM и принята Python-стороной');
    await src.dispose();
  });

  test('неверный ключ: Python-периферия отклоняет команду', () async {
    if (!up) {
      markTestSkipped('simulator/ble_peripheral.py не запущен на $host:$port');
      return;
    }
    final ble = GattBridgeBleService(host: host, port: port);
    final src = BleTelemetrySource(
      ble: ble,
      permissions: FakeBlePermissions(),
      commandKey: List<int>.filled(32, 7),
      commandTimeout: const Duration(seconds: 1),
    );
    await src.connectTo(BleScanResult(remoteId: '$host:$port', name: 'MIoT-EnvSensor', rssi: -58));
    final updates = await src
        .send(DeviceCommand(
          commandId: 'cccccccc-0000-0000-0000-000000000003',
          deviceId: 'x',
          name: 'set_power',
          params: const {'on': true},
          createdAt: DateTime.now().toUtc(),
        ))
        .toList();
    expect(updates.map((u) => u.phase), isNot(contains(CommandPhase.acked)));
    await src.dispose();
  });
}
