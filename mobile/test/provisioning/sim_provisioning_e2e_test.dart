@Tags(['e2e'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/features/ble/data/fake_ble_service.dart';
import 'package:mobile/features/ble/data/gatt_bridge_ble_service.dart';
import 'package:mobile/features/provisioning/data/ble_provisioner.dart';
import 'package:mobile/features/provisioning/data/provisioning_api.dart';
import 'package:mobile/features/provisioning/domain/device_qr.dart';
import 'package:mobile/features/provisioning/domain/provisioning_models.dart';

/// Lab 10, п. 14: код приложения (BleProvisioner + RestProvisioningApi) против
/// живого стенда: backend + Mosquitto + simulator/provisionable_device.py.
///
///   ./run.sh prov-e2e        (поднимает всё сам, пишет docs/lab10/app-e2e.txt)
///
/// Без PROV_E2E=1 тест пропускается — в обычном `flutter test` стенда нет.
final env = Platform.environment;
final enabled = env['PROV_E2E'] == '1';
final api = env['API'] ?? 'http://localhost:8000';
final root = Directory.current.parent.path;
const port = 8767;

Future<String> manufacture(Dio dio) async {
  final r = await dio.post<Map<String, dynamic>>('$api/api/v1/factory/devices',
      data: {'ttl_minutes': 60}, options: Options(headers: {'X-Factory-Token': 'factory-dev-only'}));
  return '${r.data!['qr_payload']}';
}

Future<Process> startDevice(String qr) async {
  final p = await Process.start('$root/.venv/bin/python', [
    '-u', '$root/simulator/provisionable_device.py', '--qr', qr, '--port', '$port',
    '--mqtt-port', env['MQTT_PORT'] ?? '1883',
  ]);
  p.stdout.transform(utf8.decoder).listen((l) => stdout.write('    [device] $l'));
  p.stderr.transform(utf8.decoder).listen((l) => stdout.write('    [device!] $l'));
  for (var i = 0; i < 50; i++) {
    try {
      (await Socket.connect('127.0.0.1', port)).destroy();
      return p;
    } on SocketException {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
  throw StateError('устройство не поднялось');
}

void main() {
  test('5 полных циклов: QR → BLE (GATT-over-TCP, MTU 23) → claim → reported', () async {
    final dio = Dio();
    final login = await dio.post<Map<String, dynamic>>('$api/api/v1/auth/login',
        data: {'email': 'demo@miot.local', 'password': 'demo12345'});
    final authed = Dio(BaseOptions(
      baseUrl: '$api/api/v1',
      headers: {'Authorization': 'Bearer ${login.data!['access_token']}'},
    ));
    final rest = RestProvisioningApi(authed);
    final times = <double>[], cfg = <double>[];

    for (var run = 1; run <= 5; run++) {
      final raw = await manufacture(dio);
      final qr = DeviceQrPayload.parse(raw).payload!;
      final device = await startDevice(raw);
      try {
        final prov = BleProvisioner(
          ble: GattBridgeBleService(host: '127.0.0.1', port: port),
          permissions: FakeBlePermissions(),
        );
        final sw = Stopwatch()..start();
        final steps = <String>[];
        void mark(ProvisioningStep s) => steps.add('${s.name}@${sw.elapsedMilliseconds}');
        const pop = '00112233445566778899aabbccddeeff';
        await prov.provision(
          qr: qr,
          wifi: const WifiCredentials(ssid: 'MIoT-Lab', password: 'miot-lab-2g'),
          pop: '$pop${run.toRadixString(16)}',
          onStep: mark,
        );
        steps.add('mqtt_ok@${sw.elapsedMilliseconds}');
        // та же логика ретраев, что в ProvisioningController
        ClaimedDevice? claimed;
        var attempts = 0;
        while (claimed == null) {
          attempts++;
          try {
            claimed = await rest.claim(
                deviceId: qr.deviceId, claimSecret: qr.claimSecret, pop: '$pop${run.toRadixString(16)}');
          } on ClaimFailure catch (e) {
            if (!e.retryable || sw.elapsed > const Duration(seconds: 90)) rethrow;
            await Future<void>.delayed(const Duration(seconds: 1));
          }
        }
        final total = sw.elapsedMilliseconds / 1000;
        steps.add('claim@${sw.elapsedMilliseconds}');
        final c0 = Stopwatch()..start();
        while ((await rest.getConfig(claimed.id)).reportedVersion < 1) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(c0.elapsed, lessThan(const Duration(seconds: 20)));
        }
        times.add(total);
        cfg.add(c0.elapsedMilliseconds / 1000);
        // ignore: avoid_print
        print('замер $run: полный цикл ${total.toStringAsFixed(2)} с '
            '(MTU ${prov.lastTrace.mtu}, ${prov.lastTrace.frames} кадров, ${prov.lastTrace.sealedBytes} Б, '
            'claim с $attempts попытки); конфигурация ${cfg.last.toStringAsFixed(2)} с\n    ${steps.join(' → ')}');
        await rest.unclaim(claimed.id);
      } finally {
        device.kill();
        await device.exitCode;
      }
    }
    times.sort();
    // ignore: avoid_print
    print('ИТОГ (n=5): min ${times.first.toStringAsFixed(2)} с, медиана ${times[2].toStringAsFixed(2)} с, '
        'max ${times.last.toStringAsFixed(2)} с; цель < 90 с');
    expect(times.last, lessThan(90));
  }, skip: enabled ? false : 'нужен стенд: ./run.sh prov-e2e', timeout: const Timeout(Duration(minutes: 5)));
}
