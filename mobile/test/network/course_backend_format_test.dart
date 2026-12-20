// Формат реального backend курса (ответ GET /api/v1/devices с вашего стенда).
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/domain/entities/device.dart';
import 'package:mobile/features/devices/data/dto/device_dto.dart';
import 'package:mobile/features/devices/data/mappers/device_mapper.dart';

void main() {
  const raw = {
    'id': '45ba2365-d09c-49c4-9d40-4d39b529ff5c',
    'device_key': 'dev-000',
    'name': 'dev-000',
    'profile': 'env',
    'online': true,
    'relay': false,
    'last_seen': '2026-10-18T19:19:32.511205Z',
    'config_desired': <String, dynamic>{},
    'config_reported': {'version': 0, 'threshold_high': 30.0, 'telemetry_interval': 10},
  };

  test('online:true -> «В сети», id = device_key, relay -> актуатор', () {
    final d = const DeviceMapper()
        .toDomain(DeviceDto.fromJson(normalizeDeviceJson(Map<String, dynamic>.from(raw))));
    expect(d.id, 'dev-000');
    expect(d.status, DeviceStatus.online);
    expect(d.type, DeviceType.climate);
    expect(d.actuatorOn, false);
    expect(d.lastSeen, DateTime.utc(2026, 10, 18, 19, 19, 32, 511, 205));
  });

  test('online:false -> «Не в сети»; явный status важнее online', () {
    final off = normalizeDeviceJson({...raw, 'online': false});
    expect(off['status'], 'offline');
    final explicit = normalizeDeviceJson({...raw, 'status': 'stale'});
    expect(explicit['status'], 'stale');
  });

  test('время точки телеметрии из timestamp/time/recorded_at', () {
    expect(normalizeTelemetryJson({'timestamp': 'x'})['ts'], 'x');
    expect(normalizeTelemetryJson({'recorded_at': 'y'})['ts'], 'y');
    expect(normalizeTelemetryJson({'ts': 'z', 'time': 'w'})['ts'], 'z');
  });
}
